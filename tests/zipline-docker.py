"""Private tmux socket activation. Only --native sends requests to a real Docker engine."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

repo = Path(__file__).resolve().parents[1]
lib = repo / 'bin/.local/lib/zipline'
sys.path.insert(0, str(lib))
from docker import acquire, bind_lifetime, identity, tmux
from docker_session import ENGINE_MEMORY_GIB, STORE_GIB, Session


def diagnostics():
    from unittest.mock import patch
    from docker_shell import preflight

    def refused(network, reason):
        try:
            preflight(network)
        except ValueError as error:
            assert reason in str(error), error
        else:
            raise AssertionError(f'expected Docker diagnostic: {reason}')

    for tool in ('rootlesskit', 'dockerd', 'docker', 'newuidmap', 'newgidmap', 'containerd', 'runc'):
        with patch('os.access', side_effect=lambda path, mode: path.name != tool):
            refused('none', f'/usr/bin/{tool}; see Ansible tag sandbox_docker')
    ids = subprocess.CompletedProcess([], 0, '0: user 100000 65536\n')
    short = subprocess.CompletedProcess([], 0, '0: user 100000 65535\n')
    for missing in ('slirp4netns', 'nft'):
        with patch('os.access', side_effect=lambda path, mode: path.name != missing), \
                patch('subprocess.run', return_value=ids):
            preflight('none')
            refused('host', '/usr/bin/' + missing)
    with patch('os.access', return_value=True), patch('subprocess.run', side_effect=[short, ids, short, ids, ids]):
        refused('none', 'subordinate UIDs')
        refused('none', 'subordinate GIDs')
        with patch('os.open', side_effect=OSError):
            refused('host', 'working TUN')
    from policy import check_limits
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        limits = {'cpu.max': '400000 100000', 'memory.max': str(8 << 30), 'pids.max': '512'}
        for filename, value in limits.items():
            (root / filename).write_text(value)
        check_limits(root, 4, 8 << 30, 512)
        for filename, value in limits.items():
            for bad in ('max', str(int(value.split()[0]) + 1)):
                (root / filename).write_text(bad + (' 100000' if filename == 'cpu.max' else ''))
                try:
                    check_limits(root, 4, 8 << 30, 512)
                except ValueError as error:
                    assert filename in str(error)
                else:
                    raise AssertionError('accepted missing or excessive ' + filename)
            (root / filename).write_text(value)
    print('Docker preflight and cgroup diagnostics passed.')


def fake_service():
    session = Session(*sys.argv[2:6])
    bind_lifetime(session, *sys.argv[6:8])
    os.chdir(session.endpoint)
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind('engine.sock')
        listener.listen(32)
        session.await_client(listener.fileno())
        if sys.argv[-1] != 'hold-activation':
            raise AssertionError('attaching a pane must not wake the engine')
        # Hold the first request in the listener queue until the workspace
        # changes. Real startup also waits for engine readiness this way.
        child = session.spawn('starting engine', ['/usr/bin/sleep', '60'], None)
        Path('starting').write_text(str(child))
        session.wait_for(lambda: False, 20)


def fake_shell():
    server, scope = sys.argv[2:]
    token = acquire(server, os.environ['TMUX_PANE'], scope, __file__)
    launcher = repo / 'bin/.local/scripts/sandbox'
    os.execv(launcher, [str(launcher), '--workspace', '--worktree', os.getcwd(), '--docker-session', token, 'zsh'])


def wait(predicate):
    for _ in range(200):
        if predicate():
            return
        time.sleep(.05)
    raise TimeoutError('Zipline Docker probe timed out')


def idle(directory):
    assert (directory / 'on-demand').exists() and not (directory / 'kit').exists()
    group = subprocess.check_output(['systemctl', '--user', 'show', '-p', 'ControlGroup', '--value',
                                     directory.name + '.service'], text=True).strip()
    assert group.endswith('/' + directory.name + '.service')
    cgroup = Path('/sys/fs/cgroup' + group)
    assert int((cgroup / 'memory.max').read_text()) == ENGINE_MEMORY_GIB << 30
    assert int((cgroup / 'pids.max').read_text()) == 1024
    quota, period = map(int, (cgroup / 'cpu.max').read_text().split())
    assert quota == period * min(12, max(2, len(os.sched_getaffinity(0)) // 2))
    names = sorted(Path('/proc', pid, 'comm').read_text().strip() for pid in
                   (cgroup / 'cgroup.procs').read_text().split())
    assert len(names) == 2 and not {'dockerd', 'rootlesskit', 'slirp4netns'}.intersection(names), names
    print(f'Idle service: {int((cgroup / "memory.current").read_text()) / 2**20:.1f} MiB, {names}')
    return cgroup


def interrupt_startup(root, server, pane, scope, target):
    """Interrupt a real first request, targeting only the new test service."""
    from docker_shell import preflight
    # slirp can signal readiness before the host even sees its PID. Hold
    # that single acknowledgment in a test worker, not in production.
    worker = (__file__, 'hold-network') if target == 'slirp4netns' else (lib / 'docker_shell.py',)
    token = acquire(server, pane, scope, *worker, preflight=preflight)
    runtime = Path(f'/run/user/{os.getuid()}/sandbox-docker.{token}')
    group = idle(runtime)
    alias = root / ('startup-' + target)
    alias.symlink_to(next(runtime.glob('*-*/engine.sock')))
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(8)
        client.connect(str(alias))
        client.sendall(b'GET /_ping HTTP/1.0\r\n\r\n')
        # Poll only during this brief fault-injection window. Pin the PID,
        # then recheck membership before signaling it, never use pkill.
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            for pid in (group / 'cgroup.procs').read_text().split():
                try:
                    name = Path(f'/proc/{pid}/comm')
                    if name.read_text().strip() != target:
                        continue
                    fd = os.pidfd_open(int(pid))
                    try:
                        if pid not in (group / 'cgroup.procs').read_text().split():
                            continue
                        if name.read_text().strip() != target:
                            continue
                        signal.pidfd_send_signal(fd, signal.SIGKILL)
                        break
                    finally:
                        os.close(fd)
                except (FileNotFoundError, ProcessLookupError):
                    continue
            else:
                time.sleep(.002)
                continue
            break
        else:
            raise AssertionError(f'never observed {target} during activation')
        try:
            assert not client.recv(1), 'interrupted startup answered the request'
        except ConnectionResetError:
            pass
    wait(lambda: not group.exists() and not runtime.exists())
    assert not alias.exists()
    print(f'Interrupted {target} startup: client disconnected, service and endpoints removed.')


def parallel_builds(checkout, cgroup, run, pane):
    # Three independent Compose builds, like simultaneous Turbo prune stages.
    # Sleeping BusyBox processes consume the same pids controller slots as
    # threads, without downloading a toolchain or executing project code.
    (checkout / 'Dockerfile.pool').write_text('''FROM scratch
COPY busybox /busybox
ARG SERVICE
RUN ["/busybox", "sh", "-ec", "echo $SERVICE; i=0; while test $i -lt 96; do /busybox sleep 2 & i=$((i+1)); done; wait"]
''')
    (checkout / 'parallel.yaml').write_text('services:\n' + ''.join(f'''  worker{i}:
    build:
      context: .
      dockerfile: Dockerfile.pool
      args:
        SERVICE: worker{i}
''' for i in range(3)))
    run(pane, 'parallel-ok', 'docker compose -f parallel.yaml build --no-cache')
    peak = int((cgroup / 'pids.peak').read_text())
    events = dict(line.split() for line in (cgroup / 'pids.events').read_text().splitlines())
    assert peak > 256 and int(events['max']) == 0, (peak, events)
    print(f'Parallel Compose builds: {peak} peak tasks, zero task refusals.')


def exercise(root, prefix, networked):
    checkout = root / 'test repo/topic'
    git = {'PATH': '/usr/bin', 'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_CONFIG_NOSYSTEM': '1'}
    bare = checkout.parent / '.bare'
    subprocess.run(['git', 'init', '-q', '--bare', bare], env=git, check=True)
    subprocess.run(['git', '-C', bare, 'worktree', 'add', '-q', '--orphan', '-b', 'topic', checkout],
                   env=git, check=True)
    (checkout / 'fixtures').mkdir()
    scope = subprocess.check_output(['/usr/bin/bash', '-p', lib / 'sandbox-agent.sh', '--describe',
                                     root, checkout, '', 'none'], text=True).strip()
    server = str(root / 'tmux')
    runtime = Path('/run/user') / str(os.getuid())
    state = Path.home() / '.local/state/sandbox/projects' / hashlib.sha256(os.fsencode(checkout)).hexdigest()
    assert not state.exists() and not state.is_symlink()

    def t(*args):
        return tmux(server, *args)

    def lease():
        token = t('show-options', '-qv', '-t', sid, '@zipline-docker').split(':')[0]
        assert len(token) == 32
        return runtime / ('sandbox-docker.' + token)

    def placeholder():
        return t('new-window', '-dP', '-F', '#{pane_id}', '-t', sid + ':', '/usr/bin/sleep', '90')

    def session(name):
        sid, pane = t('new-session', '-dP', '-F', '#{session_id} #{pane_id}', '-s', name,
                      '-c', checkout, '/usr/bin/sleep', '90').split()
        assert not t('show-options', '-qv', '-t', sid, '@zipline-docker')
        t('set-option', '-t', sid, '@zipline-workspace', '1', ';', 'set-option', '-t', sid,
          '@zipline-sandbox', scope)
        return sid, pane

    def launch(pane):
        command = ['/usr/bin/bash', '-p', lib / 'sandbox-agent.sh', '--shell', scope]
        if not prefix and not os.access('/usr/bin/rootlesskit', os.X_OK):
            command = [sys.executable, '-ISB', __file__, '--shell', server, scope]
        t('respawn-pane', '-k', '-t', pane, '-c', checkout, *command)

    def run(pane, marker, command):
        try:
            t('send-keys', '-t', pane, command + ' && touch ' + marker, 'Enter')
            wait(lambda: (checkout / marker).exists())
        except Exception:
            print(t('capture-pane', '-pt', pane), file=sys.stderr)
            raise

    def ready(pane, marker):
        def badge():
            return t('display-message', '-pt', pane, '#{E:status-right}')
        policy = 'Networked' if json.loads(scope)['network'] == 'host' else 'Restricted'
        wait(lambda: policy in badge())
        assert ' · Docker' not in badge(), badge()
        assert ':docker' not in t('display-message', '-pt', pane, '#{@zipline-policy}')
        run(pane, marker, '[[ -S /run/agent/docker.sock && $DOCKER_HOST == unix:///run/agent/docker.sock ]]'
            ' && stat -Lc %d:%i /run/agent/docker.sock >' + marker + '.socket')
        sock = next(lease().glob('*-*/engine.sock')).stat()
        assert (checkout / (marker + '.socket')).read_text().strip() == f'{sock.st_dev}:{sock.st_ino}'

    def forward(pane, *, fail_bridge=False):
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            address = probe.getsockname()
            port = str(address[1])
        run(pane, 'web', 'docker run -d -p ' + port + ':8080 local/zip-test:offline '
            '/busybox sh -ec "echo zipline-web >/index.html; exec /busybox httpd -f -p 8080 -h /"')

        def closed():
            with socket.socket() as probe:
                return probe.connect_ex(address) != 0

        def grant(expected):
            window = t('new-window', '-dP', '-F', '#{pane_id}', '-t', sid + ':',
                       '/usr/bin/python3', '-ISB', lib / 'docker_forward.py')
            t('send-keys', '-t', window, port, 'Enter')
            try:
                wait(lambda: expected in t('capture-pane', '-pJt', window))
            except TimeoutError:
                print(t('capture-pane', '-pt', window), file=sys.stderr)
                raise
            return window

        assert closed()
        window = grant('Forwarding 127.0.0.1:')
        collision = grant('Address already in use')
        t('kill-pane', '-t', collision)
        with socket.create_connection(address, timeout=3) as client:
            client.sendall(b'GET / HTTP/1.0\r\n\r\n')
            assert b'zipline-web' in client.makefile('rb').read()
        with socket.create_connection(address, timeout=3) as client:
            client.sendall(b'GET / HTTP/1.0\r\n')
            t('send-keys', '-t', window, 'C-c')
            wait(closed)
            assert not client.recv(1)
        grant('Forwarding 127.0.0.1:')
        if fail_bridge:
            # Target only our disposable engine's optional bridge, not the daemon.
            for pid in (cgroup / 'cgroup.procs').read_text().split():
                try:
                    fd = os.pidfd_open(int(pid))
                except ProcessLookupError:
                    continue
                try:
                    args = Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\0')
                    if args == [b'/usr/bin/python3', b'-ISB', b'/forward.py', b'--docker', b'']:
                        signal.pidfd_send_signal(fd, signal.SIGKILL)
                        break
                except (PermissionError, FileNotFoundError, ProcessLookupError):
                    continue
                finally:
                    os.close(fd)
            else:
                raise AssertionError('missing Docker bridge')
            wait(closed)
            failed = grant('Check the Docker session and port')
            t('kill-pane', '-t', failed)
            assert closed()
            run(pane, 'still-running', 'docker ps -q | grep -q .')
        return closed

    def activate(pane, marker):
        start = time.monotonic()
        run(pane, marker, 'docker info --format "{{.Driver}}" | grep -qx overlay2')
        print(f'First Docker request: {time.monotonic() - start:.2f}s')

    subprocess.run(['tmux', '-f', '/dev/null', '-S', server, 'new-session', '-ds', 'keep',
                    '/usr/bin/sleep', '100'], check=True)
    try:
        t('source-file', repo / 'tmux/.tmux.conf')
        sid, first = session('target')
        assert 'docker_shell.py' not in t('list-keys', '-T', 'prefix')
        t('link-window', '-d', '-s', first, '-t', 'keep:20')
        try:
            identity(server, first, scope)
        except ValueError:
            pass
        else:
            raise AssertionError('accepted a window linked into another session')
        t('unlink-window', '-t', 'keep:20')
        t('set-option', '-g', 'remain-on-exit', 'failed')
        t('set-hook', '-g', 'session-closed[47]', 'set-option -g @unrelated-hook ran')
        if prefix:
            for target in ('rootlesskit', 'dockerd'):
                interrupt_startup(root, server, first, scope, target)
        second = placeholder()
        launch(first)
        launch(second)
        ready(first, 'first')
        ready(second, 'second')
        original = lease()
        cgroup = idle(original)
        if prefix:
            activate(first, 'activated')
            assert not (original / 'ports').exists()
            shutil.copy(Path(prefix) / 'bin/busybox', checkout / 'busybox')
            (checkout / '.dockerignore').write_text('*\n!busybox\n')
            (checkout / 'Dockerfile').write_text('FROM scratch\nCOPY busybox /busybox\n')
            (checkout / 'compose.yaml').write_text('''services:
  smoke:
    build: .
    image: local/zip-test:offline
    network_mode: none
    volumes:
      - .:/project
      - ./fixtures:/inputs
      - ./fixtures/input:/seed:ro
      - ..:/parent
    command:
      - /busybox
      - sh
      - -ec
      - |
        test "$$('/busybox' cat /seed)" = live
        test -f /project/.git && test -f /parent/.bare/HEAD
        test ! -e /parent/.bare/config && test ! -e /parent/sibling
        if (echo changed >/project/.git) 2>/dev/null; then exit 1; fi
        if (echo changed >/parent/.bare/HEAD) 2>/dev/null; then exit 1; fi
        if (echo changed >/seed) 2>/dev/null; then exit 1; fi
        echo returned >/inputs/output
''')
            parallel_builds(checkout, cgroup, run, first)
            run(first, 'built', 'docker compose build smoke')
            (checkout.parent / 'sibling').mkdir()
            (checkout / 'fixtures/input').write_text('live')
            run(second, 'ran', 'docker compose run --pull never --rm -T smoke')
            assert (checkout / 'fixtures/output').read_text() == 'returned\n'
            assert (checkout / 'fixtures/input').read_text() == 'live'
            run(first, 'space-ok', 'docker run --rm --network none -v space:/data local/zip-test:offline /busybox sh -ec '
                "'/busybox df -k /data; /busybox dd if=/dev/zero of=/data/test bs=1M count=640; /busybox rm /data/test'"
                ' >capacity')
            assert str(STORE_GIB << 20) in (checkout / 'capacity').read_text()
            print(f'{STORE_GIB} GiB store: 640 MiB volume write and deletion passed.')
            revoked = forward(first)
        plain = placeholder()
        t('kill-pane', '-t', first)
        t('rename-session', '-t', sid, 'renamed')
        for _ in range(2):
            with subprocess.Popen(['tmux', '-N', '-S', server, '-C', 'attach-session', '-t', sid],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL) as client:
                try:
                    wait(lambda: t('display-message', '-pt', second, '#{session_attached}') == '1')
                    t('detach-client', '-s', sid)
                    client.wait(timeout=3)
                finally:
                    if client.poll() is None:
                        client.kill()
        assert lease() == original and original.exists()
        ready(second, 'survived')
        changed = scope.replace('"none"', '"host"')
        t('set-option', '-t', sid, '@zipline-sandbox', scope)
        try:
            acquire(server, second, changed, __file__)
        except ValueError:
            pass
        else:
            raise AssertionError('accepted different Docker policy')
        subprocess.run(['systemctl', '--user', 'kill', '--kill-whom=main', '--signal=KILL',
                        original.name + '.service'], check=True)
        wait(lambda: not original.exists())
        if prefix:
            wait(revoked)
            print('Docker port opt-in, HTTP, collision, revocation, reuse and crash cleanup passed.')
        # Simulate stale runtime state after the service has disappeared.
        # Do not delete or reuse that directory during recovery.
        original.mkdir(mode=0o700)
        try:
            replacement = placeholder()
            launch(replacement)
            ready(replacement, 'recovered')
            fresh = lease()
            assert fresh != original and original.is_dir()
        finally:
            original.rmdir()
        t('kill-pane', '-t', second)
        t('kill-pane', '-t', replacement)
        assert fresh.exists()
        again = placeholder()
        launch(again)
        ready(again, 'returned')
        assert lease() == fresh
        idle(fresh)
        t('kill-pane', '-t', plain)
        t('kill-pane', '-t', again)
        wait(lambda: not fresh.exists())
        assert t('list-sessions', '-F', '#{session_name}') == 'keep'
        assert t('show-options', '-gqv', '@unrelated-hook') == 'ran'
        assert 'zipline-docker-' not in t('show-hooks', '-g', 'session-closed')
        if networked:
            scope = changed
        sid, last = session('renamed')
        if networked:
            interrupt_startup(root, server, last, scope, 'slirp4netns')
        launch(last)
        ready(last, 'online' if networked else 'reopened')
        reopened = lease()
        assert reopened not in (original, fresh)
        cgroup = idle(reopened)
        if prefix:
            activate(last, 'reactivated')
            if networked:
                run(last, 'rebuilt', 'docker compose build smoke && rm web')
                revoked = forward(last, fail_bridge=True)
        # Changing a different session or reapplying the same scope must not
        # disrupt Docker. A real change must disconnect already-open clients.
        t('set-option', '-t', 'keep', '@zipline-sandbox', 'other')
        t('set-option', '-t', sid, '@zipline-sandbox', scope)
        with socket.socket(socket.AF_UNIX) as client:
            if prefix:
                alias = root / 'events'
                alias.symlink_to(next(reopened.glob('*-*/engine.sock')))
                client.settimeout(6)
                client.connect(str(alias))
                client.sendall(b'GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n')
                assert b'200 OK' in client.recv(4096)
            t('set-option', '-t', sid, '@zipline-sandbox', scope.replace('"host"', '"none"') if networked else changed)
            wait(lambda: not reopened.exists())
            if prefix:
                try:
                    while client.recv(4096):
                        pass
                except ConnectionResetError:
                    pass
        assert t('show-options', '-qv', '-t', sid, '@zipline-docker') == 'revoked'
        t('set-option', '-t', sid, '@zipline-sandbox', scope)
        try:
            acquire(server, last, scope, __file__)
        except ValueError:
            pass
        else:
            raise AssertionError('restoring scope revived a revoked lease')
        for hook in ('session-closed', 'after-set-option'):
            assert 'zipline-docker-' not in t('show-hooks', '-g', hook)
        t('kill-session', '-t', sid)
        sid, waiting = session('interrupted')
        # Local hooks mask global hooks. Refuse the lease without replacing
        # any user hook; retry must work after the conflict is resolved.
        t('set-hook', '-t', sid, 'after-set-option[47]', 'set-option -g @custom-hook ran')
        try:
            acquire(server, waiting, scope, __file__)
        except RuntimeError as error:
            assert 'journalctl --user' in str(error)
        else:
            raise AssertionError('started Docker without scope revocation')
        assert '@custom-hook' in t('show-hooks', '-t', sid, 'after-set-option')
        assert not t('show-options', '-qv', '-t', sid, '@zipline-docker')
        t('set-hook', '-ut', sid, 'after-set-option')
        acquire(server, waiting, scope, __file__, 'hold-activation')
        starting = lease()
        group = idle(starting)
        endpoint = next(starting.glob('*-*/engine.sock'))
        alias = root / 'queued'
        alias.symlink_to(endpoint)
        with socket.socket(socket.AF_UNIX) as queued:
            queued.settimeout(5)
            queued.connect(str(alias))
            queued.sendall(b'GET /_ping HTTP/1.0\r\n\r\n')
            wait(lambda: endpoint.with_name('starting').exists())
            t('set-option', '-ut', sid, '@zipline-workspace')
            wait(lambda: not starting.exists() and not group.exists())
            try:
                assert not queued.recv(1)
            except ConnectionResetError:
                pass
        assert t('show-options', '-qv', '-t', sid, '@zipline-docker') == 'revoked'
        t('kill-session', '-t', sid)
        sid, last = session('server-death')
        launch(last)
        ready(last, 'final')
        remaining = lease()
        t('kill-server')
        wait(lambda: not remaining.exists())
        if prefix and networked:
            wait(revoked)
        print('Zipline Docker activation, shared socket, detach, recovery and revocation passed.')
    finally:
        subprocess.run(['tmux', '-N', '-S', server, 'kill-server'], check=False, stderr=subprocess.DEVNULL)
        if state.exists():
            shutil.rmtree(state)


if __name__ == '__main__':
    if sys.argv[1:2] == ['--serve'] and sys.argv[-1] == 'hold-network':
        from unittest.mock import patch
        import docker_engine
        from docker_shell import serve
        from egress import slirp
        # Keep stdin as the real bootstrap channel, but direct the readiness
        # byte to stdout (/dev/null). Docker must still be waiting when killed.
        with patch.object(docker_engine, 'slirp', lambda user, router, ready, prefix: slirp(user, router, 1, prefix)):
            serve(sys.argv[2:-1])
    elif sys.argv[1:2] == ['--serve']:
        fake_service()
    elif sys.argv[1:2] == ['--shell']:
        fake_shell()
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument('--native', type=Path, nargs='?', const=Path('/usr'), help='prefix for static BusyBox')
        parser.add_argument('--networked', action='store_true')
        args = parser.parse_args()
        if args.networked and not args.native:
            parser.error('--networked requires --native')
        diagnostics()
        with tempfile.TemporaryDirectory(prefix='zip-docker.', dir=Path.home()) as root:
            exercise(Path(root), str(args.native.resolve(strict=True)) if args.native else '', args.networked)
