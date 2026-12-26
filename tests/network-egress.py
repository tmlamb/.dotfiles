"""Exercise the real gateway against an isolated fake workstation, never the LAN."""
import os
from pathlib import Path
import select
import socket
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
import egress


# The fake host starts with no external interfaces or default route. Test both
# a public prefix present at launch and addresses added after the snapshot.
CONNECTED = '8.8.4.2'
PUBLIC = '8.8.8.8'
PRIVATE = ('10.42.1.1', '172.20.0.1', '192.168.1.1', '100.64.1.2', '169.254.169.254', '198.18.0.1')
ABSTRACT = '\0sandbox-test'


def client(port):
    egress.pane()
    print('ready', flush=True)
    assert input() == 'go'
    with socket.socket(socket.AF_UNIX) as unix:
        assert unix.connect_ex(ABSTRACT) != 0
    for address in ('127.0.0.1', '10.0.2.2', '10.0.2.3', CONNECTED, *PRIVATE):
        with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
            tcp.settimeout(1)
            assert tcp.connect_ex((address, port)) != 0, address
            udp.sendto(address.encode(), (address, port))
    with socket.create_connection((PUBLIC, port), timeout=3) as tcp:
        tcp.sendall(b'allowed')
        assert tcp.recv(1) == b'1'
    with socket.socket(type=socket.SOCK_DGRAM) as udp:
        udp.settimeout(3)
        udp.sendto(b'allowed', (PUBLIC, port))
        assert udp.recv(1) == b'1'


def workstation():
    assert os.getuid() == 0 and socket.if_nameindex() == [(1, 'lo')]
    def ip(*args):
        subprocess.run(['/usr/bin/ip', *args], check=True)

    ip('link', 'set', 'lo', 'up')
    ip('addr', 'add', CONNECTED + '/24', 'dev', 'lo')
    with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp, socket.socket(socket.AF_UNIX) as unix:
        tcp.bind(('0.0.0.0', 0))
        port = tcp.getsockname()[1]
        udp.bind(('0.0.0.0', port))
        unix.bind(ABSTRACT)
        unix.listen()
        tcp.listen()
        tcp.settimeout(8)
        udp.settimeout(5)
        with subprocess.Popen([sys.executable, '-ISB', __file__, str(port)], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as child:
            try:
                assert child.stdout.readline().strip() == 'ready'
                # PUBLIC simulates the internet without sending anything outside
                # this namespace. SPECIAL must apply even to newly added routes.
                for address in (*PRIVATE, PUBLIC):
                    ip('addr', 'add', address + '/32', 'dev', 'lo')
                child.stdin.write('go\n')
                child.stdin.flush()
                with tcp.accept()[0] as peer:
                    peer.settimeout(3)
                    assert peer.getsockname()[0] == PUBLIC and peer.recv(7, socket.MSG_WAITALL) == b'allowed'
                    peer.sendall(b'1')
                data, addr = udp.recvfrom(64)
                assert data == b'allowed', data
                udp.sendto(b'1', addr)
                assert child.wait(timeout=5) == 0
                assert not select.select([tcp, udp, unix], [], [], .1)[0]
            finally:
                if child.poll() is None:
                    child.kill()
    print('Private gateway: isolated loopback, abstract sockets, connected routes, TCP and UDP passed.')


if __name__ == '__main__':
    if len(sys.argv) == 1:
        os.execv('/usr/bin/unshare', ['unshare', '--map-root-user', '--net', '--',
                                     sys.executable, '-ISB', __file__, 'workstation'])
    elif sys.argv[1] == 'workstation':
        workstation()
    else:
        client(int(sys.argv[1]))
