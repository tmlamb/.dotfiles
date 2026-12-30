"""Only the launcher calls this. No user-supplied QEMU options or disk formats."""
from pathlib import Path
import subprocess as sp

UNIT = 'zipline-lab.service'


def launch(directory: Path, ports: Path | None = None):
    installing = ports is None
    properties = [
        'PrivateNetwork=yes', 'PrivatePIDs=yes', 'PrivateIPC=yes', 'PrivateTmp=yes', 'PrivateDevices=yes',
        'BindPaths=/dev/kvm', 'ProtectHome=yes', 'ProtectProc=invisible',
        'ProtectSystem=strict', 'NoNewPrivileges=yes', 'RestrictSUIDSGID=yes',
        'RestrictNamespaces=yes', 'LockPersonality=yes', 'ProtectKernelTunables=yes',
        'InaccessiblePaths=/run /var -/mnt -/media -/srv -/opt',
        'RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_INET AF_INET6', 'UMask=0077', 'LimitCORE=0',
        'MemoryMax=8G' if installing else 'MemoryMax=22G', 'MemorySwapMax=0',
        'CPUQuota=800%', 'TasksMax=128', 'TimeoutStopSec=30',
        f'BindReadOnlyPaths={directory}/boot:/tmp/boot', f'BindPaths={directory}/disk:/tmp/disk',
    ]
    args = ['systemd-run', '--user', '--quiet', '--collect', '--expand-environment=no', '--unit', UNIT]
    # Slirp requires IP sockets even for a Unix host forward. Fail closed if
    # systemd could not create the private network namespace.
    qemu = ['/usr/bin/env', '-i', 'PATH=/usr/bin', 'HOME=/tmp', '/usr/bin/bash', '-c',
            'net=$(readlink /proc/self/ns/net) && [[ -n $net && $net != "$1" && '
            '$(echo /sys/class/net/*) == /sys/class/net/lo && ! -e /run/user && ! -e /home/tom ]] '
            '|| exit 1; shift; exec "$@"',
            'lab', str(Path('/proc/self/ns/net').readlink()), '/usr/bin/qemu-system-x86_64',
            '-no-user-config', '-nodefaults', '-machine', 'q35,accel=kvm', '-cpu', 'host',
            '-smp', '8', '-m', '6144' if installing else '20480', '-display', 'none',
            '-monitor', 'none', '-no-reboot', '-kernel', '/tmp/boot/kernel',
            '-sandbox', 'on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny',
            '-drive', 'file=/tmp/disk,format=raw,if=virtio,discard=unmap']
    if installing:
        properties += ['RuntimeMaxSec=600', 'LimitFSIZE=96G']
        args += ['--wait', '--pipe']
        qemu += ['-nic', 'none', '-serial', 'stdio', '-initrd', '/tmp/boot/install.cpio',
                 '-append', 'console=ttyS0 quiet panic=1',
                 '-drive', 'file=/tmp/boot/seed,format=raw,readonly=on,if=virtio']
    else:
        properties.append(f'BindPaths={ports}:/tmp/ports')
        qemu += ['-serial', 'null', '-append', 'root=/dev/vda rootfstype=ext4 rw quiet panic=1',
                 '-netdev', 'user,id=n,ipv6=off,restrict=on,hostfwd=unix:/tmp/ports/ssh-:22',
                 '-device', 'virtio-net-pci,netdev=n,romfile=']
    for prop in properties:
        args.extend(['-p', prop])
    if not installing:
        sp.run(args + qemu, check=True)
        return
    with (directory / 'install.log').open('wb') as log:
        sp.run(args + qemu, stdin=sp.DEVNULL, stdout=log, stderr=sp.STDOUT, check=True)
    with (directory / 'install.log').open('rb') as log:
        if not any(line.rstrip() == b'ZIPLINE_LAB_PROVISIONED' for line in log):
            raise RuntimeError('Arch provisioning failed')
