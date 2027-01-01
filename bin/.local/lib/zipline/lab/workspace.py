"""Build a pristine Arch template. Never boot or update it in place."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

LIB = Path(__file__).resolve().parent
sys.path.insert(0, str(LIB))
from installer import provision
from sources import REPOS, checkout, git

HOME = Path.home()
ROOT = HOME / '.local/state/sandbox/lab'


def install():
    if HOME != Path('/home/tom') or os.getuid() == 0 or Path('/etc/zipline-lab').exists():
        raise RuntimeError('Install from the tom workstation account')
    os.umask(0o077)
    ROOT.mkdir(parents=True, exist_ok=True)
    with (ROOT / 'install.lock').open('a') as lock, tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if (ROOT / 'template').exists():
            raise RuntimeError('Arch template already installed; refusing to overwrite it')
        if shutil.disk_usage(ROOT).free < 128 * 1024**3:
            raise RuntimeError('Need 128 GiB available for staging')
        stage = Path(tmp)
        for repo in REPOS:
            source = HOME / repo
            base = git(source, 'rev-parse', '--verify', 'HEAD^{commit}').decode().strip()
            branch = git(source, 'symbolic-ref', '--short', 'HEAD').decode().strip()
            print(f'{repo}: filtered local {branch} {base}', flush=True)
            checkout(source, stage / 'seed/home' / repo, repo, base, branch)
            if repo == '.dotfiles':
                (stage / 'seed/revision').write_text(base + '\n')
        sp.run(['/usr/bin/bash', '-p', LIB / 'stage.sh'], cwd=stage, check=True)
        print('Running Ansible in the offline Arch installer...', flush=True)
        try:
            provision(stage)
        finally:
            if (stage / 'install.log').exists():
                (stage / 'install.log').replace(ROOT / 'install.log')
        if b'error: command failed' in (ROOT / 'install.log').read_bytes():
            raise RuntimeError('Package hook failed; inspect install.log')
        machine = stage / 'machine'
        machine.mkdir()
        (stage / 'disk').rename(machine / 'root.ext4')
        (stage / 'boot/kernel').rename(machine / 'kernel')
        # All devices needed to mount the raw ext4 root are built in.
        (machine / 'initrd').write_bytes(sp.check_output(['cpio', '--quiet', '-o', '-H', 'newc'], input=b''))
        runtime = json.loads((LIB.parent / 'runtime.json').read_text())
        (machine / 'manifest.json').write_text(json.dumps(runtime['gondolin']))
        (machine / 'root.ext4').chmod(0o400)
        machine.rename(ROOT / 'template')
    print('Installed. Choose Lab with Shift-Tab in zl.')


if __name__ == '__main__':
    try:
        install()
    except (OSError, RuntimeError, sp.CalledProcessError) as error:
        sys.exit(f'Arch workspace: {error}')
