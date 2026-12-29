"""Read-only host diagnostics. Never load a project, shell config or Pi account."""
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys


LIB = Path(__file__).resolve().parent
REPO = LIB.parents[3]
CGROUPS = Path('/sys/fs/cgroup')
RUNTIME = Path(f'/run/user/{os.geteuid()}')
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


def run(*args):
    # Only fixed host tools, in a neutral directory. Never relay their errors,
    # environment, unit contents or unvalidated output to the terminal.
    try:
        result = subprocess.run(args, cwd='/', stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=5, check=True)
        return result.stdout.decode('ascii', errors='replace')
    except (OSError, subprocess.SubprocessError):
        return None


def version(output):
    match = re.search(r'\b(?:v)?([0-9]+(?:\.[0-9]+){0,3}[a-z]?)\b', (output or '')[:100])
    return match[1] if match else ''


def executable(path):
    return path.is_file() and os.access(path, os.X_OK)


def properties(unit, *keys):
    output = run('/usr/bin/systemctl', '--user', 'show', '--property=' + ','.join(keys),
                 *([unit] if unit else []))
    return dict(line.split('=', 1) for line in (output or '').splitlines() if '=' in line)


class Report:
    def __init__(self):
        self.errors = self.warnings = 0

    def section(self, label, probe, *args):
        try:
            probe(self, *args)
        except (OSError, RuntimeError, ValueError):
            self.check(False, label, 'could not inspect a prerequisite; check permissions and broken links')

    def check(self, ok, label, fix, *, optional=False, detail=''):
        if ok:
            print(f'PASS  {label}' + (f' ({detail})' if detail else ''))
        elif optional:
            self.warnings += 1
            print(f'WARN  {label}: {fix}')
        else:
            self.errors += 1
            print(f'FAIL  {label}: {fix}')
        return bool(ok)


def host_checks(report, home):
    report.check(os.geteuid() != 0 and home.parent == Path('/home')
                 and home.is_dir() and home.resolve() == home and home.stat().st_uid == os.geteuid(),
                 'Account', 'run as the owner of a physical /home/USER, not root')
    merged = all(Path('/', item).exists() and Path('/', item).resolve() == Path('/usr', item).resolve()
                 for item in ('bin', 'sbin', 'lib', 'lib64'))
    report.check(merged, 'Merged /usr', 'check /bin, /sbin, /lib and /lib64 against /usr')
    safe = True
    for name in ('.local', '.local/state', '.local/state/sandbox', '.local/state/sandbox/vms'):
        path = home / name
        if not os.path.lexists(path):
            break
        info = path.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022
                or ('sandbox' in name and stat.S_IMODE(info.st_mode) != 0o700)):
            safe = False
            break
    report.check(safe, 'Sandbox state parents', 'check ownership, links and 0700 mode under ~/.local/state/sandbox')
    report.check(sys.version_info >= (3, 11), 'Python', 'install Python 3.11+', detail=sys.version.split()[0])
    report.check(os.access('/dev/kvm', os.R_OK | os.W_OK), 'KVM', 'enable virtualization and check /dev/kvm permissions')
    for tool, flag in [('qemu-system-x86_64', '--version'), ('git', '--version'), ('jq', '--version'),
                       ('tmux', '-V'), ('zsh', '--version'), ('script', '--version'), ('findmnt', '--version')]:
        installed = version(run('/usr/bin/' + tool, flag))
        report.check(installed, tool, f'install or repair /usr/bin/{tool}', detail=installed)
    fzf = run('/usr/bin/fzf', '--help') or ''
    report.check(all(flag in fzf for flag in ('--id-nth', '--accept-nth', '--footer', '--with-shell')),
                 'fzf picker features', 'upgrade fzf for item tracking and footer actions',
                 detail=version(run('/usr/bin/fzf', '--version')))


