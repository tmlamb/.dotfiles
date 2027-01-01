"""Zipline Lab: a single isolated Arch development workstation per host user."""
from contextlib import nullcontext
import fcntl
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import subprocess as sp
import sys
import tempfile
import time

LIB = Path(__file__).resolve().parent
sys.path.insert(0, str(LIB))
from machine import UNIT, launch
from transport import PORTS, ready, ssh

HOME = Path(pwd.getpwuid(os.getuid()).pw_dir)
ROOT = HOME / '.local/state/zipline-lab'
LAB = ROOT / 'machine'
DISK = LAB / 'disk'
SNAPS = LAB / 'snapshots'
GIB = 1024 ** 3
HELP = '''Usage: zipline lab [command]
  install             Install Arch with the offline Ansible Lab profile
  reset [--hard]      Rebuild dev from GitHub dev (or main with --hard); destroys all Lab state
  github check        Verify host GitHub App permissions without publishing
  start | status      Start without attaching, or inspect the Lab
  (no arguments)      Open Pi with inference for the entire Lab until detach
  stop [--force]      Shut down (--force cuts power, risks data loss)
  restart             Shut down and boot the persistent disk
  snapshot NAME       Save a stopped disk; never overwrite an existing snapshot
  restore NAME        Replace the stopped disk after confirmation
  export              Send committed changes since lab-base to redirected stdout
  test                Exercise a disposable clean clone with a fake broker (stopped only)
Ctrl-] closes inference and optional GitHub publishing for the entire Lab. The VM stays running.'''


