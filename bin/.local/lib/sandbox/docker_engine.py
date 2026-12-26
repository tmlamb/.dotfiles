"""Socket-activated rootless Docker for a transient workspace service."""
import json
import os
import socket
from contextlib import contextmanager
from pathlib import Path

from docker_inputs import project_fds
from docker_session import STORE_GIB
from egress import docker_gateway, slirp


# These capabilities are local to mapped namespaces. Never add them to
# ordinary workspace panes. runc needs ptrace to start mapped UID 1001.
CAPS = ('SYS_ADMIN', 'SYS_CHROOT', 'NET_ADMIN', 'NET_RAW', 'SETPCAP', 'CHOWN',
        'DAC_OVERRIDE', 'FOWNER', 'FSETID', 'SETGID', 'SETUID', 'KILL', 'MKNOD',
        'SETFCAP', 'AUDIT_WRITE', 'NET_BIND_SERVICE', 'SYS_PTRACE')

INIT = r'''
[[ $EUID == 0 && ! -e /var/run/docker.sock && ! -e /dev/kvm ]]
for map in uid_map gid_map; do
    awk '$1 == 0 && $2 == 0 && $3 == 1 {mapped=1} $1 == 1 && $2 == 1 && $3 == 65536 {range=1}
         END {exit !(mapped && range)}' "/proc/self/$map"
done
network=$1 activate=$2
shift 2
if (( $# > 1 )); then
    # The only child mount allowed under the live checkout is its gitfile.
    [[ $2 == "$1/.git" && -f $2 && ! -L $2 ]]
    [[ $(findmnt -rn -o VFS-OPTIONS -M "$1") == rw,* ]]
    [[ $(findmnt -Rrn -o ID -M "$1" | wc -l) == 2 ]]
    shift
fi
for path; do
    [[ ! -L $path && $(findmnt -Rrn -o ID -M "$path") =~ ^[0-9]+$ ]]
    # Linux must lock each inherited read-only mount across the user namespace.
    if mount -o remount,bind,rw "$path" 2>/tmp/remount-error; then
        echo 'metadata mount is not locked read-only' >&2
        exit 1
    fi
    [[ $(findmnt -rn -o VFS-OPTIONS -M "$path") == ro,* ]]
done
ip link set lo up
: >/etc/resolv.conf
if [[ $network == host ]]; then
    echo 'nameserver 10.0.2.3' >/etc/resolv.conf
else
    [[ -z $(ip route show default) ]]
fi
printf '127.0.0.1 localhost\n' >/etc/hosts
printf 'root:x:0:0:root:/root:/bin/sh\n' >/etc/passwd
printf 'root:x:0:\n' >/etc/group
printf '{"features":{"containerd-snapshotter":false}}\n' >/etc/daemon.json
[[ ! -e /endpoint && ! -e /ports && ! -e /run/user ]]
for path in /sys/* /sys/fs/*; do
    [[ $path == /sys/fs || $path == /sys/fs/cgroup ]] && continue
    mount -t tmpfs -o ro,nosuid,nodev,noexec tmpfs "$path"
done
[[ -e /sys/fs/cgroup/cgroup.controllers && ! -e /sys/devices/system && ! -e /sys/kernel/uevent_seqnum ]]
exec /usr/bin/python3 -ISB -c "$activate" "$network"
'''

# Bind pinned sources only. The single read-only mount is used by the
# isolated live-edit comparison; real worktrees always have Git overlays.
BIND = r'''
import json, os, socket, sys
channel = socket.socket(fileno=0)
targets = json.loads(sys.argv[1])
data, fds, flags, _ = socket.recv_fds(channel, 1, len(targets))
if data != b'D' or flags & socket.MSG_CTRUNC or not targets or len(fds) != len(targets):
    raise RuntimeError('unexpected Docker project descriptors')
args = []
for i, (fd, target) in enumerate(zip(fds, targets)):
    os.set_inheritable(fd, True)
    option = '--bind-fd' if i == 0 and len(targets) > 1 else '--ro-bind-fd'
    args.extend([option, str(fd), target])
os.execv('/usr/bin/bwrap', ['bwrap', *args, *sys.argv[2:]])
'''

