"""One authenticated client over QEMU's private Unix forward. No TCP listener."""
import os
from pathlib import Path
import shlex
import subprocess as sp
import time

PORTS = Path('/run/user') / str(os.getuid()) / 'zipline-lab'
# OpenSSH receives a connected descriptor, not a shell command from the VM.
PROXY = f'''import socket
s = socket.socket(socket.AF_UNIX)
s.connect('{PORTS}/qemu/ssh')
socket.send_fds(socket.socket(fileno=1), [b'x'], [s.fileno()])'''


def ssh(directory, command, *, tty=False, broker=None, github=None):
    args = ['/usr/bin/ssh', '-F', '/dev/null', '-T' if not tty else '-tt', '-e', 'none',
            '-i', str(directory / 'client'), '-o', 'IdentitiesOnly=yes', '-o', 'IdentityAgent=none',
            '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', 'ConnectTimeout=4',
            '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=3', '-o', 'LogLevel=ERROR',
            '-o', 'GlobalKnownHostsFile=/dev/null', '-o', 'UpdateHostKeys=no',
            '-o', f'UserKnownHostsFile={directory}/known_hosts', '-o', 'ProxyUseFdpass=yes',
            '-o', f'ProxyCommand=/usr/bin/python -I -c {shlex.quote(PROXY)}']
    if broker:
        args += ['-o', 'ExitOnForwardFailure=yes', '-R', f'/run/agent/pi-broker.sock:{broker}']
    if github:
        args += ['-R', f'/run/agent/github.sock:{github}']
    return [*args, 'tom@zipline-lab', command]


def ready(directory, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if (PORTS / 'qemu/ssh').is_socket():
            result = sp.run(ssh(directory, 'test -f /etc/zipline-lab && systemctl --user show-environment >/dev/null'),
                            stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=sp.DEVNULL, timeout=10)
            if not result.returncode:
                return
        time.sleep(0.5)
    raise RuntimeError('Lab did not become ready; check journalctl --user -u zipline-lab')