def systemd_checks(report):
    flags = run('/usr/bin/systemd-run', '--help') or ''
    manager = properties('', 'Version', 'ControlGroup')
    report.check('--expand-environment' in flags and '--scope' in flags and manager.get('ControlGroup'),
                 'systemd user manager and scope support', 'check systemctl --user status and systemd-run version',
                 detail=version(manager.get('Version')))
    group = manager.get('ControlGroup', '')
    controllers = set()
    if group.startswith('/') and '..' not in Path(group).parts:
        try:
            controllers = set((CGROUPS / group.lstrip('/') / 'cgroup.controllers').read_text().split())
        except OSError:
            pass
    missing = {'cpu', 'memory', 'pids'} - controllers
    report.check(not missing, 'Delegated cgroup v2 controllers', 'check user manager delegation: ' + ', '.join(sorted(missing)))
    sock = properties('pi-broker.socket', 'ActiveState', 'SubState', 'Listen', 'UnitFileState', 'NeedDaemonReload')
    service = properties('pi-broker.service', 'LoadState', 'ActiveState', 'NeedDaemonReload')
    report.check(service.get('LoadState') == 'loaded' and service.get('NeedDaemonReload') == 'no'
                 and sock.get('NeedDaemonReload') == 'no', 'Broker units', 'restore pi-broker units and run systemctl --user daemon-reload')
    if service.get('ActiveState') == 'failed':
        report.check(False, 'Broker service', 'inspect systemctl --user status pi-broker.service')
    # Connecting would activate a dormant broker. Inspect the manager and inode only.
    path = RUNTIME / 'pi-broker.sock'
    ready = (sock.get('ActiveState') == 'active' and sock.get('SubState') in ('listening', 'running')
             and sock.get('Listen') == f'{path} (Stream)' and path.is_socket() and not path.is_symlink()
             and path.stat().st_uid == os.geteuid() and stat.S_IMODE(path.stat().st_mode) == 0o600)
    report.check(ready, 'Pi broker socket', 'check socket ownership/mode and systemctl --user enable --now pi-broker.socket')
    if ready:
        report.check(sock.get('UnitFileState') == 'enabled', 'Socket starts on login',
                     'systemctl --user enable pi-broker.socket', optional=True)


def installation(report, home):
    packages = {
        'bin': ['.local/scripts/sandbox', '.local/scripts/zipline', '.local/lib/sandbox/doctor.py',
                '.local/lib/zipline/status.py', '.local/lib/zipline/vm.mjs',
                '.local/lib/zipline/vm-inventory.py', '.local/lib/zipline/vm-docker-runc.py']
               + ['.local/lib/zipline/vm-' + name + '.mjs' for name in
                  ('github', 'ingress', 'network', 'pi', 'profile', 'usage')]
               + ['.local/lib/zipline/profile/' + name for name in
                  ('.zshrc', 'build', 'install', 'node', 'node.versions', 'p10k.zsh', 'parsers.lua', 'pi', 'plugins', 'toolchain-env')]
               + ['.local/lib/zipline/' + name + '.sh' for name in
                  ('context', 'core', 'git', 'github', 'sandbox-agent', 'sync', 'tmux', 'ui', 'workspace', 'worktree',
                   'vm', 'vm-build', 'vm-paths', 'vm-disks', 'vm-menu', 'vm-owner', 'vm-install', 'vm-profile')],
        'pi-broker': ['.local/lib/pi-broker/' + name for name in ('extension.ts', 'main.mjs', 'broker.mjs', 'server.mjs')]
                     + ['.config/systemd/user/pi-broker.socket', '.config/systemd/user/pi-broker.service'],
        'tmux': ['.tmux.conf'], 'zsh': ['.zshrc'], 'nvim': ['.config/nvim/init.lua', '.config/nvim/parsers.txt'],
        'pi': ['.pi/agent/extensions/zipline.ts'],
    }
    for package, names in packages.items():
        bad = [name for name in names if not (home / name).is_file()
               or (home / name).resolve() != (REPO / package / name).resolve()]
        report.check(not bad, 'Stow ' + package, f'check stow --no-folding {package}: ' + ', '.join(bad),
                     optional=package not in ('bin', 'pi-broker'))
    updater = home / '.local/scripts/pi-update'
    report.check(executable(updater) and updater.resolve() == REPO / 'bin/.local/scripts/pi-update',
                 'Pi updater', 'restow the bin package', optional=True)


