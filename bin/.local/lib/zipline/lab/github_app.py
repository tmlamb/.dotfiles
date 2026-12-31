"""Host-only GitHub App authentication. Never use personal gh or SSH credentials."""
from base64 import urlsafe_b64encode
import http.client
import json
import os
from pathlib import Path
import re
import stat
import subprocess as sp
import time

from sources import ENV, REPOS, full_name

CONFIG = Path.home() / '.config/zipline-lab/github'


def private(path, directory=False):
    meta = path.lstat()
    kind = stat.S_ISDIR if directory else stat.S_ISREG
    if (not kind(meta.st_mode) or path.resolve() != path or meta.st_uid != os.getuid()
            or meta.st_mode & 0o077 or (not directory and meta.st_nlink != 1)):
        raise RuntimeError(f'Expected private user-owned {path}')


def jwt():
    private(CONFIG, True)
    key = CONFIG / 'app.pem'
    private(key)
    private(CONFIG / 'app-id')
    app_id = (CONFIG / 'app-id').read_text().strip()
    if not re.fullmatch('[1-9][0-9]{0,15}', app_id):
        raise RuntimeError('Expected numeric GitHub App ID')
    now = int(time.time())
    body = b'.'.join(urlsafe_b64encode(json.dumps(part).encode()).rstrip(b'=') for part in (
        {'alg': 'RS256', 'typ': 'JWT'}, {'iat': now - 60, 'exp': now + 480, 'iss': app_id}))
    signed = sp.run(['openssl', 'dgst', '-sha256', '-sign', key, '-passin', 'pass:'],
                    input=body, capture_output=True, env=ENV, timeout=10)
    if signed.returncode:
        raise RuntimeError('Could not sign GitHub App JWT; check app.pem')
    return (body + b'.' + urlsafe_b64encode(signed.stdout).rstrip(b'=')).decode()


def api(method, path, token, data=None):
    # No redirects, proxy configuration, caller-defined headers or response
    # forwarding. In particular an upstream error must not leak credentials.
    conn = http.client.HTTPSConnection('api.github.com', timeout=20)
    try:
        conn.request(method, path, None if data is None else json.dumps(data), headers={
            'User-Agent': 'Zipline-Lab', 'Accept': 'application/vnd.github+json',
            'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token})
        response = conn.getresponse()
        if not 200 <= response.status < 300:
            raise RuntimeError(f'GitHub API returned HTTP {response.status}')
        return json.loads(response.read(2**20))
    finally:
        conn.close()


def token(repo, permission):
    if repo not in REPOS or permission not in ('contents', 'pull_requests'):
        raise ValueError('Invalid GitHub grant')
    auth = jwt()
    install = api('GET', f'/repos/{full_name(repo)}/installation', auth)
    if install['account']['login'] != 'tmlamb' or install['repository_selection'] != 'selected':
        raise RuntimeError('Use a selected-repositories installation owned by tmlamb')
    grant = api('POST', f'/app/installations/{int(install["id"])}/access_tokens', auth,
                {'repositories': [repo], 'permissions': {permission: 'write'}})
    if (grant['permissions'].get(permission) != 'write' or
            set(grant['permissions']) - {permission, 'metadata'} or
            [r['full_name'] for r in grant['repositories']] != [full_name(repo)]):
        raise RuntimeError('Unexpected GitHub installation token scope')
    return grant['token']


def check():
    for repo in REPOS:
        for permission in ('contents', 'pull_requests'):
            token(repo, permission)
        print(f'tmlamb/{repo}: GitHub App installation and scoped token issuance OK')
    print('Attachment publishing:', 'enabled' if (CONFIG / 'enabled').exists() else 'disabled')


def push(root, repo, ref, expected, head):
    cmd = ['node', Path(__file__).with_name('push.mts'), full_name(repo), ref, expected, head]
    result = sp.run(cmd, cwd=root, env=ENV, input=token(repo, 'contents').encode(),
                    capture_output=True, timeout=90)
    if result.returncode:
        raise RuntimeError('Push rejected; check the dev lease and GitHub rules')


def pull_request(repo, title, body, edit):
    auth = token(repo, 'pull_requests')
    endpoint = f'/repos/{full_name(repo)}/pulls'
    existing = api('GET', endpoint + '?state=open&base=main&head=tmlamb:dev', auth)
    if existing:
        pr = existing[0]
        if (pr['head']['repo']['full_name'] != 'tmlamb/' + repo or pr['head']['ref'] != 'dev'
                or pr['base']['ref'] != 'main'):
            raise RuntimeError('Unexpected PR target')
        if edit:
            if pr['user']['login'] != api('GET', '/app', jwt())['slug'] + '[bot]':
                raise RuntimeError('Cannot edit another author’s PR')
            fields = {k: v for k, v in [('title', title), ('body', body)] if v is not None}
            api('PATCH', endpoint + '/' + str(int(pr['number'])), auth, fields)
    elif edit:
        raise RuntimeError('No open dev to main PR')
    else:
        pr = api('POST', endpoint, auth, {'base': 'main', 'head': 'dev', 'title': title, 'body': body or ''})
    return f'https://github.com/tmlamb/{repo}/pull/{int(pr["number"])}'
