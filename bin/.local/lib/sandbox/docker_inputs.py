"""Pin the sandbox launcher's single-worktree mount plan for a Docker service."""
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
import stat
import subprocess

LAUNCHER = Path(__file__).resolve().parents[2] / 'scripts/sandbox'


@contextmanager
def pinned(path):
    """Never follow a symlink, including in an ancestor of a Git metadata file."""
    if path.anchor != '/' or not path.name or '..' in path.parts:
        raise ValueError('expected a canonical project path')
    flags = os.O_PATH | os.O_NOFOLLOW
    fd = os.open('/', flags | os.O_DIRECTORY)
    try:
        for name in path.parts[1:]:
            child = os.open(name, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        mode = os.fstat(fd).st_mode
        if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
            raise ValueError('unexpected project mount type')
        yield fd
    finally:
        os.close(fd)


def plan(checkout):
    raw = subprocess.check_output([LAUNCHER, '--worktree-mounts', checkout], timeout=8)
    fields = os.fsdecode(raw).split('\0')
    if fields.pop() or len(fields) % 3:
        raise ValueError('invalid workspace mount plan')
    mounts = []
    for option, source, target in zip(fields[::3], fields[1::3], fields[2::3], strict=True):
        if source != target or option != ('--ro-bind' if mounts else '--bind'):
            raise ValueError('unsupported workspace mount')
        mounts.append(Path(source))
    if mounts[:2] != [checkout, checkout / '.git'] or len(mounts) > 32:
        raise ValueError('expected a protected workspace checkout')
    return mounts


@contextmanager
def project_fds(checkout, expected):
    # Pin every source before crossing the namespace boundary. Check the plan
    # again so a replaced gitfile cannot silently redirect the metadata grants.
    paths = plan(checkout)
    with ExitStack() as stack:
        fds = [stack.enter_context(pinned(path)) for path in paths]
        info = os.fstat(fds[0])
        if (info.st_dev, info.st_ino) != expected:
            raise ValueError('Docker checkout replaced since approval')
        if not stat.S_ISREG(os.fstat(fds[1]).st_mode) or os.fstat(fds[1]).st_nlink != 1:
            raise ValueError('expected an unlinked Git pointer file')
        if plan(checkout) != paths:
            raise ValueError('project grants changed during startup')
        for path, fd in zip(paths, fds, strict=True):
            with pinned(path) as current:
                if not os.path.sameopenfile(current, fd):
                    raise ValueError('project mount changed during startup')
        yield paths, fds
