"""Read-only host diagnostics. Never load a project, shell config or Pi account."""
import json
import os
from pathlib import Path
import re
import runpy
import stat
import subprocess
import sys


LIB = Path(__file__).resolve().parent
REPO = LIB.parents[3]
CGROUPS = Path('/sys/fs/cgroup')
RUNTIME = Path(f'/run/user/{os.geteuid()}')
sys.path.insert(0, str(LIB))
from toolchains import VERSION, Toolchains, read_file


def run(*args, pass_fds=()):
    # Only fixed host tools, in a neutral directory. Never relay their errors,
    # environment, unit contents or unvalidated output to the terminal.
    try:
        result = subprocess.run(args, cwd='/', stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, pass_fds=pass_fds, timeout=5, check=True)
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
        self.node_version = ''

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
                 and home != Path('/home/agent') and home.is_dir() and home.resolve() == home and home.stat().st_uid == os.geteuid(),
                 'Account', 'run as the owner of a physical /home/USER, not root or agent')
    merged = all(Path('/', item).exists() and Path('/', item).resolve() == Path('/usr', item).resolve()
                 for item in ('bin', 'sbin', 'lib', 'lib64'))
    report.check(merged, 'Merged /usr', 'check /bin, /sbin, /lib and /lib64 against /usr')
    safe = True
    for name in ('.local', '.local/state', '.local/state/sandbox', '.local/state/sandbox/projects'):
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
    report.check(hasattr(os, 'unshare') and hasattr(os, 'setns'), 'Network namespace support',
                 'install Python 3.12+ for Networked panes')
    for tool, flag in [('bwrap', '--version'), ('git', '--version'), ('jq', '--version'),
                       ('ip', '-V'), ('nft', '--version'), ('slirp4netns', '--version'),
                       ('tmux', '-V'), ('zsh', '--version'), ('script', '--version'), ('findmnt', '--version')]:
        installed = version(run('/usr/bin/' + tool, flag))
        report.check(installed, tool, f'install or repair /usr/bin/{tool}', detail=installed)
    fzf = run('/usr/bin/fzf', '--help') or ''
    report.check(all(flag in fzf for flag in ('--id-nth', '--accept-nth', '--footer', '--with-shell')),
                 'fzf picker features', 'upgrade fzf for item tracking and footer actions',
                 detail=version(run('/usr/bin/fzf', '--version')))


def isolation(report, home):
    # Exercise the actual filter and namespace flags without a checkout, host
    # home, runtime socket, temporary scope or persistent sandbox state.
    if sys.version_info < (3, 11) or os.geteuid() == 0:
        return
    try:
        fd = runpy.run_path(str(LIB / 'policy.py'))['filter_fd']()
    except (OSError, RuntimeError, KeyError, AttributeError, SyntaxError):
        report.check(False, 'Seccomp filter', 'restore policy.py and install compatible libseccomp')
        return
    try:
        args = ['/usr/bin/bwrap', '--seccomp', str(fd), '--unshare-all', '--unshare-user', '--disable-userns',
                '--cap-drop', 'ALL', '--die-with-parent', '--new-session', '--clearenv', '--ro-bind', '/usr', '/usr',
                '--proc', '/proc', '--dev', '/dev', '--symlink', 'usr/lib', '/lib', '--symlink', 'usr/lib64', '/lib64']
        ok = run(*args, '--', '/usr/bin/true', pass_fds=(fd,)) is not None
        report.check(ok, 'User namespaces and seccomp', 'check Bubblewrap, user namespace policy and libseccomp')
        if ok:
            # Never execute a redirected binary, even in the diagnostic sandbox.
            try:
                tools = Toolchains(home)
                node = tools.pin(tools.node())
            except (ValueError, OSError):
                return  # runtimes() reports the invalid installation
            try:
                os.lseek(fd, 0, os.SEEK_SET)
                output = run(*args, '--ro-bind-fd', str(node), '/node', '--', '/node', '--version', pass_fds=(fd, node))
            finally:
                os.close(node)
            actual = version(output)
            if re.fullmatch(VERSION, actual):
                report.node_version = actual
            report.check(report.node_version, 'Node runtime', 'repair ~/.local/bin/node and its shared libraries', detail=actual)
    finally:
        os.close(fd)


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


