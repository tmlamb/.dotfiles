"""Generate a self-contained probe for a temporary scope. No host secret values."""
import errno
import os
from pathlib import Path
import shutil
import sys


def namespaces():
    return {key: os.readlink('/proc/self/ns/' + key) for key in ('user', 'mnt', 'pid', 'ipc', 'uts', 'net')}


def check_descriptors(role):
    # Enumerating /proc/self/fd briefly opens its own descriptor. Only count
    # descriptors that are still open once listdir has returned.
    for number in os.listdir('/proc/self/fd'):
        try:
            os.fstat(int(number))
        except OSError as exc:
            if exc.errno == errno.EBADF:  # the directory handle closed
                continue
            raise
        assert int(number) <= 2, (role, 'unexpected descriptor', number)


def check(role, tree, host, outside):
    check_descriptors(role)
    assert role in ('pi', 'pi-networked', 'shell', 'editor', 'post-editor', 'networked', 'prefetch',
                    'forwarded', 'context', 'directory-ro', 'directory-rw', 'directory-networked')
    pi = role in ('pi', 'pi-networked')
    prefetch = role == 'prefetch'
    workspace = not (pi or prefetch)
    network = role in ('networked', 'pi-networked', 'prefetch', 'directory-networked')
    clipboard = role in ('editor', 'post-editor')
    home = Path('/tmp' if prefetch else '/home/agent')
    cache = Path('/var/cache/agent')
    agent = Path('/var/lib/pi-agent')
    runtime = Path('/run/agent')
    # Expectations come from fixture arguments, never from the mounted tree
    # or the launcher's policy output. A synthetic home replaces the real home.
    directory = role.startswith('directory-')
    tree = Path(sys.argv[2] if directory else tree)
    context = Path(sys.argv[2]) if role == 'context' else None
    members = [tree, Path(sys.argv[3])] if context else [tree]
    masks = [tree / label for label in sys.argv[3:]] if directory else []
    read_only = directory and role != 'directory-rw'

    for name, current in namespaces().items():
        assert current != outside[name], (role, name)
    if network:
        assert Path('/etc/resolv.conf').read_text() == 'nameserver 10.0.2.3\n', role
        assert 'uplink0' in Path('/proc/net/route').read_text(), role
    status = dict(line.split(':', 1) for line in Path('/proc/self/status').read_text().splitlines())
    for key in ('CapInh', 'CapPrm', 'CapEff', 'CapBnd', 'CapAmb'):
        assert int(status[key], 16) == 0, (role, key)
    assert int(status['NoNewPrivs']) == 1 and int(status['Seccomp']) == 2, role
    denied = {'MATRIX_SECRET', 'SSH_AUTH_SOCK', 'GPG_AGENT_INFO', 'DBUS_SESSION_BUS_ADDRESS',
              'TMUX', 'TMUX_PANE', 'DISPLAY', 'WAYLAND_DISPLAY', 'DOCKER_HOST', 'NPM_TOKEN',
              'DOCKER_CONFIG', 'DOCKER_CONTEXT', 'GITHUB_TOKEN', 'OPENAI_API_KEY', 'AWS_SECRET_ACCESS_KEY'}
    assert not denied.intersection(os.environ), (role, sorted(denied.intersection(os.environ)))
    assert os.environ['HOME'] == str(home) and os.environ['XDG_CACHE_HOME'] == str(cache), role
    assert os.environ['XDG_RUNTIME_DIR'] == str(runtime), role
    if workspace:
        assert os.environ['ZIPLINE_SANDBOX_NETWORK'] == ('host' if network else 'none'), role
    if pi:
        assert os.environ['PI_SANDBOX_NETWORK'] == ('host' if network else 'none'), role
    assert ('PI_CODING_AGENT_DIR' in os.environ) == pi, role
    # Resolve tools from the actual Pi tool, shell or Neovim job PATH. Never
    # substitute the host's global npm installation for the approved runtime.
    for tool in ('node', 'npm', 'npx'):
        assert shutil.which(tool) == '/opt/node/bin/' + tool, (role, tool)
    if not prefetch and Path('/opt/corepack').exists():
        for tool in ('pnpm', 'pnpx'):
            assert shutil.which(tool) == '/opt/node/bin/' + tool, (role, tool)
    assert not any(path.startswith(host + '/') for path in os.get_exec_path()), role
    for file in ('/run/user', '/run/docker.sock', '/var/run/docker.sock', '/dev/kvm', '/dev/vhost-vsock',
                 '/dev/fuse', '/dev/net/tun', '/run/dbus/system_bus_socket', '/run/agent/forward',
                 host + '/.pi', host + '/.ssh', host + '/.dotfiles', host + '/.local/state/sandbox',
                 host + '/.npmrc', str(tree.parent / 'matrix-private')):
        if Path(file) == tree or (role == 'forwarded' and file == '/run/agent/forward'):
            continue
        assert not os.path.lexists(file), (role, file)

    for file, allowed in (('/opt/workspace', workspace), ('/opt/pi', pi), ('/opt/pi-profile', pi),
                          ('/opt/package-lock.json', prefetch), ('/opt/npm-prefetch.mjs', prefetch),
                          ('/etc/resolv.conf', network), ('/etc/ssl/cert.pem', network),
                          ('/home/agent', not prefetch), (agent, pi), (tree, not prefetch)):
        assert os.path.lexists(file) == allowed, (role, file)
        if allowed and str(file).startswith(('/opt/', '/etc/')):
            assert not os.access(file, os.W_OK), (role, file)
    sockets = {p.name for p in runtime.iterdir() if p.is_socket()}
    expected = {'pi-broker.sock'} if pi else {'yank.sock'} if clipboard else set()
    if role == 'forwarded':
        expected.add('forward')
    if role == 'editor':
        # Neovim creates its own RPC socket inside the private /run tmpfs.
        rpc = Path(sys.argv[2])
        assert rpc.parent == runtime and rpc.name.startswith('nvim.'), role
        expected.add(rpc.name)
    assert sockets == expected, (role, sockets)
    unread = runtime / 'zipline-unread'
    if pi and 'ZIPLINE_UNREAD' in os.environ:
        assert unread.is_fifo(), role
    else:
        assert not unread.exists(), role

    # Audit every writable mount, including unexpected ones outside known paths.
    writable = {'/proc', '/tmp', '/run', '/dev', '/dev/pts', '/dev/null', '/dev/zero',
                '/dev/full', '/dev/random', '/dev/urandom', '/dev/tty', str(cache), str(home)}
    if not prefetch and not read_only:
        writable.update(map(str, members))
    if pi:
        writable.add(str(agent))
    # Reject extra read-only grants too. Dynamic profile leaves are covered by
    # their destination prefixes, not by a snapshot of today's plugin versions.
    readonly = {'/', '/usr', '/usr/local', '/etc/passwd', '/etc/group', '/etc/hosts',
                '/etc/nsswitch.conf', '/opt/node/bin/node', '/opt/node/lib/node_modules/npm'}
    profiles = []
    if network:
        readonly.update(('/etc/resolv.conf', '/etc/ssl/cert.pem'))
    if prefetch:
        readonly.update(('/opt/package-lock.json', '/opt/npm-prefetch.mjs'))
    else:
        profiles.extend(('/opt/corepack/', '/opt/node/lib/node_modules/corepack/'))
    if pi:
        readonly.update(('/opt/pi/release', '/opt/pi-broker/extension.ts'))
        profiles.append('/opt/pi-profile/')
    if workspace:
        profiles.extend(('/opt/nvim/', '/opt/workspace/'))
        if not directory:
            readonly.update(str(member / '.git') for member in members)
    if clipboard or context:
        for member in members:
            bare = member.parent / '.bare'
            readonly.update(str(bare / item) for item in ('HEAD', 'objects', 'refs', 'packed-refs', 'shallow'))
            readonly.add(str(bare / 'worktrees' / member.name))
            assert not (bare / 'config').exists() and not (member.parent / 'sibling').exists(), role
            assert not (bare / 'worktrees' / 'sibling').exists(), role
    if context:
        for name in ('.zipline.json', 'AGENTS.md'):
            path = context / name
            readonly.add(str(path))
            assert path.is_file() and not os.access(path, os.W_OK), role
        assert not (context / 'private').exists() and not (context.parent / 'unselected').exists(), role
    if read_only:
        readonly.add(str(tree))
    for mask in masks:
        readonly.add(str(mask))
        assert mask.is_dir() and not list(mask.iterdir()) and not os.access(mask, os.W_OK), (role, mask)
    actual = set()
    endpoints = set()
    for row in Path('/proc/self/mountinfo').read_text().splitlines():
        fields = row.split()
        target = fields[4].replace(r'\040', ' ')
        if 'rw' in fields[5].split(','):
            actual.add(target)
        elif target.startswith('/run/'):
            endpoints.add(target)
        else:
            assert target in readonly or target.startswith(tuple(profiles)), (role, 'unexpected read-only mount', target)
    # Bubblewrap binds a terminal console only when launched with a TTY.
    if '/dev/console' in actual:
        assert Path('/dev/console').is_char_device(), role
        writable.add('/dev/console')
    mounted = {'/run/agent/pi-broker.sock'} if pi else {'/run/agent/yank.sock'} if clipboard else set()
    if role == 'forwarded':
        mounted.add('/run/agent/forward')
    if pi and 'ZIPLINE_UNREAD' in os.environ:
        mounted.add(str(unread))
    assert endpoints == mounted, (role, endpoints)
    assert actual == writable, (role, 'writable mount mismatch', actual ^ writable)
    if workspace and not directory:
        for member in members:
            assert (member / '.git').exists() and not os.access(member / '.git', os.W_OK), role
    if not prefetch:
        assert Path.cwd() == (context or tree), role
        for member in members:
            assert os.access(member, os.W_OK) == (not read_only), (role, member)
            if not read_only:
                (member / ('matrix-' + role)).touch()
    for directory in (home, cache):
        (directory / ('matrix-' + role)).touch()
    if pi:
        (agent / ('matrix-' + role)).touch()


if __name__ == '__main__':
    tree = Path(sys.argv[1]).resolve(strict=True)
    # Package only the probe and non-secret comparison data for the child.
    import inspect
    source = 'import errno, os, shutil, sys\nfrom pathlib import Path\n'
    source += inspect.getsource(namespaces) + inspect.getsource(check_descriptors) + inspect.getsource(check)
    source += f'facts = {str(tree), str(Path.home()), namespaces()!r}\n'
    source += 'check(sys.argv[1], *facts)\n'
    (tree / 'matrix.py').write_text(source)
