"""Rootless Docker acceptance worker with synthetic binds and optional test storage."""
import os
import sys
from contextlib import contextmanager
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
from docker_engine import BIND, bootstrap, channel, listener, wait_ready
from docker_session import Session, start
from docker_inputs import pinned, project_fds

LIVE_FIXTURE = object()


def service_process(scope, executable):
    """After Docker is ready, pin a single fixture process, not a startup probe."""
    matches = []
    for pid in (scope / 'cgroup.procs').read_text().split():
        try:
            fd = os.pidfd_open(int(pid))
        except ProcessLookupError:
            continue
        try:
            if Path(f'/proc/{pid}/exe').samefile(executable):
                matches.append(fd)
                continue
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            pass
        os.close(fd)
    if len(matches) != 1:
        for fd in matches:
            os.close(fd)
        raise RuntimeError(f'expected one {executable} process in the engine service')
    return matches[0]


@contextmanager
def live_fd(checkout):
    with pinned(checkout) as root:
        source = os.open('mocks', os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root)
    try:
        yield [checkout / 'mocks'], [source]
    finally:
        os.close(source)


@contextmanager
def listeners(endpoint, checkout, grants):
    info = checkout.stat()
    inputs = live_fd(checkout) if grants is LIVE_FIXTURE else project_fds(checkout, (info.st_dev, info.st_ino))
    with inputs as (paths, sources), listener(endpoint, 'forward.sock') as bridge:
        with listener(endpoint, 'engine.sock') as engine, channel(engine, sources, bridge) as channels:
            yield paths, channels


def launch(session, work, checkout, prefix, *, grants=None, store=None, limited=False):
    storage = None
    if store is not None:
        storage = ['--bind', store, '/var/lib/docker']
    elif limited:
        storage = ['--size', str(64 << 20), '--tmpfs', '/var/lib/docker']
    with listeners(session.endpoint, checkout, grants) as (targets, channels):
        bootstrap(session, prefix, targets, channels, storage=storage,
                  log=work / f'{checkout.name}.log', network_log=work / f'{checkout.name}-slirp.log')
    wait_ready(session)
    cgroup = Path('/proc/self/cgroup').read_text().strip().split(':', 2)[2]
    (work / f'{checkout.name}.scope').write_text('/sys/fs/cgroup' + cgroup + '\n')
    session.serve()


if __name__ == '__main__':
    if sys.argv[1] == '--serve':
        launch(Session(*sys.argv[2:6]), *map(Path, sys.argv[6:]), grants=LIVE_FIXTURE)
    else:
        token, owner, checkout, network, prefix = sys.argv[1:]
        start(token, int(owner), checkout, network, __file__, os.getcwd(), checkout, prefix)
