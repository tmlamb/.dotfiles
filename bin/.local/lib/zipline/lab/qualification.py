"""Real VM integration checks, always on a throwaway copy with a fake upstream."""
import os
from pathlib import Path
import pty
import select
import shutil
import subprocess as sp
import tempfile
import time

from transport import PORTS, ssh


def check(directory, label, script, broker=None, timeout=120):
    print(f'Testing {label}...', flush=True)
    with tempfile.TemporaryFile() as log:
        result = sp.run(['prlimit', '--fsize=4194304', '--', *ssh(directory, 'bash -se', broker=broker)],
                        input=('source ~/.bashrc\nset -o pipefail\n' + script).encode(),
                        stdout=log, stderr=sp.STDOUT, timeout=timeout)
        if result.returncode:
            log.seek(0)
            raise RuntimeError(f'{label}: {log.read()[-1800:]!r}')


def interactive(directory, broker, terminal):
    # Exercise the same terminal, Pi executable and detach key as a real user.
    # The fake upstream stays alive through the subsequent revocation check.
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.environ['TERM'] = 'xterm-256color'
            terminal(directory, broker)
        except BaseException:
            os._exit(1)
        os._exit(0)
    try:
        deadline = time.monotonic() + 20
        display = b''
        while b'INFERENCE ENABLED' not in display:
            if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
                raise RuntimeError('Missing host-controlled inference indicator')
            display = (display + os.read(fd, 8192))[-16384:]
        check(directory, 'interactive Pi attachment', '''
            for _ in {1..60}; do
                if tmux capture-pane -pt lab:pi 2>/dev/null | grep -q fixture; then
                    curl -fsS --unix-socket /run/agent/pi-broker.sock http://localhost/models | grep -q fixture
                    exit 0
                fi
                sleep .2
            done
            tmux list-panes -a -F '#{window_name}:#{pane_current_command}'
            tmux capture-pane -pt lab:pi
            exit 1
        ''')
        os.write(fd, b'\x1d')
        for _ in range(100):
            if select.select([fd], [], [], .1)[0]:
                try:
                    if not os.read(fd, 32768):
                        break
                except OSError:
                    break
        else:
            raise RuntimeError('Ctrl-] did not close the terminal')
    finally:
        os.close(fd)
        _, status = os.waitpid(pid, 0)
    if status:
        raise RuntimeError('Terminal did not exit cleanly')


def nested_pi(directory, broker):
    # Exercise the installed controller, not the mocked broker path in --pi.
    check(directory, 'agent-enabled workspace and nested Pi model discovery', '''
        fixture=$(mktemp -d ~/workspaces/lab-test.XXXXXXXX)
        mkdir "$fixture/probe"
        tmux() { command tmux -S "$fixture/tmux" -f /dev/null "$@"; }
        trap 'tmux kill-server 2>/dev/null || :; rm -rf -- "$fixture"' EXIT
        tmux new-session -ds launcher -x 130 -y 32 /usr/bin/sleep infinity
        tmux source-file ~/.tmux.conf
        tmux new-window -n launch -t launcher: "$HOME/.local/scripts/zipline" "$fixture/probe"
        for _ in {1..100}; do
            if tmux capture-pane -pt launcher:launch | grep -q 'Import this directory'; then break; fi
            sleep .1
        done
        tmux send-keys -t launcher:launch y Enter
        for _ in {1..360}; do
            if tmux capture-pane -pt probe:pi 2>/dev/null | grep -q fixture; then exit 0; fi
            sleep .25
        done
        tmux list-windows -t probe || :
        tmux capture-pane -pt launcher:launch || :
        exit 1
    ''', broker)


