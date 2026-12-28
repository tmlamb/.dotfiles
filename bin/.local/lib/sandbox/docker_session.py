"""Host-only lifecycle for a transient Docker engine and its required helpers.

The caller supplies trusted worker code, never a command from the checkout.
A service owns one engine, not one pane. Only systemd creates/removes the
runtime directory, including after SIGKILL. No persistent manager is needed.
"""
from contextlib import nullcontext
import hashlib
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import time


# The tmpfs is charged to the engine cgroup, alongside dockerd and containers.
# Budget about a quarter of RAM (rounded up, capped at 16 GiB) for images
# and volumes, with additional working memory. Neither ceiling reserves RAM.
_RAM = os.sysconf('SC_PHYS_PAGES') * os.sysconf('SC_PAGE_SIZE')
STORE_GIB = min(16, (_RAM + (4 << 30) - 1) // (4 << 30))
ENGINE_MEMORY_GIB = STORE_GIB + max(2, STORE_GIB // 2)
# All BuildKit workers, their thread pools and running services share one
# native cgroup. CPUQuota limits CPU time, not the number of worker threads.
ENGINE_TASKS = 1024
# Limit aggregate time, not affinity. No CPU is reserved for Docker.
ENGINE_CPUS = min(12, max(2, len(os.sched_getaffinity(0)) // 2))


def start_time(pid):
    # Field 22; the process name in parentheses can itself contain spaces or ')'.
    return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[19]


def start(session, owner, checkout, network, worker, *args):
    if not re.fullmatch('[a-f0-9]{32}', session) or network not in ('none', 'host'):
        raise ValueError('invalid Docker session or network')
    if owner <= 1 or Path(f'/proc/{owner}').stat().st_uid != os.getuid():
        raise ValueError('expected an owner process of this user')
    runtime = f'sandbox-docker.{session}'
    scope = hashlib.sha256(os.fsencode(Path(checkout).resolve(strict=True))).hexdigest()
    # Type=notify makes the caller wait until the entire group is ready.
    subprocess.run([
        '/usr/bin/systemd-run', '--user', '--quiet', '--collect', '--expand-environment=no',
        '--service-type=notify', '--unit', runtime + '.service',
        '-p', f'RuntimeDirectory={runtime}', '-p', 'RuntimeDirectoryMode=0700',
        '-p', 'KillMode=control-group', '-p', 'TimeoutStartSec=35s', '-p', 'TimeoutStopSec=3s',
        '-p', f'CPUQuota={100 * ENGINE_CPUS}%',
        '-p', f'MemoryMax={ENGINE_MEMORY_GIB}G',
        '-p', f'TasksMax={ENGINE_TASKS}',
        '-p', 'UMask=0077', '-p', 'Restart=no',
        '--', '/usr/bin/python3', '-ISB', str(Path(worker).resolve(strict=True)),
        '--serve', str(owner), start_time(owner), network, scope, *args,
    ], check=True)


class Session:
    def __init__(self, owner, expected_start, network, scope):
        # Verify delegated controllers inside the actual transient unit before
        # advertising readiness or creating an activation socket.
        from policy import check_scope
        check_scope(ENGINE_CPUS, ENGINE_MEMORY_GIB << 30, ENGINE_TASKS)
        self.poll = select.poll()
        self.owner = os.pidfd_open(int(owner))
        self.poll.register(self.owner, select.POLLIN)
        if start_time(owner) != expected_start:
            raise RuntimeError('Docker session owner changed during startup')
        self.children = {}
        self.network = network
        self.runtime = Path(os.environ['RUNTIME_DIRECTORY'])
        self.endpoint = self.runtime / f'{network}-{scope}'
        self.endpoint.mkdir(mode=0o700)
        self.check(0)

    def spawn(self, name, argv, log, *, stdin=subprocess.DEVNULL, pass_fds=(), stop_on_success=False):
        # Never give an engine an unbounded writable host log descriptor.
        with (open(log, 'xb') if log is not None else nullcontext(subprocess.DEVNULL)) as output:
            child = subprocess.Popen(argv, stdin=stdin, pass_fds=pass_fds, stdout=output,
                                     stderr=subprocess.STDOUT, env={'PATH': '/usr/bin'})
        self.watch(name, os.pidfd_open(child.pid), child, stop_on_success=stop_on_success)
        return child.pid

    def watch(self, name, fd, child=None, *, stop_on_success=False):
        """Take ownership of a required process's pidfd, including indirect helpers."""
        self.children[fd] = (name, child, stop_on_success)
        self.poll.register(fd, select.POLLIN)

    def check(self, milliseconds, *, wake=None):
        for fd, events in self.poll.poll(milliseconds):
            if fd == wake:
                if not events & select.POLLIN:
                    raise RuntimeError('Docker activation socket closed')
                continue
            if fd == self.owner:
                raise SystemExit(0)
            name, child, stop_on_success = self.children[fd]
            if stop_on_success and child is not None and child.wait() == 0:
                raise SystemExit(0)
            status = f' (exit {child.wait()})' if child is not None else ''
            raise RuntimeError(f'Docker session lost {name}{status}')

    def wait_for(self, predicate, seconds=5):
        deadline = time.monotonic() + seconds
        while not predicate():
            self.check(50)
            if time.monotonic() >= deadline:
                raise TimeoutError('Docker session startup timed out')
        self.check(0)

    def ready(self):
        self.check(0)
        address = os.environ['NOTIFY_SOCKET']
        if address.startswith('@'):
            address = '\0' + address[1:]
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notify:
            notify.sendto(b'READY=1', address)

    def await_client(self, listener):
        # Leave the first connection queued. Docker inherits the listening FD
        # and handles it directly, without a proxy or an always-running engine.
        (self.runtime / 'on-demand').touch()
        self.ready()
        self.poll.register(listener, select.POLLIN)
        try:
            self.check(None, wake=listener)
        finally:
            self.poll.unregister(listener)

    def serve(self):
        # Main-process exit revokes connections via systemd cgroup teardown.
        self.ready()
        self.check(None)
