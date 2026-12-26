"""Optional synthetic native Docker storage rehearsal. No workstation Docker API."""
import fcntl
import hashlib
import os
from pathlib import Path
import runpy
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time

engine = runpy.run_path(str(Path(__file__).with_name('docker-guest-engine.py')))


def serve(owner, started, policy, scope, root, checkout, prefix, kind):
    vm = engine['Session'](owner, started, policy, scope)
    work = Path(root) / vm.runtime.name
    work.mkdir()
    if kind == 'limited':
        engine['launch'](vm, work, Path(checkout), Path(prefix), Path('native'), limited=True)
        return
    # Only the service knows this parent. The engine can modify data, not
    # the lock or prior runtime record. Refuse overlap during cgroup teardown.
    parent = Path(root) / 'stores' / vm.endpoint.name
    parent.mkdir(exist_ok=True)
    with (parent / 'owner').open('a+') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            (work / 'busy').touch()
            raise
        lock.seek(0)
        previous = lock.read()
        if previous and (vm.runtime.parent / previous).exists():
            raise RuntimeError('previous engine still stopping')
        lock.seek(0)
        lock.truncate()
        lock.write(vm.runtime.name)
        lock.flush()
        store = parent / 'data'
        store.mkdir(exist_ok=True)
        engine['launch'](vm, work, Path(checkout), Path(prefix), Path('native'), store=store)


def dispose(path):
    # Only for a test-created, stopped store. Mapped files may not be owned
    # by the desktop UID. Give the remover nothing else writable.
    subprocess.run(['unshare', '--map-root-user', '--map-auto', '--mount', '--net', '--',
                    'bwrap', '--unshare-pid', '--die-with-parent', '--clearenv', '--ro-bind', '/usr', '/usr',
                    '--symlink', 'usr/lib', '/lib64', '--symlink', 'usr/lib', '/lib',
                    '--bind', path, '/fixture', '--cap-add', 'CAP_DAC_OVERRIDE', '--cap-add', 'CAP_FOWNER',
                    '--', '/usr/bin/rm', '-rf', '--one-file-system', '/fixture/data'], check=True)
    shutil.rmtree(path)


