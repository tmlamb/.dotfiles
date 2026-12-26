"""Synthetic-only live binds, storage overrides and app relay for engine comparisons."""
import os
import sys
from contextlib import contextmanager
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
from docker_engine import BIND, DAEMON, HANDSHAKE, bootstrap, channel, listener
from docker_inputs import pinned, project_fds

LIVE_FIXTURE = object()
ACTIVATE = 'count = 2\n' + HANDSHAKE + r'''
relay = subprocess.Popen(['/socat', '-t', '60', 'ACCEPT-FD:0,fork', 'TCP4:127.0.0.1:3000'], stdin=fds[1])
required.add(relay.pid)
os.close(fds[1])
''' + DAEMON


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
def listeners(endpoint, ports, checkout, grants):
    info = checkout.stat()
    inputs = live_fd(checkout) if grants is LIVE_FIXTURE else project_fds(checkout, (info.st_dev, info.st_ino))
    with inputs as (paths, sources), listener(ports, 'app.sock') as app:
        with listener(endpoint, 'engine.sock') as engine, channel(engine, sources, app) as channels:
            yield paths, channels


def launch(session, work, checkout, prefix, *, grants=None, store=None, limited=False):
    storage = None
    if store is not None:
        storage = ['--bind', store, '/var/lib/docker']
    elif limited:
        storage = ['--size', str(64 << 20), '--tmpfs', '/var/lib/docker']
    ports = session.runtime / 'ports'
    ports.mkdir()
    (work / f'ports-{checkout.name}').symlink_to(ports)
    with listeners(session.endpoint, ports, checkout, grants) as (targets, channels):
        bootstrap(session, prefix, targets, channels, storage=storage,
                  log=work / f'{checkout.name}.log', network_log=work / f'{checkout.name}-slirp.log',
                  extra=['--ro-bind', prefix / 'bin/socat', '/socat'], activate=ACTIVATE)
