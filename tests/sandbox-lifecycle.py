"""Failure injection in disposable launchers, never the installed policy or user manager."""
import concurrent.futures
import ctypes
import hashlib
import os
from pathlib import Path
import runpy
import shutil
import socket
import subprocess as sp
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / 'bin/.local'
HELPERS = BIN / 'lib/sandbox'


def inject(helpers, runtime, fault):
    # Called only from the fixture's policy.py, already inside a real user scope.
    # Keep all temporary forwarding sockets out of the user's runtime directory.
    os.environ['XDG_RUNTIME_DIR'] = runtime
    read = Path.read_text
    load = ctypes.CDLL

    def controller(path, *args, **kwargs):
        if path.is_relative_to('/sys/fs/cgroup') and path.name == fault:
            return 'max 100000' if fault == 'cpu.max' else 'max'
        if fault == 'missing' and path.name == 'pids.max':
            raise FileNotFoundError('missing pids.max')
        return read(path, *args, **kwargs)

    def library(name):
        if name == 'libseccomp.so.2' and fault == 'no-library':
            raise OSError('missing libseccomp.so.2')
        lib = load(name)
        if name == 'libseccomp.so.2' and fault == 'unknown-syscall':
            lib.seccomp_syscall_resolve_name = lambda _: -1
        return lib

    def no_exec(*_):
        raise FileNotFoundError('missing bwrap executable')

    Path.read_text = controller
    ctypes.CDLL = library
    if fault == 'exec':
        os.execv = no_exec
    runpy.run_path(helpers + '/policy.py', run_name='__main__')


def free_port():
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        return listener.getsockname()[1]


def eventually(test, message, seconds=5):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if test():
            return
        time.sleep(.03)
    raise AssertionError(message)


