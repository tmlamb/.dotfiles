"""Fixed host installations shared by launcher and doctor. No project inputs."""
import json
import os
from pathlib import Path
import re
import stat
import sys


VERSION = r'[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}'


def read_file(path, limit=1024 * 1024):
    # Also used for untrusted project manifests. Never follow a link or wait
    # for a FIFO writer, and bound reads even if the file grows.
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError
    return data.decode('utf-8')


def mount_points():
    # mountinfo encodes whitespace and backslashes as octal escapes.
    for row in Path('/proc/self/mountinfo').read_text(errors='surrogateescape').split('\n'):
        if row:
            yield Path(re.sub(r'\\([0-7]{3})', lambda m: chr(int(m[1], 8)), row.split(' ')[4]))


class Toolchains:
    def __init__(self, home):
        self.home = home
        self.modules = home / '.local/lib/node_modules'
        self.mounts = set(mount_points())
        self.checked = {}

    def check(self, path, *, directory=False, executable=False, recursive=True):
        # Stop at the approved base. A separately mounted home is fine, a
        # mount over a tool or anywhere inside a recursive bind is not.
        base = self.home if path.is_relative_to(self.home) else Path('/usr')
        # /usr ownership follows the system root even inside a user namespace
        # where the host's root UID is unmapped. Home tools belong to the user.
        owner = os.getuid() if base == self.home else base.stat().st_uid
        current = base
        for part in path.relative_to(base).parts:
            current /= part
            info = current.lstat()
            if (stat.S_ISLNK(info.st_mode) or current in self.mounts
                    or info.st_uid != owner or info.st_mode & 0o022):
                raise ValueError(f'unsafe link, mount or permissions at {current}')
        if directory:
            if not stat.S_ISDIR(info.st_mode) or (recursive and any(m.is_relative_to(path) for m in self.mounts)):
                raise ValueError(f'invalid runtime directory or nested mount at {path}')
        elif not stat.S_ISREG(info.st_mode) or (executable and not os.access(path, os.X_OK)):
            raise ValueError(f'invalid runtime file at {path}')
        self.checked[path] = info
        return path

    def pin(self, path):
        # Do not re-resolve a validated path at bind time. Directory contents
        # remain a trusted host installation; this is not a recursive snapshot.
        expected = self.checked[path]
        fd = os.open(path, os.O_PATH | os.O_NOFOLLOW)
        actual = os.fstat(fd)
        if (not os.path.samestat(actual, expected) or actual.st_ctime_ns != expected.st_ctime_ns
                or os.readlink(f'/proc/self/fd/{fd}') != str(path)):
            os.close(fd)
            raise ValueError(f'changed tool source: {path}')
        os.set_inheritable(fd, True)
        return fd

    def metadata(self, path):
        try:
            data = json.loads(read_file(self.check(path)))
        except (ValueError, RecursionError):
            raise ValueError(f'invalid tool metadata at {path}') from None
        if not isinstance(data, dict):
            raise ValueError(f'invalid tool metadata at {path}')
        return data

    def package(self, root, name):
        data = self.metadata(root / 'package.json')
        version = data.get('version')
        if data.get('name') != name or not isinstance(version, str) or not re.fullmatch(VERSION, version):
            raise ValueError(f'invalid {name} installation at {root}')
        return version

    def node(self):
        return self.check(self.home / '.local/bin/node', executable=True)

    def npm(self):
        root = self.check(self.modules / 'npm', directory=True)
        for name in ('npm', 'npx'):
            self.check(root / 'bin' / (name + '-cli.js'), executable=True)
        self.check(root / 'lib/cli.js')
        return root, self.package(root, 'npm')

    def pnpm_release(self, entry):
        self.check(entry, directory=True)
        if not os.path.lexists(entry / '.corepack'):
            return False  # incomplete download, not an installed release
        data = self.metadata(entry / '.corepack')
        locator = data.get('locator')
        bins = data.get('bin')
        if (self.package(entry, 'pnpm') != entry.name or not isinstance(locator, dict)
                or locator.get('name') != 'pnpm' or locator.get('reference') != entry.name
                or not isinstance(bins, dict)):
            raise ValueError('inconsistent Corepack release')
        for cli in ('pnpm', 'pnpx'):
            script = bins.get(cli)
            if script not in (f'./bin/{cli}.cjs', f'./bin/{cli}.mjs'):
                raise ValueError(f'unsupported {cli} entry point')
            self.check(entry / script)
        return True

    def pnpm(self):
        root = self.modules / 'corepack'
        cache = self.home / '.cache/node/corepack'
        releases = cache / 'v1/pnpm'
        if not os.path.lexists(root) or not os.path.lexists(releases):
            return None, {}, '', []
        self.package(root, 'corepack')
        self.check(root / 'dist', directory=True)
        self.check(root / 'dist/lib/corepack.cjs')
        for cli in ('pnpm', 'pnpx'):
            self.check(root / 'dist' / (cli + '.js'), executable=True)
        pins, rejected = {}, []
        # Only individual releases are recursively bound, never this parent.
        for entry in self.check(releases, directory=True, recursive=False).iterdir():
            if not re.fullmatch(VERSION, entry.name):
                continue
            try:
                if self.pnpm_release(entry):
                    pins[entry.name] = entry
            except (OSError, ValueError):
                rejected.append(entry.name)
        default = cache / 'lastKnownGood.json'
        selected = self.metadata(default).get('pnpm') if os.path.lexists(default) else None
        # Preserve an exact default even when unavailable. With downloads off,
        # Corepack must fail rather than substitute a different cached version.
        if selected is not None and (not isinstance(selected, str) or not re.fullmatch(VERSION, selected)):
            raise ValueError('unsupported Corepack default')
        return root, pins, selected or '', sorted(rejected)

    def neovim(self):
        local = Path('/usr/local')
        editor = local / 'bin/nvim'
        if not os.path.lexists(editor):
            return []  # distro Neovim, if installed, is already in /usr
        runtime = local / 'share/nvim/runtime'
        parser = local / 'lib/nvim/parser'
        paths = [self.check(editor, executable=True), self.check(runtime, directory=True)]
        self.check(runtime / 'filetype.lua')
        if os.path.lexists(parser):
            paths.append(self.check(parser, directory=True))
        return paths


