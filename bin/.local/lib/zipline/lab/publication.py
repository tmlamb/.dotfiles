"""Validate guest Git objects without accepting a pack, checkout or Git config."""
from base64 import b64decode
import re
import subprocess as sp

from sources import ENV, allowed, git

IDENTITY = rb'[^<>\x00-\x1f]{1,128} <[^<>\x00-\x20]{1,128}> [0-9]{1,12} [+-][0-9]{4}\n'
COMMIT = re.compile(rb'tree ([a-f0-9]{40})\nparent ([a-f0-9]{40})\nauthor ' + IDENTITY +
                    rb'committer ' + IDENTITY + rb'\n[^\x00]{1,16384}')


def validate(root, repo, base, commits):
    # Preserve exact IDs and excluded paths. Never trust guest claims about
    # ancestry: every tree must be reproducible from the host-verified base.
    if not isinstance(commits, list) or len(commits) > 100:
        raise ValueError('At most 100 commits per push')
    parent = base
    git(root, 'read-tree', base)
    for encoded, changes in commits:
        raw = b64decode(encoded, validate=True)
        header = COMMIT.fullmatch(raw)
        if not header or header[2].decode() != parent:
            raise ValueError('Expected linear, unsigned commits on the upstream base')
        index = bytearray()
        if len(changes) > 1000:
            raise ValueError('Too many changed files')
        for path, mode, data in changes:
            if not allowed(repo, path) or mode not in ('100644', '100755', '000000'):
                raise ValueError('Path or mode outside the Lab allowlist')
            blob = b64decode(data, validate=True)
            if b'\0' in blob or len(blob) > 2**20:
                raise ValueError('Only text files up to 1 MiB are supported')
            blob.decode('utf-8')
            oid = b'0' * 40 if mode == '000000' else git(root, 'hash-object', '-w', '--stdin', data=blob).strip()
            index.extend(mode.encode() + b' ' + oid + b'\t' + path.encode() + b'\0')
        git(root, 'update-index', '-z', '--index-info', data=index)
        if git(root, 'write-tree').strip() != header[1]:
            raise ValueError('Tree mismatch')
        head = git(root, 'hash-object', '-w', '-t', 'commit', '--stdin', data=raw).decode().strip()
        names = git(root, 'diff-tree', '--no-renames', '-r', '-z', '--name-only', parent, head)
        if not all(allowed(repo, path.decode()) for path in names.split(b'\0')[:-1]):
            raise ValueError('Commit affects an excluded path')
        parent = head
    return parent


def scan(root, text):
    if len(text) > 8 * 1024**2 or b'Binary files ' in text:
        raise ValueError('Oversized or binary submission')
    result = sp.run(['gitleaks', 'stdin', '--redact', '--no-banner', '--ignore-gitleaks-allow'],
                    cwd=root, env=ENV, input=text, capture_output=True, timeout=45)
    if result.returncode:
        raise ValueError('Secret scan failed or found a possible secret')