def docker_checks(report, home):
    # RootlessKit is also the launcher's opt-in signal. Never acquire a
    # lease, connect to a socket or start a service from diagnostics.
    if not executable(Path('/usr/bin/rootlesskit')):
        return
    # Missing client plugins limit Compose/builds, not the engine itself.
    for plugin in ('docker-compose', 'docker-buildx'):
        report.check(executable(Path('/usr/lib/docker/cli-plugins') / plugin), plugin,
                     f'install {plugin} via Ansible tag sandbox_docker', optional=True)
    sys.path.insert(0, str(LIB.parent / 'zipline'))
    helpers = ('zipline/docker.py', 'zipline/docker_forward.py', 'zipline/docker_shell.py',
               'sandbox/docker_session.py', 'sandbox/docker_engine.py', 'sandbox/docker_inputs.py')
    missing = [name for name in helpers if not (home / '.local/lib' / name).is_file()
               or (home / '.local/lib' / name).resolve() != LIB.parent / name]
    report.check(not missing, 'Docker helpers', 'restow bin: ' + ', '.join(missing), optional=True)
    try:
        from docker_shell import preflight
        preflight('host')  # includes Restricted prerequisites plus slirp, nft and TUN
    except ValueError as exc:
        report.check(False, 'Optional Docker prerequisites', str(exc), optional=True)
    except (ImportError, OSError, subprocess.SubprocessError):
        report.check(False, 'Optional Docker prerequisites', 'check sandbox_docker provisioning', optional=True)
    else:
        report.check(True, 'Optional Docker prerequisites', '')


