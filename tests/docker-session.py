"""Exercise session attachment with a fake engine, no Docker or KVM required."""
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import shutil

launcher, checkout, sibling = sys.argv[1:]
scope = hashlib.sha256(os.fsencode(checkout)).hexdigest()
session = secrets.token_hex(16)
grant = ['--docker-session', session]


def launch(*args, repo=checkout, reject=None):
    result = subprocess.run([launcher, '--repo', repo, *args], capture_output=True, timeout=12)
    if reject is None:
        assert result.returncode == 0, result.stderr
    else:
        assert result.returncode != 0 and reject in result.stderr, result.stderr


probe = '''
import os, socket, sys
assert os.environ['DOCKER_HOST'] == 'unix:///run/agent/docker.sock'
assert not os.path.exists('/var/run/docker.sock')
assert not os.path.exists('/run/user')
with socket.socket(socket.AF_UNIX) as client:
    client.settimeout(5)
    client.connect('/run/agent/docker.sock')
    client.sendall(b'ready')
    assert client.recv(32) == sys.argv[1].encode()
    assert client.recv(32) == b''
'''

@contextmanager
def fake_session():
    directory = Path('/run/user') / str(os.getuid()) / ('sandbox-docker.' + session)
    original = Path.cwd()
    directory.mkdir(mode=0o700)
    try:
        endpoint = directory / ('host-' + scope)
        endpoint.mkdir(mode=0o700)
        # Relative socket addresses avoid Linux's sun_path length limit.
        os.chdir(endpoint)
        yield endpoint
    finally:
        os.chdir(original)
        shutil.rmtree(directory)


def test_session():
    with fake_session() as endpoint:
        with socket.socket(socket.AF_UNIX) as server:
            server.bind('engine.sock')
            server.listen()
            server.settimeout(10)
            args = ['--workspace', '--network', 'host', *grant]
            mismatch = b'Docker session unavailable'
            launch('--workspace', *grant, 'true', reject=mismatch)
            launch(*args, 'true', repo=sibling, reject=mismatch)
            launch(*grant, 'true', reject=b'single checkout workspace')
            launch('--prefetch-npm', *grant, reject=b'unknown option: --prefetch-npm')
            launch('--workspace', '--docker-session', '../bad', 'true', reject=b'expected one Docker')
            endpoint.chmod(0o755)
            launch(*args, 'true', reject=mismatch)
            endpoint.chmod(0o700)
            os.rename('engine.sock', 'real.sock')
            os.symlink('real.sock', 'engine.sock')
            launch(*args, 'true', reject=b'unsafe Docker session socket')
            os.unlink('engine.sock')
            os.rename('real.sock', 'engine.sock')
            # Matching panes can share one endpoint. Neither the default
            # workspace nor an explicit Restricted request may inherit it.
            panes = []
            connections = []
            try:
                for index in ('first', 'second'):
                    panes.append(subprocess.Popen([launcher, '--repo', checkout, *args,
                                                   'python3', '-ISB', '-c', probe, index],
                                                  stdout=subprocess.DEVNULL))
                    with server.accept()[0] as check:
                        check.settimeout(5)
                        assert check.recv(1) == b''  # launcher liveness check
                    peer = server.accept()[0]
                    connections.append(peer)
                    peer.settimeout(5)
                    assert peer.recv(5, socket.MSG_WAITALL) == b'ready'
                    peer.sendall(index.encode())
                launch('--workspace', 'test', '!', '-e', '/run/agent/docker.sock')
                launch('--workspace', *grant, 'true', reject=mismatch)
                for peer in connections:
                    peer.close()
                for pane in panes:
                    assert pane.wait(timeout=10) == 0
            finally:
                for peer in connections:
                    peer.close()
                for pane in panes:
                    if pane.poll() is None:
                        pane.kill()
                        pane.wait()
        launch(*args, 'true', reject=b'no longer listening')
    launch(*args, 'true', reject=b'Docker session unavailable')
    # The automatically acquired service may disappear before the launcher
    # attaches. Keep the ordinary shell, never an ambient Docker endpoint.
    launch('--workspace', '--optional-docker-session', session, 'bash', '-c',
           '[[ -z ${DOCKER_HOST:-} && ! -e /run/agent/docker.sock && ! -e /var/run/docker.sock ]]')


test_session()
print('Docker session attachment checks passed.')
