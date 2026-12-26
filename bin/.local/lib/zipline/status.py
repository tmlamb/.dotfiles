"""Host-only tmux indicator detection and per-launch registration."""
import os
import re
import select
import signal
import subprocess
import sys


def tmux(*args):
    return subprocess.check_output(['/usr/bin/tmux', *args], stderr=subprocess.DEVNULL,
                                   timeout=2, text=True).rstrip('\n')


def main():
    pane = os.environ.get('TMUX_PANE', '')
    if not os.environ.get('TMUX') or not re.fullmatch(r'%[0-9]+', pane):
        return False
    info = tmux('display-message', '-pt', pane, '#{pane_tty}\t#{pane_pid}\t#{status}\t#{status-right}')
    tty, pane_pid, status, right = info.split('\t', 3)
    if status in ('off', '0') or '#{@zipline-policy}' not in right:
        return False
    if len(sys.argv) == 1:
        # A host application checking whether it needs its own fallback.
        return True

    network, access, agent, docker = sys.argv[1:]
    if network not in ('none', 'host') or not os.path.samefile(tty, 0):
        return False
    # Only fixed labels derived from the launcher's effective grant. A server
    # with the previous status format still needs the directory banner.
    suffix = (':ro' if access == 'read-only' else '') + (':no-agent' if agent == 'off' else '')
    if docker:
        suffix += ':docker'
    legacy = (access != 'auto' and ':no-agent' not in right) or (docker and ':docker' not in right)
    # The launcher execs systemd-run and bwrap in place. Track its lifetime,
    # never a project-supplied PID. A respawn can reuse the pane, not this token.
    parent = os.pidfd_open(os.getppid())
    # A respawn can retain pane options even though the pane process changed.
    if not re.fullmatch(r'[1-9][0-9]*', pane_pid):
        return False
    token = f'{network}:{pane_pid}:{os.urandom(12).hex()}'
    if not legacy:
        token += suffix
    tmux('set-option', '-pt', pane, '@zipline-policy', token)
    if os.fork():
        return not legacy
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    os.setsid()
    os.closerange(0, parent)
    os.closerange(parent + 1, 1048576)
    select.select([parent], [], [])
    # Compare and clear in a single tmux command, not two racy client calls.
    tmux('if-shell', '-Ft', pane, '#{==:#{@zipline-policy},' + token + '}',
         'set-option -put ' + pane + ' @zipline-policy')
    os._exit(0)


if __name__ == '__main__':
    try:
        sys.exit(0 if main() else 1)
    except (OSError, ValueError, subprocess.SubprocessError):
        sys.exit(1)  # Keep the local indicator if tmux is unavailable.