def qualify(lab, lib, start, stop, copy_disk, terminal):
    with tempfile.TemporaryDirectory(dir=lab) as tmp, tempfile.TemporaryDirectory(dir=PORTS) as sockets:
        directory = Path(tmp)
        (directory / 'boot').mkdir()
        for name in ('boot/kernel', 'client', 'known_hosts'):
            shutil.copyfile(lab / name, directory / name)
        copy_disk(lab / 'snapshots/clean', directory / 'disk')
        broker = Path(sockets) / 'fake.sock'
        try:
            start(directory)
            check(directory, 'systemd, KVM and default isolation', '''
                test "$(id -un)" = tom
                sudo -n true
                systemctl --user is-active default.target
                test -w /dev/kvm
                test ! -e ~/.pi/agent/auth.json
                test ! -S /run/agent/pi-broker.sock
                test ! -S /var/run/docker.sock
                test -z "${SSH_AUTH_SOCK:-}"
                test -z "$(ip route show default)$(ip -6 route show default)"
                test "$(realpath ~/.local/scripts/zipline)" = "$HOME/.dotfiles/bin/.local/scripts/zipline"
                zipline help >/dev/null
                cd ~/.dotfiles
                test "$(bash bin/.local/lib/zipline/vm-profile.sh --digest)" = "$(cat ~/.local/state/sandbox/gondolin-*/profile-v*.inputs)"
            ''')
            if (lab / 'sources.json').is_file():
                check(directory, 'isolated dev branches', '''
                    source ~/.bashrc
                    test "$(realpath "$(command -v gh)")" = /usr/bin/git-remote-lab
                    for repo in ~/.dotfiles ~/ansible; do
                        cd "$repo"
                        test "$(git branch --show-current)" = dev
                        test "$(git rev-parse HEAD)" = "$(git rev-parse lab-base)"
                        test "$(git remote get-url origin)" = "lab::${repo##*/}"
                        test -z "$(git status --porcelain)"
                        test ! -S /run/agent/github.sock
                        if git ls-remote origin >/dev/null 2>&1; then exit 1; fi
                        git add -A
                        git diff --cached --quiet
                        printf 'qualification\\n' >>README.md
                        git commit -qam 'Test offline commit'
                        git reset --hard lab-base
                    done
                    if git cat-file -e HEAD:.ssh/id_rsa 2>/dev/null; then exit 1; fi
                ''')
            if (lab / 'ansible.sha256').is_file():
                check(directory, 'Ansible workstation links, offline tools and seed removal', '''
                    cd ~/ansible
                    sha256sum -c /etc/zipline-lab-ansible.sha256
                    test ! -e .ssh && test ! -e auth_codes && test ! -e .scallion_creds || exit 1
                    test ! -e /seed/revision
                    test ! -e /run/lab-pacman.conf
                    test ! -e ~/.config/systemd/user/pi-broker.socket
                    test "$(getent passwd tom | cut -d: -f7)" = /usr/bin/zsh
                    test -f ~/.oh-my-zsh/custom/themes/powerlevel10k/powerlevel10k.zsh-theme
                    test -x ~/.cache/gitstatus/gitstatusd-linux-x86_64
                    test -f ~/.local/share/nvim/lazy/lazy.nvim/lua/lazy/init.lua
                    nvim --headless '+lua assert(vim.o.relativenumber); require("cmp"); print("lab-editor-ready")' +qa </dev/null >editor.log 2>&1
                    grep -q lab-editor-ready editor.log
                    if grep -Eq 'Error in|E[0-9]+:|Cloning into' editor.log; then exit 1; fi
                    test -L ~/.zshrc && test -L ~/.config/nvim/init.lua || exit 1
                    test -x ~/.local/bin/pnpm
                    test -x ~/.local/bin/npm
                    cd ~/.dotfiles
                    ./install --packages
                    test -z "$(git status --porcelain)"
                ''')
            with sp.Popen(['/usr/bin/node', lib.parents[4] / 'tests/vm-pi-server.mjs', broker],
                          env={'PATH': '/usr/bin'}, stdin=sp.DEVNULL) as fake:
                try:
                    for _ in range(100):
                        if broker.is_socket():
                            break
                        time.sleep(.05)
                    check(directory, 'real Pi, fake model and guest-only tool call', '''
                        cd ~/workspaces/fixture
                        curl -fsS --unix-socket /run/agent/pi-broker.sock http://localhost/models >models
                        grep -q fixture models
                        if grep -E 'secret|Authorization' models; then exit 1; fi
                        pi --no-session --provider openai-codex --model fixture -p 'first prompt' >reply
                        grep -q fixture-reply reply
                        grep -qx from-pi pi-tool-result
                    ''', broker)
                    if len(broker.with_suffix('.sock.log').read_text().splitlines()) != 2:
                        raise RuntimeError('Expected two inference requests')
                    interactive(directory, broker, terminal)
                    check(directory, 'broker revocation while fake upstream is still live', '''
                        if curl -sf --max-time 3 --unix-socket /run/agent/pi-broker.sock http://localhost/models; then exit 1; fi
                    ''')
                    nested_pi(directory, broker)
                finally:
                    fake.terminate()
            check(directory, 'nested Zipline workspace and agent-off isolation', '''
                cd ~/.dotfiles
                bash tests/zipline-vm.sh --agent-off
            ''')
            check(directory, 'portable suite', 'cd ~/.dotfiles; bash tests/verify-sandbox.sh --portable', timeout=300)
            stop(directory=directory)
            print('PASS: disposable Arch Lab qualification (no live inference)')
        finally:
            stop(force=True, directory=directory)