def grants(home, mode):
    tools = Toolchains(home)
    args = []

    def bind(source, target):
        args.extend(['--ro-bind-fd', str(tools.pin(source)), target])

    bind(tools.node(), '/opt/node/bin/node')
    bind(tools.npm()[0], '/opt/node/lib/node_modules/npm')
    for name in ('npm', 'npx'):
        args.extend(['--symlink', f'../lib/node_modules/npm/bin/{name}-cli.js', '/opt/node/bin/' + name])

    def data_file(target, contents, mode):
        fd = os.memfd_create('sandbox-tool')
        os.write(fd, contents.encode())
        os.lseek(fd, 0, os.SEEK_SET)
        os.set_inheritable(fd, True)
        args.extend(['--perms', mode, '--ro-bind-data', str(fd), target])

    def unavailable(directory, *names):
        # Leave missing commands absent. If /usr would provide a different
        # executable, shadow it with an explicit error on the approved PATH.
        print(f'sandbox: disabled {", ".join(names)}; run sandbox doctor on the host', file=sys.stderr)
        for name in names:
            if os.path.lexists('/usr/bin/' + name):
                data_file(f'/opt/{directory}/bin/{name}',
                          f'#!/usr/bin/sh\necho "sandbox: {name} disabled; run sandbox doctor on the host" >&2\nexit 127\n',
                          '0555')

    try:
        root, pins, default, rejected = tools.pnpm()
    except (ValueError, OSError):
        unavailable('node', 'pnpm', 'pnpx')
        root = None
    if root:
        if rejected:
            print(f'sandbox: skipped invalid pnpm releases: {", ".join(rejected)}; run sandbox doctor on the host', file=sys.stderr)
        for part in ('dist', 'package.json'):
            bind(root / part, '/opt/node/lib/node_modules/corepack/' + part)
        for cli in ('pnpm', 'pnpx'):
            args.extend(['--symlink', f'../lib/node_modules/corepack/dist/{cli}.js', '/opt/node/bin/' + cli])
        for version, directory in pins.items():
            bind(directory, '/opt/corepack/v1/pnpm/' + version)
        if default:
            data_file('/opt/corepack/lastKnownGood.json', json.dumps({'pnpm': default}), '0444')
        args.extend(['--setenv', 'COREPACK_HOME', '/opt/corepack', '--setenv', 'COREPACK_DEFAULT_TO_LATEST', '0',
                     '--setenv', 'COREPACK_ENABLE_NETWORK', '0', '--setenv', 'pnpm_config_pm_on_fail', 'ignore',
                     '--setenv', 'pnpm_config_store_dir', '/var/cache/agent/pnpm-store'])
    if mode == 'workspace':
        try:
            paths = tools.neovim()
        except (ValueError, OSError):
            unavailable('nvim', 'nvim')
            paths = []
        for path in paths:
            bind(path, '/opt/nvim/' + str(path.relative_to('/usr/local')))
    return args
