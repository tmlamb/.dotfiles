"""One-way Neovim clipboard bridge. Only the listener runs outside Bubblewrap."""
import os
import select
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path

LIMIT = 1024 * 1024
SOCKET = '/run/agent/yank.sock'


def copy_text(data):
    subprocess.run(['/usr/bin/wl-copy', '--type', 'text/plain;charset=utf-8'],
                   input=data, cwd='/', timeout=2, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def receive(conn):
    # No paths, arguments, clipboard queries or shell syntax in the protocol.
    deadline = time.monotonic() + 1
    data = bytearray()
    while len(data) <= LIMIT:
        conn.settimeout(max(0, deadline - time.monotonic()))
        chunk = conn.recv(65536)
        if not chunk:
            if data and b'\0' not in data:
                data.decode('utf-8')
                copy_text(data)
                conn.sendall(b'1')
            return
        data.extend(chunk)


def serve(path, pid):
    # tmux closes the PTY on pane teardown. Follow the launcher's lifetime
    # instead so the finally block also runs after a hangup.
    signal.signal(signal.SIGHUP, signal.SIG_IGN)

    def stop(_signal, _frame):
        # Unwind the socket context and remove the private runtime directory.
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    try:
        parent = os.pidfd_open(pid)
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(path))
            server.listen(1)
            while parent not in select.select([server, parent], [], [])[0]:
                with server.accept()[0] as conn:
                    try:
                        receive(conn)
                    except (OSError, UnicodeError, subprocess.SubprocessError):
                        pass
                time.sleep(0.15)  # Bound host process creation even for hostile clients.
    finally:
        path.unlink(missing_ok=True)
        path.parent.rmdir()


def send():
    data = sys.stdin.buffer.read(LIMIT + 1)
    if not 0 < len(data) <= LIMIT:
        sys.exit('Expected a non-empty yank of at most 1 MiB')
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(4)
        client.connect(SOCKET)
        client.sendall(data)
        client.shutdown(socket.SHUT_WR)
        if client.recv(1) != b'1':
            sys.exit('Clipboard write failed')


if __name__ == '__main__':
    if len(sys.argv) == 1:
        send()
    else:
        serve(Path(sys.argv[1]), int(sys.argv[2]))