# Receive only pre-bound Unix listeners, then close the bootstrap channel
# before starting Docker. Neither listener is a workstation TCP socket.
HANDSHAKE = r'''
import http.client, json, os, socket, subprocess, sys
# Docker 29 requires RootlessKit's API. Do not accept a host port driver
# or an additional network backend, even for Networked sessions.
api = http.client.HTTPConnection('localhost', timeout=2)
api.sock = socket.socket(socket.AF_UNIX)
api.sock.settimeout(2)
api.sock.connect('/run/rootlesskit/api.sock')
api.request('GET', '/v1/info')
response = api.getresponse()
info = json.loads(response.read(16384))
api.close()
if response.status != 200 or info.get('portDriver') is not None or info['networkDriver']['driver'] != 'none':
    raise RuntimeError('unexpected RootlessKit network authority')
with socket.socket(fileno=0) as channel:
    data, fds, flags, _ = socket.recv_fds(channel, 1, count, socket.MSG_CMSG_CLOEXEC)
    if data != b'F' or flags & socket.MSG_CTRUNC or len(fds) != count:
        raise RuntimeError('unexpected Docker listeners')
    if sys.argv[1] == 'host':
        with open('/proc/self/ns/user', 'rb') as user, open('/proc/self/ns/net', 'rb') as net:
            socket.send_fds(channel, [b'N'], [user.fileno(), net.fileno()])
        if channel.recv(1) != b'1':
            raise RuntimeError('network setup failed')
engine = fds[0]
required = set()
'''

# The optional bridge accepts only from a private host-side Unix socket.
# Losing the bridge revokes forwards without destroying the Docker store.
BRIDGE = r'''
bridge = subprocess.Popen(['/usr/bin/python3', '-ISB', '/forward.py', '--docker'], stdin=fds[1])
os.close(fds[1])
'''

DAEMON = r'''
daemon = os.fork()
if not daemon:
    os.dup2(engine, 3)
    os.set_inheritable(3, True)
    os.environ.update(LISTEN_PID=str(os.getpid()), LISTEN_FDS='1')
    os.execv('/usr/bin/dockerd', ['dockerd', '--rootless', '--host=fd://', '--data-root=/var/lib/docker',
                                '--config-file=/etc/daemon.json', '--storage-driver=overlay2'])
os.close(engine)
required.add(daemon)
while True:
    pid, status = os.wait()
    if pid in required:
        raise SystemExit(f'required engine process exited: {status}')
'''


@contextmanager
def listener(directory, name):
    # Bind through a short path even with long checkout digests.
    with socket.socket(socket.AF_UNIX) as sock:
        fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            sock.bind(f'/proc/self/fd/{fd}/{name}')
            sock.listen(64)
        finally:
            os.close(fd)
        yield sock.fileno()


@contextmanager
def channel(engine, sources, *extra):
    sender, receiver = socket.socketpair()
    with receiver, sender:
        socket.send_fds(sender, [b'D'], sources)
        socket.send_fds(sender, [b'F'], [engine, *extra])
        yield receiver, sender


def attach_network(session, channel, prefix, log):
    # The trusted bootstrap supplies pinned namespace descriptors before
    # Docker starts. slirp owns the TAP, not the engine or workspace.
    channel.settimeout(5)
    data, fds, flags, _ = socket.recv_fds(channel, 1, 2, socket.MSG_CMSG_CLOEXEC)
    try:
        if data != b'N' or flags & socket.MSG_CTRUNC or len(fds) != 2:
            raise RuntimeError('missing engine network namespaces')
        user, net = fds
        router = docker_gateway(user, net)
        fds.append(router)
        session.spawn('slirp4netns', [
            '/usr/bin/env', f'LD_LIBRARY_PATH={prefix}/lib', *slirp(user, router, 0, prefix),
        ], log, stdin=channel, pass_fds=(user, router))
    finally:
        for fd in fds:
            os.close(fd)


