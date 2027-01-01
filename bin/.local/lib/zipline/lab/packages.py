"""Resolve for an empty Arch root. Never run pacman transactions on the host."""
import base64
import concurrent.futures
import hashlib
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys

BOOTSTRAP = ('base linux sudo git ansible docker docker-compose docker-buildx go gopls '
             'git-delta lua-language-server typescript typescript-language-server').split()
# Pre-fetch the superset required by the target, not the host's effective
# manifest (a workstation with a local Neovim build omits its Arch package).
TOOLS = 'base-devel nodejs npm cpio rsync fd'.split()


def resolve(packages):
    return sp.check_output(['pacman', '--dbpath', Path('db').absolute(), '-Sp', '--noconfirm',
                            '--print-format', '%h %l %g', '--', *packages], text=True).splitlines()


def stage(item):
    row, folder = item
    digest, url, signature = row.split()
    name = url.split('/')[-1]
    if not re.fullmatch(r'[\w.+@:-]+\.pkg\.tar\.zst', name):
        raise ValueError(f'Unexpected package: {name}')
    target = Path('seed', folder, name)
    if url.startswith('file:///var/cache/pacman/pkg/'):
        shutil.copyfile(Path('/var/cache/pacman/pkg', name), target)
    else:
        sp.run(['curl', '-qfsSL', '--proto', '=https', '--max-time', '180', '--retry', '2',
                '-o', target, url], check=True)
    with target.open('rb') as f:
        if hashlib.file_digest(f, 'sha256').hexdigest() != digest:
            raise ValueError(f'Bad SHA256: {name}')
    check = sp.run(['gpg', '--no-options', '--homedir', '/etc/pacman.d/gnupg', '--batch',
                    '--no-auto-check-trustdb', '--lock-never', '--status-fd', '1',
                    '--verify', '-', target], input=base64.b64decode(signature, validate=True),
                   capture_output=True)
    if check.returncode or not re.search(rb'^\[GNUPG:\] TRUST_(FULLY|ULTIMATE) ', check.stdout, re.M):
        raise ValueError(f'Untrusted Arch signature: {name}')


if __name__ == '__main__':
    Path('db/local').mkdir(parents=True)
    Path('db/sync').symlink_to('/var/lib/pacman/sync')
    Path('seed/bootstrap').write_text('\n'.join(BOOTSTRAP) + '\n')
    Path('seed/packages').mkdir()
    Path('seed/repo').mkdir()
    manifest = Path('seed/home/.dotfiles/arch/sandbox.packages').read_text().splitlines()
    names = [p for p in manifest if p and not p.startswith('#')]
    if not names or not all(re.fullmatch('[a-z0-9][a-z0-9@._+-]*', p) for p in names):
        raise ValueError('Invalid Arch manifest')
    rows = dict.fromkeys(resolve(BOOTSTRAP + TOOLS + names), 'repo')
    rows.update(dict.fromkeys(resolve(BOOTSTRAP), 'packages'))
    print(f'Staging and verifying {len(rows)} Arch packages...', file=sys.stderr)
    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
        list(pool.map(stage, rows.items()))
    repo = Path('seed/repo')
    sp.run(['repo-add', '-q', 'lab.db.tar.gz', *sorted(p.name for p in repo.glob('*.pkg.tar.zst'))],
           cwd=repo, check=True)
