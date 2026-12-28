"""One-way Neovim editor bridges. Only the listeners run outside Bubblewrap."""
import os
import re
import select
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path

LIMIT = 1024 * 1024
GITHUB_LIMIT = 8192


def copy_text(data):
    subprocess.run(['/usr/bin/wl-copy', '--type', 'text/plain;charset=utf-8'],
                   input=data, cwd='/', timeout=2, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def open_github(url, repos):
    # Do not accept arbitrary GitHub endpoints, redirects or path traversal.
    match = re.fullmatch(r'https://github\.com/([^/]+/[^/]+)/(?:blob|tree)/([^?#\\\s]+)'
                         r'(?:\?plain=1)?(?:#L[0-9]+(?:-L[0-9]+)?)?', url)
    if not match or match[1] not in repos:
        return False
    path = match[2]
    if re.search(r'%(?!20|23|25|3[Ff]|22|3[Cc]|3[Ee]|7[Cc])|[\x00-\x1f\x7f]', path):
        return False
    if any(part in ('', '.', '..') for part in path.split('/')):
        return False
    subprocess.run(['/usr/bin/xdg-open', url], cwd='/', timeout=5, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return True


def receive(conn, repos):
    limit = GITHUB_LIMIT if repos else LIMIT
    deadline = time.monotonic() + 1
    data = bytearray()
    while len(data) <= limit:
        conn.settimeout(max(0, deadline - time.monotonic()))
        chunk = conn.recv(65536)
        if not chunk:
            if data and b'\0' not in data:
                text = data.decode('utf-8')
                if repos:
                    if not open_github(text, repos):
                        return
                else:
                    copy_text(data)
                conn.sendall(b'1')
            return
        data.extend(chunk)


def serve(path, pid, repos):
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
                        receive(conn, repos)
                    except (OSError, UnicodeError, subprocess.SubprocessError):
                        pass
                time.sleep(1 if repos else 0.15)  # Bound host process creation even for hostile clients.
    finally:
        path.unlink(missing_ok=True)
        path.parent.rmdir()


def send():
    github = Path(sys.argv[0]).name == 'github.py'
    limit = GITHUB_LIMIT if github else LIMIT
    data = sys.stdin.buffer.read(limit + 1)
    if github and not 0 < len(data) <= limit:
        sys.exit('Invalid GitHub URL length')
    if not 0 < len(data) <= limit:
        sys.exit('Expected a non-empty yank of at most 1 MiB')
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(8 if github else 4)
        client.connect('/run/agent/github.sock' if github else '/run/agent/yank.sock')
        client.sendall(data)
        client.shutdown(socket.SHUT_WR)
        if client.recv(1) != b'1':
            sys.exit('GitHub browse failed' if github else 'Clipboard write failed')


if __name__ == '__main__':
    if len(sys.argv) == 1:
        send()
    else:
        serve(Path(sys.argv[1]), int(sys.argv[2]), sys.argv[3:])
