"""Final host-side checks and syscall filter for the Bubblewrap launcher."""
import ctypes as C
import errno
import os
from pathlib import Path
import subprocess
import sys


def check_scope(cpus=4, memory_bytes=8 << 30, tasks=512):
    # A user manager may accept a property even without controller delegation.
    group = next(line[3:] for line in Path('/proc/self/cgroup').read_text().splitlines()
                 if line.startswith('0::'))
    root = Path('/sys/fs/cgroup') / group.lstrip('/')
    check_limits(root, cpus, memory_bytes, tasks)


def check_limits(root, cpus, memory_bytes, tasks):
    quota, period = (root / 'cpu.max').read_text().split()
    limits = {'cpu.max': (quota, cpus * int(period)),
              'memory.max': ((root / 'memory.max').read_text().strip(), memory_bytes),
              'pids.max': ((root / 'pids.max').read_text().strip(), tasks)}
    for name, (value, maximum) in limits.items():
        if not value.isdecimal() or not 0 < int(value) <= maximum:
            raise ValueError(f'incomplete sandbox resource limits: {name}')


def filter_fd():
    # Let libseccomp handle the native ABI and reject foreign architectures.
    # Bubblewrap installs the filter after namespace/mount setup. Leave ordinary
    # threading, debugging, file I/O and JIT compilation available.
    lib = C.CDLL('libseccomp.so.2')
    lib.seccomp_init.restype = C.c_void_p
    ctx = C.c_void_p(lib.seccomp_init(C.c_uint32(0x7FFF0000)))  # SCMP_ACT_ALLOW
    if not ctx:
        raise RuntimeError('cannot initialize seccomp')
    deny = 0x00050000 | errno.EPERM  # SCMP_ACT_ERRNO
    for name in (b'keyctl', b'add_key', b'request_key', b'bpf', b'perf_event_open',
                 b'userfaultfd', b'kexec_load', b'kexec_file_load', b'init_module',
                 b'finit_module', b'delete_module', b'open_by_handle_at', b'lookup_dcookie'):
        nr = lib.seccomp_syscall_resolve_name(name)
        if nr < 0 or lib.seccomp_rule_add(ctx, deny, nr, 0) != 0:
            raise RuntimeError(f'cannot filter {name!r}')
    fd = os.memfd_create('sandbox-seccomp')
    if lib.seccomp_export_bpf(ctx, fd) != 0:
        raise RuntimeError('cannot export seccomp filter')
    os.lseek(fd, 0, os.SEEK_SET)
    os.set_inheritable(fd, True)
    return fd


if __name__ == '__main__':
    try:
        check_scope()
        # Do not expose a listener until both isolation prerequisites passed.
        fd = filter_fd()
        port = int(sys.argv[1])
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        try:
            from toolchains import grants
            mounts = grants(Path(sys.argv[3]), sys.argv[4])
        except (ImportError, OSError, ValueError) as exc:
            sys.exit(f'sandbox: cannot grant toolchain: {exc}')
        if port:
            from forward import start_host
            try:
                bridge = start_host(port)
            except OSError as exc:
                if exc.errno == errno.EADDRINUSE:
                    sys.exit(f'sandbox: host port 127.0.0.1:{port} is already in use; choose another --forward port')
                sys.exit(f'sandbox: cannot set up forwarding on 127.0.0.1:{port}: {exc}')
            mounts.extend(['--ro-bind', bridge, '/run/agent/forward'])
            print(f'sandbox: forwarding 127.0.0.1:{port} to this pane only', file=sys.stderr)
        if sys.argv[2] == 'internet':
            from egress import pane
            try:
                mounts.extend(pane())
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
                sys.exit(f'sandbox: cannot set up isolated internet access: {exc}')
        elif sys.argv[2] != 'none':
            sys.exit('sandbox: invalid egress policy')
        args = sys.argv[5:]
        end = args.index('--')
        os.execv('/usr/bin/bwrap', ['bwrap', '--seccomp', str(fd), *args[:end], *mounts,
                                   '--remount-ro', '/', *args[end:]])
    except (OSError, ValueError, RuntimeError, StopIteration) as exc:
        sys.exit(f'sandbox: cannot enforce systemd scope or seccomp policy: {exc}')
