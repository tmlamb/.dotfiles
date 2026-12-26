"""Private IPv4 gateway for both Networked panes and rootless Docker.

Only slirp runs in the host network. The namespace containing the firewall
is never given to the workload, even when it administers its own network.
"""
import ipaddress
import json
import os
from pathlib import Path
import socket
import subprocess
import sys


# Include carrier NAT, link-local/metadata, benchmarks, transition, multicast
# and reserved addresses. No IPv6 forwarding or automatic incoming ports.
SPECIAL = ('0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8',
           '169.254.0.0/16', '172.16.0.0/12', '192.0.0.0/24', '192.0.2.0/24',
           '192.88.99.0/24', '192.168.0.0/16', '198.18.0.0/15', '198.51.100.0/24',
           '203.0.113.0/24', '224.0.0.0/3')


def blocked():
    # Snapshot local, directly connected and more-specific routes (including
    # VPNs) before leaving the host. Only canonical IPv4 prefixes enter nft.
    routes = json.loads(subprocess.check_output(
        ['/usr/bin/ip', '-j', '-4', 'route', 'show', 'table', 'all'], timeout=3))
    prefixes = [ipaddress.IPv4Network(p) for p in SPECIAL]
    prefixes.extend(ipaddress.IPv4Network(r['dst']) for r in routes if r['dst'] != 'default')
    return ', '.join(map(str, ipaddress.collapse_addresses(prefixes)))


def gateway(net, deny):
    # Caller has entered a private user namespace. Never change host sysctls
    # or install firewall rules in the container's own network namespace.
    os.unshare(os.CLONE_NEWNET)
    router = os.open('/proc/self/ns/net', os.O_RDONLY)
    subprocess.run(['/usr/bin/nft', '-f', '-'], check=True, text=True, input=f'''
table inet sandbox {{
    chain input {{ type filter hook input priority filter; policy drop; }}
    chain forward {{
        type filter hook forward priority filter; policy drop;
        iifname "tap0" oifname "inside" ct state established,related accept
        iifname "inside" oifname "tap0" ip saddr 10.0.3.2 jump outbound
    }}
    chain outbound {{
        ip hdrlength != 5 drop
        ip daddr 10.0.2.3 meta l4proto {{ tcp, udp }} th dport 53 accept
        ip daddr {{ {deny} }} reject
        ip protocol {{ tcp, udp }} accept
    }}
    chain nat {{ type nat hook postrouting priority srcnat; oifname "tap0" masquerade; }}
}}
''')
    Path('/proc/sys/net/ipv4/ip_forward').write_text('1')

    def ip(batch):
        subprocess.run(['/usr/bin/ip', '-batch', '-'], input=batch, text=True, check=True, pass_fds=(net,))

    ip(f'''link add inside type veth peer name uplink0
link set uplink0 netns /proc/self/fd/{net}
addr add 10.0.3.1/30 dev inside
link set inside up
''')
    os.setns(net, os.CLONE_NEWNET)
    ip('''link set lo up
addr add 10.0.3.2/30 dev uplink0
link set uplink0 up
route add default via 10.0.3.1
''')
    return router


def slirp(user, router, ready, prefix=Path('/usr')):
    return [prefix / 'bin/slirp4netns', '--configure', '--disable-host-loopback', '--netns-type=path',
            f'--userns-path=/proc/self/fd/{user}', f'--ready-fd={ready}', f'/proc/self/fd/{router}', 'tap0']


def docker_gateway(user, net):
    """Build in a short-lived child; the supervisor stays in host namespaces."""
    deny = blocked()
    parent, child = socket.socketpair()
    with parent, child:
        pid = os.fork()
        if not pid:
            try:
                parent.close()
                os.setns(user, os.CLONE_NEWUSER)
                router = gateway(net, deny)
                socket.send_fds(child, [b'G'], [router])
                os._exit(0)
            except BaseException as exc:
                print(f'Docker gateway setup failed: {exc}', file=sys.stderr, flush=True)
                os._exit(1)
        child.close()
        if os.waitpid(pid, 0)[1]:
            raise RuntimeError('cannot start Docker gateway')
        return socket.recv_fds(parent, 1, 1, socket.MSG_CMSG_CLOEXEC)[1][0]


def pane():
    """Start slirp outside, then exec bwrap inside a fresh network only."""
    if not hasattr(os, 'unshare') or not hasattr(os, 'setns'):
        raise RuntimeError('Networked panes require Python 3.12+')
    deny = blocked()
    uid, gid = os.getuid(), os.getgid()
    lifetime = os.pidfd_open(os.getpid())
    parent, child = socket.socketpair()
    with parent, child:
        if not os.fork():
            try:
                parent.close()
                data, fds, _, _ = socket.recv_fds(child, 1, 2)
                if data != b'G':
                    os._exit(1)
                command = slirp(*fds, child.fileno()) + [f'--exit-fd={lifetime}']
                keep = {*fds, lifetime, child.fileno()}
                os.setsid()
                null = os.open('/dev/null', os.O_RDWR)
                for fd in range(3):
                    os.dup2(null, fd)
                for fd in map(int, os.listdir('/proc/self/fd')):
                    if fd >= 3:
                        try:
                            os.set_inheritable(fd, fd in keep)
                        except OSError:
                            pass  # the closed listdir descriptor
                os.execve(command[0], command, {'PATH': '/usr/bin'})
            finally:
                os._exit(1)
        child.close()
        os.close(lifetime)
        os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNET)
        Path('/proc/self/uid_map').write_text(f'0 {uid} 1')
        Path('/proc/self/setgroups').write_text('deny')
        Path('/proc/self/gid_map').write_text(f'0 {gid} 1')
        with open('/proc/self/ns/net', 'rb') as net, open('/proc/self/ns/user', 'rb') as user:
            router = gateway(net.fileno(), deny)
            socket.send_fds(parent, [b'G'], [user.fileno(), router])
            os.close(router)
        parent.settimeout(5)
        if parent.recv(1) != b'1':
            raise RuntimeError('cannot start slirp4netns; check installation and /dev/net/tun')
    # Bubblewrap creates its usual nested user namespace and drops all caps.
    return ['--share-net', '--uid', str(uid), '--gid', str(gid)]