def test(root, prefix, networked):
    stores = root / 'stores'
    stores.mkdir()
    config = root / 'config'
    config.mkdir()
    clients = {}
    git = {'PATH': '/usr/bin', 'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_CONFIG_NOSYSTEM': '1'}
    subprocess.run(['git', 'init', '-q', '--bare', root / '.bare'], env=git, check=True)
    for name in ('one', 'two'):
        checkout = root / name
        subprocess.run(['git', '-C', root / '.bare', 'worktree', 'add', '-q', '--orphan', '-b', name, checkout],
                       env=git, check=True)
        (checkout / 'mocks/wiremock').mkdir(parents=True)
        (checkout / 'tests/stress/scripts').mkdir(parents=True)
        (checkout / 'mocks/test-data.sql').write_text('seed')
        (checkout / 'mocks/wiremock/response').write_text(name)
        (checkout / 'mocks/private').write_text('visible to the workspace')
        (checkout / 'tests/stress/scripts/load').write_text('stress')
        (checkout / 'compose.yaml').write_text('''services:
  inputs:
    image: local/storage:test
    network_mode: none
    volumes:
      - ./mocks/test-data.sql:/seed:ro
      - ./mocks/wiremock:/api
      - ./tests/stress/scripts:/scripts
      - ./mocks:/parent
''')
        shutil.copy(prefix / 'bin/busybox', checkout / 'busybox')
        (checkout / 'Dockerfile').write_text('FROM scratch\nCOPY busybox /busybox\n')
        (checkout / '.dockerignore').write_text('*\n!busybox\n')

    def start(name='one', policy='none', kind='persistent', busy=False):
        sid = secrets.token_hex(16)
        checkout = root / name
        unit = 'sandbox-docker.' + sid
        runtime = Path(os.environ['XDG_RUNTIME_DIR']) / unit
        key = policy + '-' + hashlib.sha256(os.fsencode(checkout)).hexdigest()
        work = root / unit
        clients[unit] = runtime
        try:
            engine['start'](sid, os.getpid(), checkout, policy, __file__, root, checkout, prefix, kind, native=True)
        except subprocess.CalledProcessError:
            if busy and (work / 'busy').is_file():
                clients.pop(unit)
                return
            if (work / (name + '.log')).exists():
                for line in (work / (name + '.log')).read_text().splitlines():
                    if 'failed to start daemon' in line or 'level=error' in line:
                        print(line[:400], file=sys.stderr)
            raise
        assert not busy
        link = work / 'api'
        link.symlink_to(runtime / key / 'engine.sock')
        assert link.is_socket()

        def docker(*args):
            # Use a short, explicit socket path and empty config even on errors.
            return subprocess.run(['/usr/bin/docker', '--host', 'unix://' + str(link), *args],
                                  cwd=checkout, env={'PATH': '/usr/bin', 'HOME': str(config)},
                                  timeout=35, stdout=subprocess.PIPE, text=True, check=True).stdout.strip()

        assert docker('info', '--format', '{{.Driver}} {{.DockerRootDir}}') == 'overlay2 /var/lib/docker'
        return unit, docker, stores / key

    def stop(unit, crash=False, drain=False):
        runtime = clients[unit]
        if drain:
            # Whole-group stop need not give the daemon time to flush. Exercise
            # explicit SIGTERM separately, only in the test-owned service.
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            from native_engine import service_process
            scope = Path((root / unit / 'one.scope').read_text().strip())
            assert scope.name == unit + '.service'
            fd = service_process(scope, '/usr/bin/dockerd')
            try:
                signal.pidfd_send_signal(fd, signal.SIGTERM)
            finally:
                os.close(fd)
        else:
            args = ['kill', '--signal=KILL', '--kill-whom=all'] if crash else ['stop']
            subprocess.run(['systemctl', '--user', *args, unit + '.service'], check=True)
        for _ in range(100):
            if not runtime.exists():
                break
            time.sleep(.05)
        assert not runtime.exists()
        del clients[unit]

    def run(docker, script):
        return docker('run', '--rm', '--pull', 'never', '--network', 'none', '-v', 'fixture:/data',
                      'local/storage:test', '/busybox', 'sh', '-ec', script)

    def check_inputs(docker, expected):
        result = docker('compose', 'run', '--rm', '--pull', 'never', '-T', 'inputs', '/busybox', 'sh', '-ec', '''
            test -f /parent/private
            if (echo changed >/seed) 2>/dev/null; then exit 1; fi
            echo added >/api/extra
            /busybox cat /seed /api/response /scripts/load
        ''')
        assert result == 'seed' + expected + 'stress'

    def check_build_context(docker):
        # A bind grant is not a build-context filter. Only synthetic data here.
        checkout = root / 'one'
        (checkout / 'Contextfile').write_text('FROM scratch\nCOPY . /context/\n')
        for expected, excludes in [('hidden', '*\n!busybox\n'),
                                   ('visible', '*\n!busybox\n!mocks/private\n')]:
            (checkout / 'Contextfile.dockerignore').write_text(excludes)
            docker('build', '--network=none', '--progress=quiet', '-f', 'Contextfile', '-t', 'local/context:test', '.')
            actual = docker('run', '--rm', '--pull', 'never', '--network', 'none', 'local/context:test',
                            '/context/busybox', 'sh', '-ec',
                            'if test -f /context/mocks/private; then echo visible; else echo hidden; fi')
            assert actual == expected
        print('Client build context independent of engine bind grants.', flush=True)

    def seed(docker, mark):
        assert not docker('image', 'ls', '-q') and not docker('volume', 'ls', '-q')
        docker('build', '--network=none', '--progress=quiet', '-t', 'local/storage:test', '.')
        run(docker, f'echo {mark} >/data/marker; /busybox chown 1001:1001 /data/marker; /busybox sync')
        return docker('image', 'inspect', '--format', '{{.Id}}', 'local/storage:test')

    def verify(docker, mark, image):
        assert docker('image', 'inspect', '--format', '{{.Id}}', 'local/storage:test') == image
        assert run(docker, '/busybox stat -c %u:%g /data/marker; /busybox cat /data/marker') == '1001:1001\n' + mark

    try:
        first, one, store = start()
        image = seed(one, 'one')
        (root / 'one/mocks/wiremock/response').write_text('refreshed')
        check_inputs(one, 'refreshed')
        assert (root / 'one/mocks/wiremock/extra').read_text() == 'added\n'
        check_build_context(one)
        start(busy=True)
        second, two, _ = start('two')
        other = seed(two, 'two')
        check_inputs(two, 'two')
        verify(one, 'one', image)
        verify(two, 'two', other)
        stop(second)
        if networked:
            online, host, _ = start(policy='host')
            network_image = seed(host, 'networked')
            verify(one, 'one', image)
            stop(online)
            online, host, _ = start(policy='host')
            verify(host, 'networked', network_image)
            stop(online)
            print('Restricted and Networked stores separated across restart.', flush=True)
        stop(first, drain=True)
        assert 'Daemon shutdown complete' in (root / first / 'one.log').read_text()
        first, one, _ = start()
        verify(one, 'one', image)
        check_inputs(one, 'refreshed')
        print('Live Compose binds, exclusive ownership and restart passed.', flush=True)
        run(one, 'echo synced >/data/marker; /busybox sync')
        one('run', '-d', '--network', 'none', '--pull', 'never', 'local/storage:test', '/busybox', 'sleep', '120')
        stop(first, crash=True)
        first, one, _ = start()
        verify(one, 'synced', image)
        assert not one('ps', '-q')
        stop(first)
        dispose(store)
        first, one, _ = start()
        assert not one('image', 'ls', '-q') and not one('volume', 'ls', '-q')
        stop(first)
        second, two, _ = start('two')
        verify(two, 'two', other)
        stop(second)
        print('Synced data survived SIGKILL; disposal left sibling intact.', flush=True)
        small, limited, _ = start(kind='limited')
        image = seed(limited, 'limited')
        result = run(limited, '''
            status=0
            output=$(/busybox dd if=/dev/zero of=/data/fill bs=1M count=80 2>&1) || status=$?
            /busybox rm /data/fill
            test "$status" -ne 0
            echo "$output" | /busybox grep 'No space left on device'
        ''')
        assert 'No space left' in result
        verify(limited, 'limited', image)
        stop(small)
        print('64 MiB disposable filesystem: ENOSPC, release and reuse passed.')
    finally:
        for unit in clients:
            subprocess.run(['systemctl', '--user', 'stop', unit + '.service'], check=False)
        if any(path.exists() for path in clients.values()):
            raise RuntimeError(f'engine still stopping; retain {root}')
        for path in stores.iterdir():
            dispose(path)
        shutil.rmtree(root)


if __name__ == '__main__':
    if sys.argv[1:2] == ['--serve']:
        serve(*sys.argv[2:])
    else:
        import argparse
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument('--networked', action='store_true')
        parser.add_argument('prefix', type=Path, nargs='?', default=Path('/usr'))
        args = parser.parse_args()
        prefix = args.prefix.resolve(strict=True)
        for binary in ('rootlesskit', 'socat', 'busybox'):
            assert os.access(prefix / 'bin' / binary, os.X_OK)
        test(Path(tempfile.mkdtemp(prefix='storage.', dir=Path.home())).resolve(), prefix, args.networked)