SDK = '@earendil-works/pi-coding-agent'


def managed_version(home):
    release = read_file(home / '.pi/agent/install/current-version', 128).strip()
    if not re.fullmatch(VERSION, release):
        raise ValueError('invalid managed Pi version')
    return release


def broker_version():
    # MainPID is the host PID even with PrivatePIDs=yes. Only accept our
    # readiness marker, never display arbitrary process arguments.
    service = properties('pi-broker.service', 'ActiveState', 'MainPID')
    if service.get('ActiveState') == 'inactive':
        return 'inactive'
    if service.get('ActiveState') != 'active':
        return 'unavailable'
    pid = service.get('MainPID', '')
    if pid.isdecimal() and int(pid) > 0:
        try:
            title = read_file(Path('/proc') / pid / 'cmdline', 4096).split('\0', 1)[0]
            match = re.fullmatch('pi-broker:(' + VERSION + ')', title)
            if match:
                return match[1]
        except (OSError, ValueError):
            pass
    return 'unknown'


def sdk_versions(report, home):
    try:
        release = managed_version(home)
    except (OSError, ValueError):
        return  # Already reported by the managed CLI check.
    broker = broker_version()
    report.check(broker in (release, 'inactive'), 'Broker SDK',
                 f'{broker}; run pi-update --sync when idle', optional=True, detail=broker)
    try:
        pin = json.loads(read_file(REPO / 'pi/package.json'))['devDependencies'][SDK]
        if not isinstance(pin, str) or not re.fullmatch(VERSION, pin):
            raise ValueError
    except (OSError, ValueError, KeyError, TypeError, RecursionError):
        pin = 'unknown'
    report.check(pin == release, 'Extension SDK target', f'{pin}; run pi-update --sync', optional=True, detail=pin)


def runtimes(report, home):
    install = home / '.pi/agent/install'
    try:
        release = managed_version(home)
    except (ValueError, OSError):
        release = ''
    root = install / 'releases' / release
    cli = root / 'node_modules/.bin/pi'
    sdk = root / 'node_modules/@earendil-works/pi-coding-agent/dist/index.js'
    report.check(re.fullmatch(VERSION, release) and root.resolve() == root and executable(cli)
                 and cli.resolve().is_relative_to(root) and sdk.is_file() and sdk.resolve().is_relative_to(root),
                 'Managed Pi CLI and SDK', 'repair ~/.pi/agent/install and its current release', detail=release)
    node = home / '.local/bin/node'
    npm = home / '.local/lib/node_modules/npm/bin/npm-cli.js'
    report.check(node.resolve() == node and executable(node) and npm.resolve() == npm and npm.is_file(),
                 'Managed Node and npm', 'restore the Node distribution under ~/.local')
    runtime = home / '.local/state/sandbox/gondolin-0.15.0'
    ready = runtime / 'ready-v2.ext4'
    report.check(runtime.resolve() == runtime and ready.is_file() and not ready.is_symlink()
                 and ready.stat().st_size == 32 << 30 and (runtime / 'profile-v2.tar.gz').is_file()
                 and (runtime / 'node_modules/.bin/gondolin').is_file() and (runtime / 'image/manifest.json').is_file(),
                 'Gondolin runtime and prepared template', 'run bash bin/.local/lib/zipline/vm.sh install from the dotfiles repo')


def main(args):
    if args:
        print('Usage: sandbox doctor')
        return 0 if args in (['--help'], ['-h']) else 2
    home = Path.home()
    report = Report()
    report.section('Host', host_checks, home)
    report.section('systemd', systemd_checks)
    report.section('Installation', installation, home)
    report.section('Runtimes', runtimes, home)
    report.section('Pi versions', sdk_versions, home)
    print(f'{report.errors} failed, {report.warnings} warnings')
    return int(bool(report.errors))


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