def bootstrap(session, prefix, targets, channels, *, extra=(), storage=None, log=None,
              network_log=None, activate='count = 2\n' + HANDSHAKE + BRIDGE + DAEMON):
    if storage is None:
        storage = ['--size', str(STORE_GIB << 30), '--tmpfs', '/var/lib/docker']
    kit = session.runtime / 'kit'
    kit.mkdir()
    networked = session.network == 'host'
    isolation = []
    if networked:
        isolation = ['--ro-bind', Path('/etc/ssl/certs/ca-certificates.crt').resolve(),
                     '/etc/ssl/certs/ca-certificates.crt']
    command = [
        '/usr/bin/env', f'LD_LIBRARY_PATH={prefix}/lib', 'GOMAXPROCS=2',
        prefix / 'bin/rootlesskit', '--state-dir', kit, '--port-driver=none', '--net=none', '--',
        '/usr/bin/python3', '-ISB', '-c', BIND, json.dumps(list(map(str, targets))),
        '--unshare-pid', '--unshare-ipc', '--unshare-uts', '--unshare-cgroup',
        '--die-with-parent', '--new-session', '--clearenv', '--cap-drop', 'ALL',
        *(arg for name in CAPS for arg in ('--cap-add', 'CAP_' + name)),
        '--ro-bind', '/usr', '/usr', '--symlink', 'usr/bin', '/bin', '--symlink', 'usr/bin', '/sbin',
        '--symlink', 'usr/lib', '/lib', '--symlink', 'usr/lib', '/lib64',
        '--ro-bind', '/etc/protocols', '/etc/protocols', '--ro-bind', '/etc/services', '/etc/services',
        '--tmpfs', '/tmp', '--tmpfs', '/run', '--tmpfs', '/var', '--dir', '/var/tmp', '--tmpfs', '/root',
        *storage, '--proc', '/proc', '--dev', '/dev', '--ro-bind', '/sys', '/sys',
        *isolation,
        '--ro-bind', kit / 'api.sock', '/run/rootlesskit/api.sock',
        *extra,
        '--setenv', 'ROOTLESSKIT_STATE_DIR', '/run/rootlesskit', '--setenv', 'XDG_RUNTIME_DIR', '/run',
        '--setenv', 'HOME', '/root', '--setenv', 'PATH', '/usr/bin', '--setenv', 'GOMAXPROCS', '2',
        '--chdir', '/root', '--',
        '/bin/bash', '-ec', '''
            for map in uid_map gid_map; do
                awk '$1 == 0 && $2 != 0 && $3 == 1 {mapped=1} $1 == 1 && $3 >= 65536 {range=1}
                     END {exit !(mapped && range)}' "/proc/self/$map"
            done
            exec "$@"
        ''', 'parent', '/usr/bin/unshare', '--map-users=0:0:1', '--map-users=1:1:65536',
        '--map-groups=0:0:1', '--map-groups=1:1:65536', '--mount', '--net', '--pid',
        '--fork', '--mount-proc', '--ipc', '--uts', '--cgroup',
        '/usr/bin/setpriv', '--bounding-set=-all,' + ','.join('+' + c.lower() for c in CAPS),
        '/bin/bash', '-euo', 'pipefail', '-c', INIT, 'engine', session.network, activate, *targets,
    ]
    receiver, sender = channels
    session.spawn('RootlessKit', command, log, stdin=receiver)
    if networked:
        attach_network(session, sender, prefix, network_log)


def launch(session, checkout, expected, prefix=Path('/usr')):
    with listener(session.endpoint, 'engine.sock') as engine:
        session.await_client(engine)
        # Revalidate the live mounts at first use, not just shell startup.
        with project_fds(checkout, expected) as (targets, sources):
            with listener(session.endpoint, 'forward.sock') as bridge, channel(engine, sources, bridge) as channels:
                bootstrap(session, prefix, targets, channels,
                          extra=['--ro-bind', Path(__file__).with_name('forward.py'), '/forward.py'])
    os.chdir(session.endpoint)

    def ping():
        import http.client
        client = http.client.HTTPConnection('localhost', timeout=1)
        try:
            client.sock = socket.socket(socket.AF_UNIX)
            client.sock.settimeout(1)
            client.sock.connect('engine.sock')
            client.request('GET', '/_ping')
            response = client.getresponse()
            return response.status == 200 and response.read(3) == b'OK'
        except (OSError, http.client.HTTPException):
            return False
        finally:
            client.close()

    session.wait_for(ping, 20)
