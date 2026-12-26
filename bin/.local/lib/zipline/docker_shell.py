"""Host-only lease acquisition and socket-activated Docker service for Zipline."""
import os
from pathlib import Path
import pwd
import subprocess
import sys

lib = Path(__file__).resolve().parent
sys.path.insert(0, str(lib))
from docker import acquire, bind_lifetime
from docker_engine import launch
from docker_session import Session


def serve(arguments):
    owner, started, network, digest, server, sid, checkout, device, inode = arguments
    session = Session(owner, started, network, digest)
    bind_lifetime(session, server, sid)
    launch(session, Path(checkout), (int(device), int(inode)))
    session.check(None)


def preflight(network):
    tools = ['bwrap', 'getsubids', 'newuidmap', 'newgidmap', 'dockerd', 'docker', 'ip', 'iptables',
             'unshare', 'setpriv', 'containerd', 'runc']
    required = [Path('/usr/bin') / name for name in tools + ['rootlesskit']]
    if network == 'host':
        required.extend([Path('/usr/bin/slirp4netns'), Path('/usr/bin/nft')])
    missing = [str(path) for path in required if not os.access(path, os.X_OK)]
    if missing:
        raise ValueError('missing optional Docker tools: ' + ', '.join(missing) + '; see Ansible tag sandbox_docker')
    user = pwd.getpwuid(os.getuid()).pw_name
    for flags, kind in (([], 'UID'), (['-g'], 'GID')):
        ids = subprocess.run(['/usr/bin/getsubids', *flags, user], capture_output=True, text=True, timeout=3)
        if ids.returncode or not any(int(line.split()[-1]) >= 65536 for line in ids.stdout.splitlines() if line.strip()):
            raise ValueError(f'rootless Docker requires 65536 subordinate {kind}s')
    if network == 'host':
        try:
            os.close(os.open('/dev/net/tun', os.O_RDWR))
        except OSError as error:
            raise ValueError('Networked Docker requires working TUN; check running kernel modules') from error


def lease(scope):
    pane = os.environ['TMUX_PANE']
    server = subprocess.check_output(['/usr/bin/tmux', 'display-message', '-pt', pane, '#{socket_path}'],
                                     text=True, timeout=3).rstrip('\n')
    return acquire(server, pane, scope, __file__, preflight=preflight)


if __name__ == '__main__':
    if sys.argv[1:2] == ['--serve']:
        serve(sys.argv[2:])
    elif len(sys.argv) == 3 and sys.argv[1] == '--lease':
        try:
            print(lease(sys.argv[2]))
        except (KeyError, OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            sys.exit(f'Zipline: Docker unavailable; continuing without it: {error}')
    else:
        sys.exit('Docker is now available in regular Zipline worktree shells. Reload tmux with prefix r.')
