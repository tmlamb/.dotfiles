"""Attachment-only Lab GitHub capability. Not a generic HTTP or Git proxy."""
from base64 import b64encode
from contextlib import contextmanager
import json
import os
from pathlib import Path
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time

LIB = Path(__file__).resolve().parent
if __name__ == '__main__':
    sys.path.insert(0, str(LIB))
import github_app as app
from publication import scan, validate
from sources import REPOS, fetch, git, refs, snapshot

LIMIT = 32 * 1024**2


def handle(lab, tmp, request):
    repo, op = request['repo'], request['op']
    if repo not in REPOS:
        raise ValueError('Unknown repository')
    path = lab / 'sources.json'
    state = json.loads(path.read_text())
    info = state[repo]
    if op == 'list':
        tips = refs(repo)
        # Older guest helpers use this field to select the commit range.
        return {'refs': tips, 'base': tips.get('dev', tips['main'])}
    if op in ('create', 'edit'):
        title, body = request.get('title'), request.get('body')
        if not title and (op == 'create' or not body):
            raise ValueError('Specify a PR title or edit')
        for value, length in ((title, 200), (body, 16000)):
            if value is not None and (not isinstance(value, str) or len(value) > length or '\0' in value):
                raise ValueError('Invalid PR text')
        if info['expected'] == '' or refs(repo).get('dev') != info['expected']:
            raise ValueError('Push dev first; the branch is absent or changed')
        scan(tmp, ((title or '') + '\n' + (body or '')).encode())
        return app.pull_request(repo, title, body, op == 'edit')
    if op not in ('fetch', 'push'):
        raise ValueError('Unsupported operation')
    root = tmp / 'bare'
    main, dev = fetch(root, repo)
    if op == 'fetch':
        oid = request['oid']
        if not oid or oid not in (main, dev):
            raise ValueError('Only current main and dev tips are available')
        return b64encode(snapshot(root, repo, oid)[0]).decode()
    if request['ref'] != 'refs/heads/dev' or request['old'] != dev or request.get('lease') not in (None, dev):
        raise ValueError('Refusing a non-dev update or stale lease')
    # Reconstruct normal pushes on the live dev tip, not the installation
    # snapshot. Only an explicit lease permits replacing dev from current main.
    base = request.get('base', dev or main)
    if base != (dev or main) and not (base == main and request.get('lease') == dev):
        raise ValueError('Rebase onto current dev or use --force-with-lease from current main')
    head = validate(root, repo, base, request['commits'])
    if request['head'] != head or head == dev:
        raise ValueError('Invalid or unchanged dev tip')
    if head != base:
        scan(root, git(root, 'log', '--reverse', '--format=raw', '-p', '--no-color', '--no-ext-diff',
                       '--no-textconv', '--no-renames', base + '..' + head))
    app.push(root, repo, request['ref'], dev, head)
    info['expected'] = head
    new = path.with_suffix('.tmp')
    new.write_text(json.dumps(state))
    new.replace(path)
    return head


def serve(listener, lab, tmp):
    # Never send tracebacks, upstream errors or tokens back.
    while listener.fileno() >= 0:
        conn, _ = listener.accept()
        with conn:
            conn.settimeout(30)
            try:
                with conn.makefile('rb') as reader, tempfile.TemporaryDirectory(dir=tmp) as work:
                    line = reader.readline(LIMIT + 1)
                    if len(line) > LIMIT or not line.endswith(b'\n'):
                        raise ValueError('Request exceeds 32 MiB')
                    reply = {'result': handle(lab, Path(work), json.loads(line))}
            except (ValueError, RuntimeError) as exc:
                # Only fixed policy messages are safe. Git stderr can include
                # host paths, upstream metadata and other sensitive output.
                message = str(exc)
                reply = {'error': message if type(exc) in (ValueError, RuntimeError) and
                         not message.startswith('Git ') and len(message) < 120 else 'Request rejected'}
            except Exception:
                reply = {'error': 'GitHub broker failure; check host setup and request'}
            try:
                conn.sendall(json.dumps(reply).encode() + b'\n')
            except OSError:
                pass
        time.sleep(0.25)


@contextmanager
def attachment(lab, tmp):
    enabled = app.CONFIG / 'enabled'
    if not enabled.exists() or not (lab / 'sources.json').is_file():
        yield None
        return
    app.private(app.CONFIG, True)
    app.private(enabled)
    address = tmp / 'github'
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(address))
        listener.listen(4)
        fd = listener.fileno()
        with sp.Popen(['setpriv', '--pdeathsig', 'KILL', '/usr/bin/python', '-IB', __file__,
                       str(fd), lab, tmp], pass_fds=(fd,), start_new_session=True, cwd='/',
                      env={'PATH': '/usr/bin', 'HOME': str(Path.home())}, stdin=sp.DEVNULL,
                      stdout=sp.DEVNULL, stderr=sp.DEVNULL) as proc:
            listener.close()
            try:
                yield address
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)


if __name__ == '__main__':
    serve(socket.socket(fileno=int(sys.argv[1])), Path(sys.argv[2]), Path(sys.argv[3]))
