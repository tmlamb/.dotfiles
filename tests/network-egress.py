"""Exercise the real gateway against a disposable offline workstation, never the LAN."""
from contextlib import contextmanager
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
import egress


CONNECTED = '8.8.4.2'
PUBLIC = '8.8.8.8'
PRIVATE = ('10.42.1.1', '172.20.0.1', '192.168.1.1', '100.64.1.2', '169.254.169.254', '198.18.0.1')
ABSTRACT = '\0sandbox-test'
QUERY = (b'\x01\x23\x01\x00\x00\x01' + bytes(6) + b'\x05probe\x07invalid\x00\x00\x01\x00\x01')


def client(port):
    egress.pane()
    print('ready', flush=True)
    with socket.socket(socket.AF_UNIX) as unix:
        assert unix.connect_ex(ABSTRACT) != 0
    for line in sys.stdin:
        action, address = line.split()
        if action == 'dns':
            with socket.socket(type=socket.SOCK_DGRAM) as resolver:
                resolver.settimeout(3)
                resolver.sendto(QUERY, ('10.0.2.3', 53))
                answer = resolver.recv(512)
                assert answer[:2] == QUERY[:2] and answer[12:-16] == QUERY[12:]
                assert socket.inet_ntoa(answer[-4:]) == address
            action = 'deny'
        with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
            tcp.settimeout(3)
            udp.settimeout(3)
            status = tcp.connect_ex((address, port))
            udp.sendto(address.encode(), (address, port))
            if action == 'allow':
                assert status == 0 and tcp.recv(1) == b'1', address
                assert udp.recv(1) == b'1', address
            else:
                assert action == 'deny' and status != 0, address
        print('done', flush=True)


def ip(*args):
    subprocess.run(['/usr/bin/ip', *args], check=True)


@contextmanager
def pane(tcp, udp, unix, dns):
    def expect(message):
        assert select.select([child.stdout], [], [], 6)[0], 'gateway timeout'
        assert child.stdout.readline().strip() == message

    def probe(action, address):
        child.stdin.write(f'{action} {address}\n')
        child.stdin.flush()
        if action == 'dns':
            # The synthetic resolver returns a private or connected address.
            # Receiving the answer must not confer connectivity to that IP.
            query, addr = dns.recvfrom(512)
            assert query == QUERY
            dns.sendto(query[:2] + b'\x81\x80\x00\x01\x00\x01' + bytes(4) + query[12:] +
                       b'\xc0\x0c\x00\x01\x00\x01' + bytes(4) + b'\x00\x04' + socket.inet_aton(address), addr)
        if action == 'allow':
            with tcp.accept()[0] as peer:
                assert peer.getsockname()[0] == address
                peer.sendall(b'1')
            data, addr = udp.recvfrom(64)
            assert data == address.encode(), data
            udp.sendto(b'1', addr)
        expect('done')
        assert not select.select([tcp, udp, unix, dns], [], [], .05)[0], (action, address)

    with subprocess.Popen([sys.executable, '-ISB', __file__, str(tcp.getsockname()[1])],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as child:
        try:
            expect('ready')
            yield probe
            child.stdin.close()
            assert child.wait(timeout=5) == 0
        finally:
            if child.poll() is None:
                child.kill()


def workstation():
    assert os.getuid() == 0 and socket.if_nameindex() == [(1, 'lo')]
    ip('link', 'set', 'lo', 'up')
    ip('link', 'add', 'office', 'type', 'dummy')
    ip('link', 'set', 'office', 'up')
    ip('addr', 'add', CONNECTED + '/24', 'dev', 'office')
    with (socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp,
          socket.socket(socket.AF_UNIX) as unix, socket.socket(type=socket.SOCK_DGRAM) as dns):
        tcp.bind(('0.0.0.0', 0))
        udp.bind(('0.0.0.0', tcp.getsockname()[1]))
        unix.bind(ABSTRACT)
        dns.bind(('127.0.0.1', 53))
        unix.listen()
        tcp.listen()
        for sock in (tcp, udp, dns):
            sock.settimeout(4)
        sockets = tcp, udp, unix, dns
        with pane(*sockets) as original:
            for address in (*PRIVATE, PUBLIC):
                ip('addr', 'add', address + '/32', 'dev', 'lo')
            for address in ('127.0.0.1', '10.0.2.2', '10.0.2.3', CONNECTED, *PRIVATE):
                original('deny', address)
            original('dns', PRIVATE[0])
            original('dns', CONNECTED)
            original('allow', PUBLIC)
            # Change interfaces. A previously public destination is now local;
            # existing panes keep their old rules, new ones see the new route.
            ip('link', 'del', 'office')
            ip('link', 'add', 'vpn', 'type', 'dummy')
            ip('link', 'set', 'vpn', 'up')
            ip('addr', 'del', PUBLIC + '/32', 'dev', 'lo')
            ip('addr', 'add', PUBLIC + '/24', 'dev', 'vpn')
            ip('route', 'add', 'default', 'dev', 'vpn')
            ip('route', 'add', '9.9.9.0/24', 'dev', 'vpn', 'table', '123')
            original('allow', PUBLIC)
            original('deny', PRIVATE[0])
            with pane(*sockets) as connected:
                connected('deny', PUBLIC)
                # Local listeners added after the snapshot make both probes
                # routable without sending packets to a real public network.
                ip('addr', 'add', '9.9.9.9/32', 'dev', 'lo')
                connected('deny', '9.9.9.9')
                ip('addr', 'add', CONNECTED + '/32', 'dev', 'lo')
                connected('allow', CONNECTED)
                original('deny', CONNECTED)
                ip('link', 'del', 'vpn')
                ip('addr', 'add', PUBLIC + '/32', 'dev', 'lo')
                connected('deny', PUBLIC)
                original('allow', PUBLIC)
        # Two more-specific half-default routes cover all IPv4. Unlike a
        # single default, they deliberately block even public destinations.
        ip('route', 'add', '0.0.0.0/1', 'dev', 'lo')
        ip('route', 'add', '128.0.0.0/1', 'dev', 'lo')
        assert egress.blocked() == '0.0.0.0/0'
        with pane(*sockets) as split:
            for address in ('1.1.1.1', '150.1.1.1'):
                ip('addr', 'add', address + '/32', 'dev', 'lo')
                split('deny', address)
    print('Isolated TCP/UDP, DNS answers, route snapshots, interface changes and VPN routes passed.')


if __name__ == '__main__':
    if len(sys.argv) == 1:
        # Only the private mount namespace sees this test resolver.
        with tempfile.NamedTemporaryFile() as config:
            config.write(b'nameserver 127.0.0.1\n')
            config.flush()
            subprocess.run(['/usr/bin/unshare', '--map-root-user', '--net', '--mount', '--propagation', 'private',
                            '--', '/usr/bin/bash', '-ec', 'mount --bind "$1" /etc/resolv.conf; shift; exec "$@"',
                            'workstation', config.name, sys.executable, '-ISB', __file__, 'workstation'], check=True)
    elif sys.argv[1] == 'workstation':
        workstation()
    else:
        client(int(sys.argv[1]))
