"""Exercise Docker's actual pinned workspace plan without installing Docker."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
import docker_inputs as inputs
from docker_engine import BIND, channel, listener


def reject(checkout, expected):
    try:
        with inputs.project_fds(checkout, expected):
            raise AssertionError('unsafe project selection accepted')
    except (ValueError, FileNotFoundError, subprocess.CalledProcessError):
        pass


def check(root):
    project = root / 'project with spaces'
    checkout = project / 'topic'
    bare = project / '.bare'
    git = {'PATH': '/usr/bin', 'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_CONFIG_NOSYSTEM': '1'}
    subprocess.run(['git', 'init', '-q', '--bare', bare], env=git, check=True)
    for tree in (checkout, project / 'sibling'):
        subprocess.run(['git', '-C', bare, 'worktree', 'add', '-q', '--orphan', '-b', tree.name, tree],
                       env=git, check=True)
    (checkout / 'new').write_text('edited')
    (checkout / '.hidden').touch()
    (checkout / 'sibling').symlink_to('../sibling')
    (checkout / 'outside.sock').symlink_to(root / 'host.sock')
    info = checkout.stat()
    expected = info.st_dev, info.st_ino
    with socket.socket(socket.AF_UNIX) as host:
        host.bind(str(root / 'host.sock'))
        host.listen()
        assert (checkout / 'outside.sock').is_socket()
        with inputs.project_fds(checkout, expected) as (paths, fds):
            assert paths[:2] == [checkout, checkout / '.git']
            assert bare / 'worktrees/topic' in paths and bare / 'config' not in paths
            (checkout / 'new').rename(checkout / 'live')
            with listener(root, 'engine.sock') as engine, channel(engine, fds) as (receiver, _):
                subprocess.run([sys.executable, '-ISB', '-c', BIND, json.dumps(list(map(str, paths))),
                                '--unshare-all', '--die-with-parent', '--ro-bind', '/usr', '/usr',
                                '--symlink', 'usr/lib', '/lib64', '--proc', '/proc', '--dev', '/dev',
                                '--clearenv', '--chdir', checkout, '--', '/usr/bin/bash', '-ec', '''
                    [[ $(<live) == edited && -f .hidden && ! -e sibling && ! -e ../sibling ]]
                    [[ ! -S outside.sock && ! -e /run/user && ! -e /var/run/docker.sock ]]
                    [[ -r .git && -r ../.bare/HEAD && -r ../.bare/worktrees/topic/HEAD ]]
                    [[ ! -e ../.bare/config && ! -e ../.bare/worktrees/sibling ]]
                    for file in .git ../.bare/HEAD ../.bare/worktrees/topic/HEAD; do
                        if (echo changed >"$file") 2>/dev/null; then exit 1; fi
                    done
                    echo returned >live
                '''], stdin=receiver, timeout=8, check=True)
        assert (checkout / 'live').read_text() == 'returned\n'
    reject(checkout, (info.st_dev, info.st_ino + 1))
    (checkout / 'alias').hardlink_to(checkout / '.git')
    reject(checkout, expected)
    (checkout / 'alias').unlink()
    # Path replacement while the launcher validates a second time must not
    # switch the pinned checkout or a metadata bind to another inode.
    original = inputs.plan
    calls = 0

    def swap(path):
        nonlocal calls
        calls += 1
        if calls == 2:
            (bare / 'HEAD').rename(bare / 'saved')
            (bare / 'HEAD').write_bytes((bare / 'saved').read_bytes())
        return original(path)

    with patch.object(inputs, 'plan', swap):
        reject(checkout, expected)
    assert calls == 2
    checkout.rename(project / 'saved')
    checkout.symlink_to(project / 'sibling')
    reject(checkout, expected)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='docker-inputs.', dir=Path.home()) as directory:
        check(Path(directory))
    print('Live Docker project, protected Git mounts, outside socket and substitution checks passed.')