def installation(report, home):
    packages = {
        'bin': ['.local/scripts/sandbox', '.local/scripts/zipline', '.local/lib/zipline/status.py',
                '.local/lib/sandbox/policy.py', '.local/lib/sandbox/forward.py',
                '.local/lib/sandbox/toolchains.py',
                '.local/lib/sandbox/clipboard.py', '.local/lib/sandbox/egress.py',
                '.local/lib/sandbox/workspace.lua', '.local/lib/sandbox/workspace.zsh']
               + ['.local/lib/zipline/' + name + '.sh' for name in
                  ('context', 'core', 'git', 'github', 'sandbox-agent', 'sync', 'tmux', 'ui', 'workspace', 'worktree')],
        'pi-broker': ['.local/lib/pi-broker/' + name for name in ('extension.ts', 'main.mjs', 'broker.mjs', 'server.mjs')]
                     + ['.config/systemd/user/pi-broker.socket', '.config/systemd/user/pi-broker.service'],
        'tmux': ['.tmux.conf'], 'zsh': ['.zshrc'], 'nvim': ['.config/nvim/init.lua'],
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
    try:
        editor = Toolchains(home).neovim() or executable(Path('/usr/bin/nvim'))
    except (ValueError, OSError):
        report.check(False, 'Neovim', 'repair the local binary, runtime and parser paths under /usr/local')
    else:
        report.check(editor, 'Neovim', 'install Neovim with its matching runtime, or configure Vim', optional=True)
    for label, paths in [('Neovim plugins', ['.local/share/nvim/lazy/lazy.nvim', '.local/share/nvim/mason']),
                         ('Zsh profile', ['.oh-my-zsh/oh-my-zsh.sh', '.p10k.zsh', '.oh-my-zsh/plugins/zsh-autosuggestions',
                                          '.oh-my-zsh/custom/themes/powerlevel10k', '.cache/gitstatus/gitstatusd-linux-x86_64'])]:
        report.check(all((home / path).exists() for path in paths), label, 'restore optional profile components on the host', optional=True)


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


def project_node(report, project, manifest):
    # Compare against the actual isolated Node, not the shell's PATH. Do not
    # execute nvm, npm or version parsers supplied by the project.
    actual = report.node_version
    if not actual:
        return
    engines = manifest.get('engines')
    requirement = engines.get('node') if isinstance(engines, dict) else None
    if requirement is not None:
        match = re.fullmatch(r'(\^|>=|=)?\s*v?(' + VERSION + ')', requirement.strip()) if isinstance(requirement, str) else None
        if not match:
            report.check(False, 'Project Node engine', 'check unsupported engines.node range manually', optional=True)
        else:
            operator, required = match.groups()
            current = tuple(map(int, actual.split('.')))
            minimum = tuple(map(int, required.split('.')))
            if operator == '^':
                # A caret locks the first nonzero component, including 0.x.
                prefix = 1 if minimum[0] else 2 if minimum[1] else 3
                compatible = current >= minimum and current[:prefix] == minimum[:prefix]
            elif operator == '>=':
                compatible = current >= minimum
            else:
                compatible = current == minimum
            expected = (operator or '') + required
            report.check(compatible, 'Project Node engine',
                         f'requires {expected}, sandbox has {actual}; select a compatible host-managed Node runtime',
                         detail=f'{actual} satisfies {expected}')
    nvmrc = project / '.nvmrc'
    if os.path.lexists(nvmrc):
        try:
            pin = read_file(nvmrc, 128).strip().removeprefix('v')
        except (OSError, ValueError):
            pin = ''
        if re.fullmatch(VERSION, pin):
            report.check(pin == actual, 'Project .nvmrc', f'prefers {pin}, sandbox has {actual}',
                         optional=True, detail=pin)
        else:
            report.check(False, 'Project .nvmrc', 'expected a regular file with an exact Node version', optional=True)


def runtimes(report, home, project):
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
    tools = Toolchains(home)
    try:
        node = tools.node()
    except (ValueError, OSError):
        node = None
    report.check(node, 'Node path', 'restore a physical executable at ~/.local/bin/node')
    try:
        _, npm = tools.npm()
    except (ValueError, OSError):
        npm = ''
    report.check(npm, 'npm and npx', 'restore the npm manifest, library and executable CLIs under ~/.local/lib/node_modules/npm', detail=npm)
    try:
        _, pins, default, rejected = tools.pnpm()
    except (ValueError, OSError):
        pins = {}
        report.check(False, 'Corepack paths', 'repair Corepack shims or cache metadata; pnpm and pnpx disabled')
    else:
        if rejected:
            report.check(False, 'Corepack paths', 'repair invalid cached pnpm releases: ' + ', '.join(rejected))
        if default and default not in pins:
            report.check(False, 'Corepack default', f'cache pnpm {default} or update the host default', optional=True)
        if pins or not rejected:
            report.check(pins, 'Corepack pnpm cache', 'install Corepack and cache required pnpm releases on the host',
                         optional=True, detail=', '.join(sorted(pins)))
    if project is not None:
        try:
            manifest = json.loads(read_file(project / 'package.json'))
            pin = manifest.get('packageManager')
        except (ValueError, OSError, AttributeError, RecursionError):
            report.check(False, 'Project manifest', 'provide a regular package.json containing valid JSON (max 1 MiB)')
            return
        project_node(report, project, manifest)
        match = re.fullmatch(r'(npm|pnpm)@(' + VERSION + r')(?:\+sha[0-9]+\.[a-fA-F0-9]+)?', pin) if isinstance(pin, str) else None
        if not match:
            report.check(False, 'Project package manager', 'no supported exact npm or pnpm pin to verify', optional=True)
        else:
            tool, required = match.groups()
            report.check(required in pins if tool == 'pnpm' else required == npm, f'Project {tool} {required}',
                         'install the pinned release on the trusted host before launching')


def main(args):
    if args and (len(args) != 2 or args[0] != '--project'):
        print('Usage: sandbox doctor [--project DIR]')
        return 0 if args in (['--help'], ['-h']) else 2
    home = Path.home()
    report = Report()
    report.section('Host', host_checks, home)
    report.section('Isolation', isolation, home)
    report.section('systemd', systemd_checks)
    report.section('Installation', installation, home)
    report.section('Optional Docker', docker_checks, home)
    report.section('Runtimes', runtimes, home, Path(args[1]) if args else None)
    report.section('Pi versions', sdk_versions, home)
    print(f'{report.errors} failed, {report.warnings} warnings')
    return int(bool(report.errors))


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
