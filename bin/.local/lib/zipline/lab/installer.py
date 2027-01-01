"""Run the one-shot Arch installer. Only the blank disk and seed are exposed."""
from pathlib import Path
import subprocess as sp


def provision(directory: Path):
    properties = [
        'PrivateNetwork=yes', 'PrivatePIDs=yes', 'PrivateIPC=yes', 'PrivateTmp=yes', 'PrivateDevices=yes',
        'BindPaths=/dev/kvm', 'ProtectHome=yes', 'ProtectProc=invisible',
        'ProtectSystem=strict', 'NoNewPrivileges=yes', 'RestrictSUIDSGID=yes',
        'RestrictNamespaces=yes', 'LockPersonality=yes', 'ProtectKernelTunables=yes',
        'InaccessiblePaths=/run /var -/mnt -/media -/srv -/opt',
        'RestrictAddressFamilies=AF_UNIX AF_NETLINK', 'UMask=0077', 'LimitCORE=0',
        'MemoryMax=8G', 'MemorySwapMax=0', 'RuntimeMaxSec=600', 'LimitFSIZE=96G',
        'CPUQuota=800%', 'TasksMax=128', 'TimeoutStopSec=30',
        f'BindReadOnlyPaths={directory}/boot:/tmp/boot', f'BindPaths={directory}/disk:/tmp/disk',
    ]
    args = ['systemd-run', '--user', '--quiet', '--collect', '--expand-environment=no',
            '--unit=zipline-lab-template-install.service', '--wait', '--pipe']
    for prop in properties:
        args.extend(['-p', prop])
    # Fail closed if systemd could not create the private network namespace.
    args += ['/usr/bin/env', '-i', 'PATH=/usr/bin', 'HOME=/tmp', '/usr/bin/bash', '-c',
             'net=$(readlink /proc/self/ns/net) && [[ -n $net && $net != "$1" && '
             '$(echo /sys/class/net/*) == /sys/class/net/lo && ! -e /run/user && ! -e /home/tom ]] '
             '|| exit 1; shift; exec "$@"',
             'lab', str(Path('/proc/self/ns/net').readlink()), '/usr/bin/qemu-system-x86_64',
             '-no-user-config', '-nodefaults', '-machine', 'q35,accel=kvm', '-cpu', 'host',
             '-smp', '8', '-m', '6144', '-display', 'none', '-monitor', 'none', '-no-reboot',
             '-sandbox', 'on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny',
             '-nic', 'none', '-serial', 'stdio', '-kernel', '/tmp/boot/kernel',
             '-initrd', '/tmp/boot/install.cpio', '-append', 'console=ttyS0 quiet panic=1',
             '-drive', 'file=/tmp/disk,format=raw,if=virtio,discard=unmap',
             '-drive', 'file=/tmp/boot/seed,format=raw,readonly=on,if=virtio']
    with (directory / 'install.log').open('wb') as log:
        sp.run(args, stdin=sp.DEVNULL, stdout=log, stderr=sp.STDOUT, check=True)
    with (directory / 'install.log').open('rb') as log:
        if not any(line.rstrip() == b'ZIPLINE_LAB_PROVISIONED' for line in log):
            raise RuntimeError('Arch provisioning failed')