def private(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    meta = path.lstat()
    if path.resolve() != path or meta.st_uid != os.getuid() or meta.st_mode & 0o077:
        raise RuntimeError(f'Expected a private, owned directory: {path}')


def active():
    state = sp.check_output(['systemctl', '--user', 'show', UNIT, '-p', 'ActiveState', '--value'], text=True).strip()
    if state not in ('inactive', 'active'):
        raise RuntimeError(f'{UNIT} is {state}; retry once stopped')
    return state == 'active'


def require_stopped():
    if active():
        raise RuntimeError('Stop the Lab first: zl lab stop')


def space(amount):
    if shutil.disk_usage(ROOT).free < amount + 8 * GIB:
        raise RuntimeError('Insufficient free space for the Lab and host reserve')


def copy_disk(source, target):
    if not source.is_file() or source.is_symlink() or source.stat().st_nlink != 1:
        raise RuntimeError(f'Missing or invalid Lab disk: {source}')
    space(source.stat().st_size)
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        new = Path(tmp) / 'disk'
        sp.run(['cp', '--reflink=auto', '--sparse=always', source, new], check=True)
        sp.run(['sync', new], check=True)
        new.replace(target)


def qualify_machine(directory):
    from qualification import qualify
    require_stopped()
    (directory / 'qualified').unlink(missing_ok=True)
    qualify(directory, LIB, start, stop, copy_disk, terminal)
    (directory / 'qualified').touch()


def install(reset=False, hard=False):
    from sources import prepare
    require_stopped()
    replacing = LAB.exists()
    if replacing:
        if not reset:
            raise RuntimeError('Lab already installed; refusing to overwrite it')
        private(LAB)
        if not DISK.is_file() or DISK.is_symlink() or not (LAB / 'revision').is_file():
            raise RuntimeError('Unrecognized Lab state; refusing replacement')
        branch = 'main' if hard else 'dev (main if missing)'
        prompt = f'Rebuild both repos from GitHub {branch}? Lose ALL unpushed work, VMs and snapshots [y/N] '
        if not sys.stdin.isatty() or not sys.stdout.isatty() or input(prompt).lower() not in ('y', 'yes'):
            raise RuntimeError('Lab reset cancelled')
    space(120 * GIB)
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        stage = Path(tmp)
        prepare(stage, hard)
        sp.run(['/usr/bin/bash', '-p', LIB / 'stage.sh'], cwd=stage, check=True)
        print('Installing Arch and running local.yml --tags lab inside the offline VM...', file=sys.stderr)
        try:
            launch(stage)
        finally:
            if (stage / 'install.log').exists():
                (stage / 'install.log').replace(ROOT / 'install.log')
        if b'error: command failed' in (ROOT / 'install.log').read_bytes():
            raise RuntimeError('Package hook failed; inspect the private install.log')
        out = stage / 'machine'
        (out / 'boot').mkdir(parents=True)
        (out / 'snapshots').mkdir()
        for name in ('boot/kernel', 'client', 'known_hosts', 'disk'):
            (stage / name).rename(out / name)
        (stage / 'seed/revision').rename(out / 'revision')
        (stage / 'seed/ansible.sha256').rename(out / 'ansible.sha256')
        copy_disk(out / 'disk', out / 'snapshots/clean')
        (stage / 'sources.json').rename(out / 'sources.json')
        if reset:
            qualify_machine(out)
        require_stopped()
        sp.run(['sync', '-f', out], check=True)
        if replacing:
            # Same filesystem, one renameat2 exchange. On any earlier failure the
            # installed machine and its snapshots are still at the original path.
            sp.run(['mv', '--exchange', '--no-copy', '-T', out, LAB], check=True)
        else:
            out.rename(LAB)
    print('Lab ready. Run zl lab.' if reset else 'Installed. Run zl lab test before enabling inference.')


def start(directory=LAB):
    if not active():
        space((directory / 'disk').stat().st_size)
        private(PORTS / 'qemu')
        (PORTS / 'qemu/ssh').unlink(missing_ok=True)
        launch(directory, PORTS / 'qemu')
    ready(directory)


def stop(force=False, directory=LAB):
    if not active():
        return
    if force:
        sp.run(['systemctl', '--user', 'stop', UNIT], check=True)
    else:
        sp.run(ssh(directory, 'sudo -n systemctl poweroff'), stdin=sp.DEVNULL,
               stdout=sp.DEVNULL, stderr=sp.DEVNULL, timeout=15)
    for _ in range(90):
        if not active():
            return
        time.sleep(0.5)
    raise RuntimeError('Lab did not shut down. Use stop --force only if you accept loss of unsaved data.')


def snapshot(command, name):
    require_stopped()
    if not re.fullmatch('[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}', name):
        raise ValueError('Invalid snapshot name')
    path = SNAPS / name
    if command == 'snapshot':
        if path.exists():
            raise RuntimeError('Snapshot already exists')
        copy_disk(DISK, path)
        return
    if not path.is_file():
        raise RuntimeError('No such snapshot')
    if not sys.stdin.isatty() or input(f'Discard all Lab changes? Type restore {name}: ') != f'restore {name}':
        raise RuntimeError('Restore cancelled')
    copy_disk(path, DISK)


# Run inside Arch on attachment, including on older disks and restored snapshots.
# Nested Zipline expects workstation paths. Reuse only this attachment's relay;
# never install or start a second provider service or overwrite a developer's one.
NESTED_PI = '''
set -e
test -f /etc/zipline-lab
extension=$HOME/.local/lib/pi-broker/extension.ts
socket=${XDG_RUNTIME_DIR:?}/pi-broker.sock
if [[ ! -e $extension && ! -L $extension ]]; then
    mkdir -p "${extension%/*}"
    ln -sT "$HOME/.dotfiles/pi-broker/.local/lib/pi-broker/extension.ts" "$extension"
fi
if [[ ! -e $socket && ! -L $socket ]]; then
    ln -sT /run/agent/pi-broker.sock "$socket"
fi
'''


def terminal(directory, broker):
    command = NESTED_PI + '''source ~/.bashrc; cd ~/.dotfiles
    tmux has-session -t '=lab' 2>/dev/null || tmux new-session -d -s lab -n shell -c "$PWD"
    tmux set-option -t lab: status-right '#[fg=magenta]Arch Lab#{?#{@zipline-policy}, | nested VM,}'
    if ! tmux select-window -t lab:=pi 2>/dev/null; then
        tmux new-window -t lab: -n pi -c "$PWD" -e ZIPLINE_VM=1 -e ZIPLINE_TMUX_STATUS=1 "$HOME/.local/bin/pi"
        tmux set-window-option -t lab: automatic-rename off
    fi
    # The SSH login may lack locale variables even when the pane has LANG.
    exec tmux -u attach-session -t '=lab'
    '''
    env = {'HOME': str(HOME), 'PATH': '/usr/bin', 'LANG': 'C.UTF-8',
           'TERM': os.environ.get('TERM', 'xterm-256color')}
    # No guest-controlled escape sequences go straight to the user's terminal.
    from github_bridge import attachment
    with tempfile.TemporaryDirectory(dir=PORTS) as tmp, (attachment(directory, Path(tmp)) if directory == LAB else nullcontext()) as github:
        config = LIB / 'terminal.conf'
        if github:
            settings = config.read_text().replace('INFERENCE ENABLED FOR ENTIRE VM', 'INFERENCE + PUBLIC GITHUB WRITE')
            config = Path(tmp) / 'terminal.conf'
            config.write_text(settings)
        tmux = ['tmux', '-S', f'{tmp}/terminal', '-f', config]
        try:
            sp.run([*tmux, 'new-session', '-s', 'lab', '--', *ssh(directory, command, tty=True, broker=broker, github=github)],
                   env=env, check=True)
        finally:
            sp.run([*tmux, 'kill-server'], env=env, stderr=sp.DEVNULL)


def export():
    if sys.stdout.isatty() or not active():
        raise RuntimeError('Start the Lab and redirect output to a new file for review')
    # Treat the entire stream as hostile. No guest filename, Git object or command
    # is interpreted by the host. Do not publish partial output on SSH failure.
    with tempfile.TemporaryFile(dir=ROOT) as out:
        command = 'cd ~/.dotfiles && git diff --no-ext-diff --no-textconv --binary lab-base HEAD'
        sp.run(['prlimit', '--fsize=33554432', '--', *ssh(LAB, command)], stdin=sp.DEVNULL,
               stdout=out, stderr=sp.DEVNULL, timeout=60, check=True)
        out.seek(0)
        shutil.copyfileobj(out, sys.stdout.buffer)


def main(args):
    if args in (['help'], ['--help'], ['-h']):
        print(HELP)
        return
    if Path('/etc/zipline-lab').exists() or os.getuid() == 0 or not re.fullmatch('/home/[a-zA-Z0-9_.-]+', str(HOME)):
        raise RuntimeError('Lab requires a normal workstation login, not root or a nested Lab')
    os.environ.update(PATH='/usr/bin', HOME=str(HOME))
    os.umask(0o077)
    private(ROOT)
    private(PORTS)
    with (ROOT / 'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args == ['github', 'check']:
            from github_app import check
            return check()
        if args in (['install'], ['reset'], ['reset', '--hard']):
            return install(reset=args[0] == 'reset', hard=len(args) == 2)
        if args == ['status']:
            if not LAB.exists():
                print('Lab not installed. Run zl lab install.')
            else:
                print('Arch Lab:', 'running' if active() else 'stopped')
                if (LAB / 'sources.json').exists():
                    for repo, info in json.loads((LAB / 'sources.json').read_text()).items():
                        print(f'{repo} dev | installed: {info["base"]} | last observed upstream: {info["expected"] or "absent"}')
                else:
                    print('Legacy snapshot (reset required for GitHub):', (LAB / 'revision').read_text().strip())
                print('Snapshots:', ', '.join(sorted(p.name for p in SNAPS.iterdir())))
            return
        if not DISK.is_file():
            raise RuntimeError('Run zl lab install first')
        if args in (['stop'], ['stop', '--force']):
            return stop(len(args) == 2)
        if args == ['restart']:
            stop()
            return start()
        if args == ['start']:
            return start()
        if args == ['test']:
            return qualify_machine(LAB)
        if args == ['export']:
            return export()
        if len(args) == 2 and args[0] in ('snapshot', 'restore'):
            return snapshot(*args)
        if args:
            raise ValueError(HELP)
        if not sys.stdin.isatty() or not sys.stdout.isatty():
            raise RuntimeError('An interactive terminal is required')
        if not (LAB / 'qualified').is_file():
            raise RuntimeError('Run zl lab test on a stopped Lab before enabling inference')
        broker = PORTS.parent / 'pi-broker.sock'
        if not broker.is_socket() or broker.is_symlink() or broker.stat().st_uid != os.getuid():
            raise RuntimeError('Host Pi broker unavailable')
        start()
    if os.environ.get('TMUX') and not os.environ.get('ZIPLINE_LAB_POPUP'):
        # The host must not intercept Ctrl-F or the guest prefix. Do not alter
        # any key tables on the user's own tmux server.
        sp.run(['tmux', 'display-popup', '-E', '-w', '100%', '-h', '100%', '-d', HOME,
                '-e', 'ZIPLINE_LAB_POPUP=1', '/usr/bin/python', '-IB', LIB / 'main.py'], check=True)
    else:
        with (PORTS / 'attachment.lock').open('a') as attachment:
            try:
                fcntl.flock(attachment, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError('Lab already attached. Leave the other terminal with Ctrl-].') from None
            terminal(LAB, broker)


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (RuntimeError, ValueError, OSError, sp.SubprocessError, EOFError) as error:
        sys.exit(f'Zipline Lab: {error}')
