"""Disposable engine backend. Only for tests/docker-guest.sh fixtures."""
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
from docker_session import Session, start


def share_command(prefix, checkout, channel, *extra):
    # Only the fixture input is shared. No vhost-user socket in the workspace.
    return [
        'bwrap', '--unshare-all', '--die-with-parent', '--new-session', '--clearenv',
        '--uid', '0', '--gid', '0', '--cap-add', 'CAP_SYS_CHROOT', '--cap-add', 'CAP_SETPCAP',
        '--proc', '/proc', '--dev', '/dev', '--ro-bind', '/usr', '/usr',
        '--symlink', 'usr/lib', '/lib64', '--symlink', 'usr/lib', '/lib',
        '--ro-bind', prefix / 'lib/virtiofsd', '/virtiofsd', '--bind', channel, '/channel',
        '--ro-bind', checkout / 'mocks', '/input', *extra, '--chdir', '/', '--',
        '/usr/bin/bash', '-ec', '''
            mounts=$(/usr/bin/findmnt -Rrn -o TARGET -M /input)
            [[ $mounts == /input ]] || exit 42
            exec /virtiofsd "$@"
        ''', 'share', '--shared-dir', '/input', '--socket-path', '/channel/fs',
        '--sandbox', 'chroot', '--readonly', '--cache', 'never', '--inode-file-handles=never',
        '--rlimit-nofile', '0', '--modcaps=-chown:-dac_override:-fowner:-fsetid:-setgid:-setuid:-mknod:-setfcap',
    ]


def launch_kvm(vm, work, checkout, prefix, kernel):
    mark = checkout.name
    channel = vm.runtime / 'channel'
    channel.mkdir()
    ports = vm.runtime / 'ports'
    ports.mkdir()
    (work / f'ports-{mark}').symlink_to(ports)
    # Inject an unexpected mount to verify rejection before serving.
    bad = share_command(prefix, checkout, channel, '--tmpfs', '/input/wiremock')
    assert subprocess.run(bad, env={'PATH': '/usr/bin'}, timeout=3).returncode == 42
    assert not (channel / 'fs').exists()
    vm.spawn('virtiofsd', share_command(prefix, checkout, channel), work / f'{mark}-share.log')
    vm.wait_for((channel / 'fs').is_socket)
    mounts, devices = [], []
    if vm.network == 'host':
        egress = vm.runtime / 'egress.sock'
        vm.spawn('passt', [prefix / 'bin/passt', '-f', '-q', '-4', '--no-map-gw',
                           '-a', '10.0.3.15/24', '-g', '10.0.3.2', '--dns-forward', '10.0.3.3',
                           '--no-dhcp', '-t', 'none', '-u', 'none', '-s', egress], work / f'{mark}-passt.log')
        vm.wait_for(egress.is_socket)
        mounts = ['--ro-bind', egress, '/egress.sock']
        devices = ['-netdev', 'stream,id=wan,server=off,addr.type=unix,addr.path=/egress.sock',
                   '-device', 'virtio-net-pci,netdev=wan,mac=52:54:00:12:34:57,romfile=']

    vm.spawn('QEMU', [
        'bwrap', '--unshare-all', '--die-with-parent', '--new-session', '--clearenv',
        '--ro-bind', '/usr', '/usr', '--symlink', 'usr/lib', '/lib64', '--symlink', 'usr/lib', '/lib',
        '--ro-bind', prefix, '/opt/tools', '--setenv', 'LD_LIBRARY_PATH', '/opt/tools/lib',
        '--dev', '/dev', '--dev-bind', '/dev/kvm', '/dev/kvm', '--proc', '/proc', '--tmpfs', '/tmp',
        '--ro-bind', work / 'guest.cpio', '/guest.cpio', '--bind', vm.endpoint, '/endpoint',
        '--ro-bind', channel / 'fs', '/vhost.sock', '--bind', ports, '/ports', *mounts,
        '--chdir', '/', '--', '/opt/tools/bin/qemu-system-x86_64', '-L', '/opt/tools/share/qemu',
        '-nodefaults', '-no-user-config', '-display', 'none', '-serial', 'stdio', '-monitor', 'none', '-no-reboot',
        '-object', 'memory-backend-memfd,id=ram,size=1536M,share=on',
        '-machine', 'q35,accel=kvm,memory-backend=ram', '-cpu', 'host', '-smp', '2', '-m', '1536',
        '-kernel', kernel, '-chardev', 'socket,id=fs,path=/vhost.sock',
        '-device', 'vhost-user-fs-pci,chardev=fs,tag=fixtures', '-initrd', '/guest.cpio',
        '-append', f'console=ttyS0 quiet panic=1 share={checkout}/mocks egress={vm.network}',
        '-netdev', 'user,id=control,restrict=on,ipv6=off,hostfwd=unix:/endpoint/engine.sock-10.0.2.15:2375,'
                   'hostfwd=unix:/ports/app.sock-10.0.2.15:3000',
        '-device', 'virtio-net-pci,netdev=control,romfile=', *devices,
    ], work / f'{mark}.log')


def launch(vm, work, checkout, prefix, backend, **native_options):
    mark = checkout.name
    if backend == Path('native'):
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import native_engine
        native_engine.launch(vm, work, checkout, prefix, **native_options)
    else:
        launch_kvm(vm, work, checkout, prefix, backend)
    os.chdir(vm.endpoint)  # stay within the Unix socket address limit

    def ping():
        result = subprocess.run(['curl', '-qfs', '--noproxy', '*', '--max-time', '1', '--max-filesize', '32',
                                 '--unix-socket', 'engine.sock', 'http://localhost/_ping'],
                                stdout=subprocess.PIPE, env={'PATH': '/usr/bin'})
        return result.returncode == 0 and result.stdout == b'OK'

    vm.wait_for(ping, 20)
    cgroup = Path('/proc/self/cgroup').read_text().strip().split(':', 2)[2]
    scope = Path('/sys/fs/cgroup' + cgroup)
    (work / f'{mark}.scope').write_text(str(scope) + '\n')
    vm.serve()


if __name__ == '__main__':
    if sys.argv[1] == '--serve':
        options = {}
        if sys.argv[-1] == 'native':
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            from native_engine import LIVE_FIXTURE
            options['grants'] = LIVE_FIXTURE
        launch(Session(*sys.argv[2:6]), *map(Path, sys.argv[6:]), **options)
    else:
        session, owner, checkout, network, prefix, backend = sys.argv[1:]
        start(session, int(owner), checkout, network, __file__, os.getcwd(), checkout, prefix, backend,
              native=backend == 'native')