class Lifecycle(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='life.', dir=Path.home())
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.runtime = root / 'run'
        self.runtime.mkdir()
        self.repo = root / 'repo'
        sp.run(['git', 'init', '-q', self.repo], check=True)
        key = hashlib.sha256(bytes(self.repo)).hexdigest()
        self.state = Path.home() / '.local/state/sandbox/projects' / key
        self.assertFalse(os.path.lexists(self.state))
        self.addCleanup(lambda: shutil.rmtree(self.state) if self.state.exists() else None)
        self.launch = [BIN / 'scripts/sandbox', '--repo', self.repo]

    def copy_launcher(self):
        root = self.repo.parent / 'bin'
        launcher = root / 'scripts/sandbox'
        launcher.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(BIN / 'scripts/sandbox', launcher)
        lib = root / 'lib/sandbox'
        lib.mkdir(parents=True, exist_ok=True)
        for file in ('workspace.lua', 'workspace.zsh', 'forward.py', 'policy.py', 'toolchains.py'):
            shutil.copy(HELPERS / file, lib)
        return launcher

    def fixture(self, fault):
        launcher = self.copy_launcher()
        (launcher.parents[1] / 'lib/sandbox/policy.py').write_text(
            f"import runpy\nrunpy.run_path({str(Path(__file__).resolve())!r})['inject']"
            f"({str(HELPERS)!r}, {str(self.runtime)!r}, {fault!r})\n")
        return [launcher, '--repo', self.repo, '--workspace', '--forward', str(free_port())]

    def reject(self, launch, reason):
        result = sp.run([*launch, 'touch', 'ran'], capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.repo / 'ran').exists())
        self.assertIn(reason, result.stderr)
        return result.stderr

    def test_policy_failures(self):
        for fault, reason in [('missing', 'missing pids.max'), ('no-library', 'missing libseccomp.so.2'),
                              ('unknown-syscall', 'cannot filter'), ('exec', 'missing bwrap executable'),
                              *((key, 'resource limits: ' + key) for key in ('cpu.max', 'memory.max', 'pids.max'))]:
            with self.subTest(fault=fault):
                launch = self.fixture(fault)
                error = self.reject(launch, reason)
                self.assertIn('cannot enforce systemd scope or seccomp policy', error)
                # Even failed setup must not briefly open a port before policy checks.
                self.assertEqual('sandbox: forwarding' in error, fault == 'exec')
                eventually(lambda: not any(self.runtime.iterdir()), 'abandoned forwarding socket')
                with socket.socket() as listener:
                    listener.bind(('127.0.0.1', int(launch[-1])))

    def test_resource_boundaries(self):
        # Tighten only the disposable launcher. Cross memory.high to exercise
        # reclaim without requesting an OOM kill at memory.max.
        launcher = self.copy_launcher()
        source = launcher.read_text()
        defaults = '-p CPUQuota=400% -p MemoryMax=8G -p TasksMax=512'
        self.assertEqual(source.count(defaults), 1)
        launcher.write_text(source.replace(defaults,
            '-p CPUQuota=25% -p MemoryHigh=24M -p MemoryMax=96M -p TasksMax=12'))
        child = self.start([launcher, '--repo', self.repo, 'python3', '-ISB', '-c', '''
import os, signal, time
from pathlib import Path
signal.alarm(20)
def checkpoint(name):
    Path(name).touch()
    while not Path(name + '.continue').exists():
        time.sleep(.02)

checkpoint('ready')
end = time.process_time() + .2
while time.process_time() < end:
    pass
children = []
try:
    for _ in range(12):
        try:
            pid = os.fork()
        except BlockingIOError:
            assert children
            break
        if not pid:
            time.sleep(10)
            os._exit(0)
        children.append(pid)
    else:
        raise AssertionError('task limit not enforced')
finally:
    for pid in children:
        os.kill(pid, signal.SIGTERM)
        os.waitpid(pid, 0)

pages = bytearray(40 * 1024**2)
checkpoint('done')
'''])
        def wait_for(name):
            marker = self.repo / name
            eventually(lambda: marker.exists() or child.poll() is not None,
                       f'workload stalled before {name}', seconds=15)
            self.assertTrue(marker.exists(), f'workload exited before {name}: {child.returncode}')

        wait_for('ready')
        groups = Path(f'/proc/{child.pid}/cgroup').read_text().splitlines()
        group = next(line[4:] for line in groups if line.startswith('0::/'))
        scope = Path('/sys/fs/cgroup') / group
        self.assertTrue(scope.name.endswith('.scope'))
        quota, period = map(int, (scope / 'cpu.max').read_text().split())
        self.assertEqual(quota * 4, period)
        for name, limit in [('memory.high', 24 << 20), ('memory.max', 96 << 20), ('pids.max', 12)]:
            self.assertEqual(int((scope / name).read_text()), limit)

        def events():
            counters = {}
            for file in ('cpu.stat', 'pids.events', 'memory.events'):
                for line in (scope / file).read_text().splitlines():
                    key, value = line.split()
                    counters[file, key] = int(value)
            return counters

        before = events()
        (self.repo / 'ready.continue').touch()
        wait_for('done')
        after = events()
        for event in [('cpu.stat', 'nr_throttled'), ('pids.events', 'max'), ('memory.events', 'high')]:
            self.assertGreater(after[event], before[event], event)
        self.assertEqual(after['memory.events', 'oom'], 0)
        (self.repo / 'done.continue').touch()
        self.assertEqual(child.wait(timeout=5), 0)
        eventually(lambda: not scope.exists(), 'resource scope not removed')

    def test_missing_policy_helper(self):
        launch = self.fixture('none')
        (launch[0].parents[1] / 'lib/sandbox/policy.py').unlink()
        error = self.reject(launch, 'missing policy.py; reinstall the bin Stow package')
        self.assertNotIn('sandbox: forwarding', error)
        self.assertFalse(any(self.runtime.iterdir()))

    def test_concurrent_initialization(self):
        def start(index):
            result = sp.run([*self.launch, 'touch', f'/home/agent/ready-{index}'],
                            timeout=15, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            list(pool.map(start, range(6)))
        self.assertEqual(len(list((self.state / 'home').glob('ready-*'))), 6)
        self.assertEqual((self.state / 'repository').read_text(), str(self.repo) + '\n')
        self.assertFalse(list(self.state.glob('.repository.*')))

    def test_corrupt_state(self):
        sp.run([*self.launch, 'true'], timeout=10, check=True)
        marker = self.state / 'repository'
        marker.write_text(str(self.repo)[:-1] + 'X\n')
        self.reject(self.launch, 'state marker does not match grants')
        marker.unlink()
        marker.symlink_to(self.repo / '.git/HEAD')
        self.reject(self.launch, 'unsafe state marker')
        marker.unlink()
        os.mkfifo(marker)
        self.reject(self.launch, 'unsafe state marker')
        marker.unlink()
        (self.state / 'home').chmod(0o755)
        self.reject(self.launch, 'expected private mode 0700')

    def start(self, args, **kwargs):
        child = sp.Popen(args, stdin=sp.DEVNULL, **kwargs)
        def stop():
            if child.poll() is None:
                child.kill()
            child.wait(timeout=5)
        self.addCleanup(stop)
        return child

    def assert_disconnected(self, client):
        # An accepted stream ends in EOF. Closing a listener with a queued
        # connection can instead reset the client before accept() runs.
        try:
            self.assertEqual(client.recv(1), b'')
        except ConnectionResetError:
            pass

    def test_forward_owner_killed(self):
        launch = self.fixture('none')
        port = int(launch[-1])
        child = self.start([*launch, 'python3', '-ISB', '-c', '''
import fcntl, socket, sys
lock = open('held', 'w')
fcntl.flock(lock, fcntl.LOCK_EX)
s = socket.socket()
s.bind(('127.0.0.1', int(sys.argv[1])))
s.listen()
open('ready', 'w').close()
conn, _ = s.accept()
conn.sendall(b'live')
conn.recv(1)
''', str(port)])
        eventually(lambda: (self.repo / 'ready').exists(), 'forwarded server did not start')
        self.assertEqual(Path(f'/proc/{child.pid}/comm').read_text().strip(), 'bwrap')
        with socket.create_connection(('127.0.0.1', port), timeout=5) as client:
            self.assertEqual(client.recv(4, socket.MSG_WAITALL), b'live')
            child.kill()
            child.wait(timeout=5)
            self.assert_disconnected(client)
        eventually(lambda: not any(self.runtime.iterdir()), 'abandoned bridge directory')
        sp.run(['flock', '-w', '3', self.repo / 'held', 'true'], check=True, timeout=5)
        with socket.socket() as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(('127.0.0.1', port))

    def test_forward_helper_stopped(self):
        # The owner stays alive. Only signal its own direct, unreaped child.
        port = free_port()
        owner = self.start([sys.executable, '-ISB', '-c', '''
import os, signal, socket, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from forward import start_host
port = int(sys.argv[2])
path = start_host(port)
with socket.socket(socket.AF_UNIX) as guest, socket.create_connection(('127.0.0.1', port), 3) as client:
    guest.settimeout(3)
    guest.connect(path)
    assert guest.recv(1) == b'1'
    pid = os.getpid()
    child = int(Path(f'/proc/{pid}/task/{pid}/children').read_text())
    os.kill(child, signal.SIGTERM)
    assert os.waitpid(child, 0)[1] == 0
    assert client.recv(1) == b''
''', str(HELPERS), str(port)], env={'XDG_RUNTIME_DIR': str(self.runtime)})
        self.assertEqual(owner.wait(timeout=8), 0)
        self.assertFalse(any(self.runtime.iterdir()))

    def test_interrupted_clipboard(self):
        # No real compositor, desktop environment or clipboard payload.
        for stop_owner in (True, False):
            with self.subTest(stop_owner=stop_owner):
                directory = self.runtime / 'yank'
                directory.mkdir()
                path = directory / 'yank.sock'
                owner = self.start(['/usr/bin/sleep', '30'])
                helper = self.start([sys.executable, '-ISB', HELPERS / 'clipboard.py', path, str(owner.pid)], env={})
                eventually(path.is_socket, 'clipboard helper did not start')
                with socket.socket(socket.AF_UNIX) as client:
                    client.settimeout(4)
                    client.connect(str(path))
                    if stop_owner:
                        owner.kill()
                    else:
                        helper.terminate()
                    self.assertEqual(helper.wait(timeout=4), 0)
                    self.assert_disconnected(client)
                self.assertFalse(directory.exists())


if __name__ == '__main__':
    unittest.main()
