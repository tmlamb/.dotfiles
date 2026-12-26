"""Transient user-service cleanup tests without a VM or Docker daemon."""
import os
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
from docker_session import Session, start


def check_native_inputs(directory):
    # No Docker dependencies: check the actual one-shot bootstrap used by the
    # native backend, including a directory swap between selection and bind.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from native_engine import BIND, LIVE_FIXTURE, listeners
    checkout = directory / 'checkout'
    source = checkout / 'mocks'
    outside = directory / 'outside'
    source.mkdir(parents=True)
    outside.mkdir()
    (source / 'approved').touch()
    (outside / 'private').touch()
    with listeners(directory, directory, checkout, LIVE_FIXTURE) as (_, (channel, _)):
        source.rename(checkout / 'original')
        source.symlink_to(outside)
        subprocess.run([
            sys.executable, '-ISB', '-c', BIND, '["/input"]', '--unshare-all', '--die-with-parent',
            '--ro-bind', '/usr', '/usr', '--symlink', 'usr/lib', '/lib64', '--dev', '/dev',
            '--proc', '/proc', '--clearenv', '--', '/usr/bin/bash', '-ec',
            '[[ -f /input/approved && ! -e /input/private && ! -w /input ]]',
        ], stdin=channel, check=True, timeout=5)
    # A substituted root must be rejected on a fresh selection as well.
    with tempfile.TemporaryDirectory(dir=directory) as new:
        try:
            with listeners(Path(new), Path(new), checkout, LIVE_FIXTURE):
                raise AssertionError('symlinked input accepted')
        except NotADirectoryError:
            pass


def worker():
    vm = Session(*sys.argv[2:6])
    directory = Path(sys.argv[6])
    os.chdir(vm.endpoint)
    child = vm.spawn('fake engine', ['/usr/bin/python3', '-ISB', '-c', '''
import socket, subprocess, sys
from pathlib import Path
if sys.argv[1] == 'indirect':
    helper = subprocess.Popen(['/usr/bin/sleep', '90'])
    Path('helper.pid').write_text(str(helper.pid))
with socket.socket(socket.AF_UNIX) as listener:
    listener.bind('engine.sock')
    listener.listen()
    with listener.accept()[0] as client:
        client.sendall(b'live')
        client.recv(1)
''', sys.argv[7]], directory / 'engine.log')
    vm.wait_for(Path('engine.sock').is_socket)
    if sys.argv[7] == 'indirect':
        helper = int(Path('helper.pid').read_text())
        vm.watch('indirect helper', os.pidfd_open(helper))
    else:
        helper = vm.spawn('fake helper', ['/usr/bin/sleep', '90'], directory / 'helper.log')
    (directory / 'processes').write_text(f'{os.getpid()} {child} {helper}')
    if sys.argv[7] == 'startup':
        vm.wait_for(lambda: False, 15)
    vm.serve()


def wait_until(predicate):
    for _ in range(100):
        if predicate():
            return
        time.sleep(.08)
    raise TimeoutError('service did not reach expected state')


def exercise(directory, failure):
    session = secrets.token_hex(16)
    unit = f'sandbox-docker.{session}.service'
    runtime = Path('/run/user') / str(os.getuid()) / f'sandbox-docker.{session}'
    owner = subprocess.Popen(['/usr/bin/sleep', '90'])
    marker = directory / 'processes'
    starter = None
    try:
        if failure == 'startup':
            starter = subprocess.Popen([sys.executable, '-ISB', __file__, '--start', session,
                                        str(owner.pid), directory], stderr=subprocess.DEVNULL)
            wait_until(lambda: marker.is_file() and marker.stat().st_size)
            owner.kill()
            assert starter.wait(timeout=10) != 0, 'interrupted start reported success'
        else:
            start(session, owner.pid, directory, 'none', __file__, directory, failure)
        supervisor, child, helper = map(int, marker.read_text().split())
        if failure != 'startup':
            with socket.socket(socket.AF_UNIX) as client:
                client.settimeout(8)
                # Use a short path even when the underlying endpoint is long.
                alias = directory / 'socket'
                alias.symlink_to(next(runtime.glob('none-*/engine.sock')))
                client.connect(str(alias))
                assert client.recv(4, socket.MSG_WAITALL) == b'live'
                if failure == 'owner':
                    owner.kill()
                elif failure in ('helper', 'indirect'):
                    os.kill(helper, signal.SIGKILL)
                elif failure == 'supervisor':
                    os.kill(supervisor, signal.SIGKILL)
                else:
                    subprocess.run(['systemctl', '--user', 'stop', unit], check=True, timeout=10)
                assert client.recv(1) == b'', 'client connection survived revocation'
        wait_until(lambda: not runtime.exists())
        for pid in (supervisor, child, helper):
            wait_until(lambda: not Path(f'/proc/{pid}').exists())
    finally:
        owner.kill()
        owner.wait()
        if starter and starter.poll() is None:
            starter.kill()
            starter.wait()
        if runtime.exists():
            subprocess.run(['systemctl', '--user', 'stop', unit], timeout=10)


if __name__ == '__main__':
    if sys.argv[1:] and sys.argv[1] == '--serve':
        worker()
    elif sys.argv[1:] and sys.argv[1] == '--start':
        start(sys.argv[2], int(sys.argv[3]), sys.argv[4], 'none', __file__, sys.argv[4], 'startup')
    else:
        with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
            check_native_inputs(Path(tmp))
        print('Native input pinning and substitution checks passed.')
        for case in ('startup', 'owner', 'helper', 'indirect', 'supervisor', 'stop'):
            with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
                exercise(Path(tmp), case)
            print(f'Docker supervisor cleanup passed: {case}')
