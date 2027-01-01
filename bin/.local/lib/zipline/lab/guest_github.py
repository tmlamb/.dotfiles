#!/usr/bin/python -IB
"""Guest git-remote-lab and narrow gh pr frontend; never needs an access token."""
import argparse
from base64 import b64decode, b64encode
import json
from pathlib import Path
import socket
import subprocess as sp
import sys

SOCKET = '/run/agent/github.sock'
DEV = 'refs/heads/dev'


def git(*args, data=b''):
    return sp.run(['git', *args], input=data, stdout=sp.PIPE, check=True).stdout


def request(repo, op, **fields):
    message = json.dumps(dict(repo=repo, op=op, **fields)).encode() + b'\n'
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(180)
        try:
            sock.connect(SOCKET)
        except OSError:
            sys.exit('GitHub unavailable. Attach with zl lab on a configured host.')
        sock.sendall(message)
        with sock.makefile('rb') as response:
            result = json.loads(response.readline())
        if 'error' in result:
            sys.exit('Lab GitHub: ' + result['error'])
        return result['result']


def is_ancestor(base, head):
    return sp.run(['git', 'merge-base', '--is-ancestor', base, head], stderr=sp.DEVNULL).returncode == 0


def commits(base, head):
    result = []
    for oid in git('rev-list', '--reverse', base + '..' + head).decode().splitlines():
        changes = []
        fields = git('diff-tree', '--no-commit-id', '--no-renames', '--no-abbrev', '-r', '-z', oid).split(b'\0')
        for meta, path in zip(fields[::2], fields[1::2]):
            _, mode, _, blob, _ = meta.decode().split()
            data = b64encode(git('cat-file', 'blob', blob)).decode() if mode != '000000' else ''
            changes.append([path.decode(), mode, data])
        result.append([b64encode(git('cat-file', 'commit', oid)).decode(), changes])
    return result


def remote(repo):
    lease = None
    dry_run = False
    for line in sys.stdin:
        line = line.rstrip('\n')
        if not line:
            break
        if line == 'capabilities':
            print('fetch\npush\noption\n', flush=True)
        elif line.startswith('option '):
            option = line[7:]
            if option.startswith('cas ' + DEV + ':'):
                lease = option.split(':', 1)[1]
            elif option == 'dry-run true':
                dry_run = True
            else:
                print('unsupported', flush=True)
                continue
            print('ok', flush=True)
        elif line in ('list', 'list for-push'):
            state = request(repo, 'list')
            for branch, oid in state['refs'].items():
                print(f'{oid} refs/heads/{branch}')
            print(flush=True)
        elif line.startswith('fetch '):
            while line:
                _, oid, ref = line.split()
                if ref not in (DEV, 'refs/heads/main'):
                    sys.exit('Only dev and main may be fetched')
                pack = b64decode(request(repo, 'fetch', oid=oid))
                git('index-pack', '--stdin', '--promisor', data=pack)
                # Keep fetched snapshots shallow without truncating local history.
                if not is_ancestor(oid, 'dev'):
                    shallow = Path(git('rev-parse', '--git-path', 'shallow').decode().strip())
                    with shallow.open('a') as f:
                        f.write(oid + '\n')
                line = input()
            print(flush=True)
        elif line.startswith('push '):
            forced = line.startswith('push +')
            if input() or line[5:].removeprefix('+') != DEV + ':' + DEV or (forced and not lease):
                sys.exit('Only git push origin dev (optionally --force-with-lease) is supported')
            old = state['refs'].get('dev', '')
            if lease is not None and old != lease:
                sys.exit('Stale dev lease')
            head = git('rev-parse', DEV).decode().strip()
            if not dry_run and old != head:
                main = state['refs']['main']
                base = old or main
                if not is_ancestor(base, head):
                    if not lease or not is_ancestor(main, head):
                        sys.exit('Fetch and rebase onto current dev, or use --force-with-lease from current main')
                    base = main
                request(repo, 'push', ref=DEV, old=old, head=head, lease=lease,
                        base=base, commits=commits(base, head))
            print('ok ' + DEV + '\n', flush=True)
        else:
            sys.exit('Unsupported Git remote operation')


def pr():
    parser = argparse.ArgumentParser(prog='gh', description='Lab-only GitHub PR interface')
    parser.add_argument('command', choices=['pr'])
    parser.add_argument('action', choices=['create', 'edit'])
    parser.add_argument('--base', '-B', choices=['main'], default='main')
    parser.add_argument('--head', '-H', choices=['dev'], default='dev')
    parser.add_argument('--title', '-t')
    parser.add_argument('--body', '-b')
    parser.add_argument('--body-file', '-F')
    args = parser.parse_args()
    if args.body_file:
        args.body = sys.stdin.read() if args.body_file == '-' else Path(args.body_file).read_text()
    remote_url = git('remote', 'get-url', 'origin').decode().strip()
    if remote_url not in ('lab::.dotfiles', 'lab::ansible'):
        parser.error('Run inside a Lab checkout')
    print(request(remote_url[5:], args.action, title=args.title, body=args.body))


if __name__ == '__main__':
    if Path(sys.argv[0]).name == 'gh':
        pr()
    else:
        remote(sys.argv[2])
