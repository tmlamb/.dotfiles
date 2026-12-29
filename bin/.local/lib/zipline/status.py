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


def vm_events(parent, pane, token, vm_id, channel, cli):
    # One host-selected FIFO per Pi launch. Only three bytes have meaning;
    # never interpolate a guest string into a tmux command or target.
    home = os.environ['HOME']
    env = {'HOME': home, 'PATH': '/usr/bin', 'XDG_CACHE_HOME': f'/run/user/{os.getuid()}/zipline-vm'}
    target = '#{==:#{@zipline-policy},' + token + '}'
    viewed = '#{&&:#{pane_active},#{&&:#{window_active_clients},#{m:*focused*,#{client_flags}}}}'
    hook = 'pane-focus-in[731]'
    clear = f'set-option -put {pane} @zipline-unread ; set-option -put {pane} @zipline-working'
    def update(command):
        tmux('if-shell', '-Ft', pane, target, command)
    update(f'set-hook -pt {pane} {hook} "set-option -pu @zipline-unread" ; {clear}')
    proc = subprocess.Popen([home + '/.local/bin/node', cli, 'exec', '--sock', vm_id, '--',
                             'bash', '-ec', 'for i in {1..100}; do if [[ -p $1 ]]; then '
                             'cat "$1"; rm -f -- "$1"; exit; fi; sleep .05; done; exit 1',
                             'events', '/run/agent/zipline-' + channel], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        while True:
            ready = select.select([parent, proc.stdout], [], [])[0]
            if parent in ready:
                break
            events = os.read(proc.stdout.fileno(), 4096)
            if not events:
                break
            state = events[-1:]
            if state == b'2':
                update(f'{clear} ; set-option -pt {pane} @zipline-working 1')
            elif state == b'1':
                update(f'{clear} ; set-option -pFt {pane} @zipline-unread "#{{?{viewed},,1}}"')
            elif state == b'0':
                update(clear)
            # Bound host-side process creation even for a malicious writer.
            if select.select([parent], [], [], 0.05)[0]:
                break
    finally:
        proc.kill()
        proc.wait()
        update(f'set-hook -put {pane} {hook} ; {clear}')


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

    mode, *events = sys.argv[1:]
    if mode != '--vm' or not os.path.samefile(tty, 0):
        return False
    # The launcher execs the Gondolin client in place. Track its lifetime,
    # never a project-supplied PID. A respawn can reuse the pane, not this token.
    parent = os.pidfd_open(os.getppid())
    # A respawn can retain pane options even though the pane process changed.
    if not re.fullmatch(r'[1-9][0-9]*', pane_pid):
        return False
    token = f'{pane_pid}:{os.urandom(12).hex()}'
    tmux('set-option', '-pt', pane, '@zipline-policy', token)
    if os.fork():
        return True
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    os.setsid()
    os.closerange(0, parent)
    os.closerange(parent + 1, 1048576)
    if (len(events) == 3 and re.fullmatch(r'[a-f0-9-]{36}', events[0])
            and re.fullmatch(r'[a-f0-9]{24}', events[1])):
        try:
            vm_events(parent, pane, token, *events)
        except (OSError, subprocess.SubprocessError):
            pass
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
