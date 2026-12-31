"""Host-only Git plumbing. Never fetch from the guest or use the live Stow repos."""
import json
from pathlib import Path
import re
import subprocess as sp

REPOS = ('.dotfiles', 'ansible')
ENV = dict(PATH='/usr/bin', HOME='/nonexistent', LC_ALL='C', GIT_CONFIG_NOSYSTEM='1',
           GIT_CONFIG_GLOBAL='/dev/null', GIT_TERMINAL_PROMPT='0', GIT_ALLOW_PROTOCOL='https')
# The rest of ansible includes vaults, SSH material and recovery codes. Even
# encrypted blobs and old revisions must not be in the guest object store.
ANSIBLE = {'README.md', 'local.yml', 'tests/dotfiles.sh', *(
    f'tasks/{name}.yml' for name in ('lab', 'dotfiles', 'node-setup', 'zsh-setup', 'release-tools', 'sandbox'))}
DOTFILES = {'bin', 'arch', 'tests', 'docs', 'install', 'README.md', 'stowdirs', '.gitignore',
            'tmux', 'nvim', 'zsh', 'pi', 'pi-broker', 'personal'}


def allowed(repo, path):
    parts = path.split('/')
    if not all(re.fullmatch(r'[a-zA-Z0-9_.+-]+', part) and part.lower() not in
               ('.', '..', '.git', '.github', '.gitattributes', '.gitmodules', '.ssh', '.env', 'node_modules')
               for part in parts):
        return False
    if repo == 'ansible':
        return path in ANSIBLE
    if parts[0] == 'personal':
        return path in ('personal/.config/personal/alias', 'personal/.config/personal/env')
    return repo == '.dotfiles' and parts[0] in DOTFILES


def git(root, *args, data=b''):
    result = sp.run(['git', '-c', 'core.hooksPath=/dev/null', *args], cwd=root, env=ENV,
                    input=data, capture_output=True, timeout=90)
    if result.returncode:
        raise RuntimeError(f'Git {args[0]} failed: {result.stderr[:500]!r}')
    return result.stdout


def full_name(repo):
    if repo not in REPOS:
        raise ValueError('Unknown Lab repository')
    return 'tmlamb/' + repo


def url(repo):
    return f'https://github.com/{full_name(repo)}.git'


def refs(repo):
    lines = git('/', 'ls-remote', '--refs', url(repo), 'refs/heads/main', 'refs/heads/dev')
    return {name.removeprefix('refs/heads/'): oid for oid, name in
            (row.split() for row in lines.decode().splitlines()) if name in ('refs/heads/main', 'refs/heads/dev')}


def fetch(root, repo):
    root.mkdir()
    git(root, 'init', '--bare', '--template=', '-q')
    branches = ['main', 'dev'] if 'dev' in refs(repo) else ['main']
    git(root, '-c', 'fetch.fsckObjects=true', 'fetch', '-q', '--no-tags', '--no-recurse-submodules',
        url(repo), *(f'refs/heads/{name}:refs/heads/{name}' for name in branches))
    tips = dict(line.split() for line in git(root, 'for-each-ref', '--format=%(refname) %(objectname)',
                                            'refs/heads/main', 'refs/heads/dev').decode().splitlines())
    return tips['refs/heads/main'], tips.get('refs/heads/dev', '')


def snapshot(root, repo, base):
    # Keep the exact upstream commit and tree IDs, but not the history or
    # excluded blobs. Build a fresh index with skip-worktree for omitted paths.
    objects = [base, git(root, 'rev-parse', base + '^{tree}').decode().strip()]
    include, skip = [], []
    for row in git(root, 'ls-tree', '-rtz', base).split(b'\0')[:-1]:
        meta, path = row.split(b'\t', 1)
        mode, kind, oid = meta.decode().split()
        if kind == 'tree':
            objects.append(oid)
        elif not allowed(repo, path.decode('utf-8')):
            skip.append(path)
        elif mode not in ('100644', '100755'):
            raise RuntimeError(f'Unsupported source mode: {path!r}')
        else:
            include.append(path)
            objects.append(oid)
    pack = git(root, 'pack-objects', '--stdout', '--no-reuse-delta', data=('\n'.join(objects)+'\n').encode())
    return pack, include, skip


def checkout(root, target, repo, base, dev=''):
    pack, include, skip = snapshot(root, repo, base)
    target.mkdir(parents=True)
    git(target, 'init', '-q', '--template=', '-b', 'dev')
    git(target, 'index-pack', '--stdin', '--promisor', data=pack)
    # Git needs partial-clone semantics to commit with omitted index blobs.
    # No automatic hydration. Only the guest's constrained Git helper may run.
    git(target, 'config', 'core.repositoryFormatVersion', '1')
    git(target, 'config', 'extensions.partialClone', 'offline')
    git(target, 'config', 'protocol.allow', 'never')
    (target / '.git/shallow').write_text(base + '\n')
    git(target, 'update-ref', 'refs/heads/dev', base)
    git(target, 'tag', 'lab-base', base)
    git(target, 'read-tree', base)
    if skip:
        git(target, 'update-index', '--skip-worktree', '-z', '--stdin', data=b'\0'.join(skip) + b'\0')
    git(target, 'checkout-index', '-z', '--stdin', data=b'\0'.join(include) + b'\0')
    git(target, 'config', 'user.name', 'Lab developer')
    git(target, 'config', 'user.email', 'lab@localhost')
    git(target, 'config', 'protocol.lab.allow', 'always')
    git(target, 'remote', 'add', '-t', 'main', '-t', 'dev', 'origin', 'lab::' + repo)
    git(target, 'config', 'branch.dev.remote', 'origin')
    git(target, 'config', 'branch.dev.merge', 'refs/heads/dev')
    if dev == base:
        git(target, 'update-ref', 'refs/remotes/origin/dev', dev)
    if git(target, 'status', '--porcelain'):
        raise RuntimeError(f'Incomplete Lab checkout: {repo}')


def prepare(stage, hard):
    state = {}
    for repo in REPOS:
        root = stage / repo
        main, dev = fetch(root, repo)
        base = main if hard or not dev else dev
        print(f'{repo}: dev from upstream {"main" if hard or not dev else "dev"} {base}', flush=True)
        checkout(root, stage / 'seed/home' / repo, repo, base, dev)
        state[repo] = dict(base=base, expected=dev, hard=hard)
    (stage / 'sources.json').write_text(json.dumps(state))
    (stage / 'seed/revision').write_text(state['.dotfiles']['base'] + '\n')
