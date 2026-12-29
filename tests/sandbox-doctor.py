"""Host preflight tests with private profiles, caches and an unconnected Unix socket."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

BIN = Path(__file__).resolve().parents[1] / 'bin/.local'
sys.path.insert(0, str(BIN / 'lib/sandbox'))
import doctor

class DoctorFixture(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.project = self.home / 'checkout'
        self.project.mkdir()
        self.manifest = self.project / 'package.json'

    def probe(self, function, *args):
        report = doctor.Report()
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            report.section('fixture', function, *args)
        self.assertNotIn('PRIVATE_CANARY', output.getvalue())
        return report, output.getvalue()


class InstalledDoctorTest(DoctorFixture):
    def test_entrypoint_is_read_only_and_ignores_project_code(self):
        # This intentionally incomplete, non-/home account must report blockers
        # without creating state, running hooks or inspecting account secrets.
        for name in ('node', 'npm', 'fzf', 'systemctl', 'qemu-system-x86_64'):
            tool = self.project / name
            tool.write_text('#!/bin/sh\ntouch "$HOME/executed"\n')
            tool.chmod(0o755)
        (self.project / 'policy.py').write_text('raise RuntimeError("PRIVATE_CANARY")')
        self.manifest.write_text(json.dumps({'scripts': {'doctor': 'touch executed'}, 'packageManager': 'pnpm@1.2.3'}))
        before = set(self.home.rglob('*'))
        cmd = [BIN / 'scripts/sandbox', 'doctor']
        env = dict(os.environ, HOME=str(self.home), PATH=str(self.project), PRIVATE_CANARY='PRIVATE_CANARY',
                   NODE_OPTIONS='--require PRIVATE_CANARY', PYTHONPATH=str(self.project))
        result = subprocess.run(cmd, cwd=self.project, env=env, timeout=20, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode, 1)
        self.assertIn('FAIL  Stow bin', result.stdout)
        self.assertIn('FAIL  Managed Pi', result.stdout)
        self.assertIn('FAIL  Gondolin runtime', result.stdout)
        self.assertNotIn('PRIVATE_CANARY', result.stdout)
        self.assertNotIn(str(self.home), result.stdout)
        refused = subprocess.run([cmd[0], '/usr/bin/touch', 'executed'], cwd=self.project, env=env)
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(before, set(self.home.rglob('*')))


class DoctorTest(DoctorFixture):
    def test_managed_release_scan_reads_only_selected_physical_lock(self):
        managed_lock = runpy.run_path(str(Path(__file__).with_name('release-checks.py')))['managed_lock']
        install = self.home / '.pi/agent/install'
        lock = install / 'releases/1.2.3/package-lock.json'
        lock.parent.mkdir(parents=True)
        (install / 'current-version').write_text('1.2.3\n')
        contents = json.dumps({'packages': {'node_modules/' + doctor.SDK: {'version': '1.2.3'}}})
        lock.write_text(contents)
        self.assertEqual(managed_lock(self.home), ('1.2.3', contents))
        lock.write_text(contents.replace('1.2.3', '2.0.0'))
        with self.assertRaisesRegex(ValueError, 'disagrees'):
            managed_lock(self.home)
        lock.unlink()
        self.manifest.write_text(contents)
        lock.symlink_to(self.manifest)
        with self.assertRaisesRegex(ValueError, 'link'):
            managed_lock(self.home)

    def test_sdk_drift_without_socket_activation(self):
        install = self.home / '.pi/agent/install'
        install.mkdir(parents=True)
        (install / 'current-version').write_text('1.11.0\n')
        (self.home / 'pi').mkdir()
        package = self.home / 'pi/package.json'
        with patch.object(doctor, 'REPO', self.home), patch.object(doctor, 'properties') as props:
            props.return_value = {'ActiveState': 'active', 'MainPID': str(os.getpid())}
            package.write_text(json.dumps({'devDependencies': {doctor.SDK: '1.10.0'}}))
            report, output = self.probe(doctor.sdk_versions, self.home)
            self.assertEqual((report.errors, report.warnings), (0, 2))
            self.assertIn('pi-update --sync', output)
            package.write_text(json.dumps({'devDependencies': {doctor.SDK: '1.11.0'}}))
            props.return_value = {'ActiveState': 'inactive'}
            report, output = self.probe(doctor.sdk_versions, self.home)
            self.assertIn('Broker SDK (inactive)', output)
            self.assertEqual(report.warnings, 0)

    def test_delegation_and_socket_without_activation(self):
        path = self.home / 'pi-broker.sock'
        controllers = self.home / 'user/cgroup.controllers'
        controllers.parent.mkdir()
        controllers.write_text('cpu memory pids')
        props = {
            '': {'ControlGroup': '/user', 'Version': '262'},
            'pi-broker.service': {'LoadState': 'loaded', 'ActiveState': 'inactive', 'NeedDaemonReload': 'no'},
            'pi-broker.socket': {'ActiveState': 'active', 'SubState': 'listening', 'UnitFileState': 'enabled',
                                 'Listen': f'{path} (Stream)', 'NeedDaemonReload': 'no'},
        }
        with (socket.socket(socket.AF_UNIX) as listener,
              patch.object(doctor, 'RUNTIME', self.home), patch.object(doctor, 'CGROUPS', self.home),
              patch.object(doctor, 'run', return_value='--scope --expand-environment'),
              patch.object(doctor, 'properties', side_effect=lambda unit, *keys: props[unit])):
            listener.bind(str(path))
            listener.listen()
            listener.setblocking(False)
            path.chmod(0o600)
            report, _ = self.probe(doctor.systemd_checks)
            self.assertEqual((report.errors, report.warnings), (0, 0))
            controllers.write_text('memory pids')
            path.chmod(0o666)
            props['pi-broker.service']['NeedDaemonReload'] = 'yes'
            report, output = self.probe(doctor.systemd_checks)
            self.assertEqual(report.errors, 3)
            self.assertIn('delegation: cpu', output)
            with self.assertRaises(BlockingIOError):
                listener.accept()


class UpdaterTest(unittest.TestCase):
    def test_broker_restart_only_for_idle_drift(self):
        restart = runpy.run_path(str(BIN / 'scripts/pi-update'))['restart_broker']
        with (patch.dict(restart.__globals__, broker_version=lambda: next(states)),
              patch.object(subprocess, 'check_output', return_value='') as clients,
              patch.object(subprocess, 'run') as run):
            states = iter(['inactive', '1.11.0', '1.10.0', '1.11.0', 'unknown'])
            restart('1.11.0')
            restart('1.11.0')
            clients.assert_not_called()
            restart('1.11.0')
            run.assert_called_once_with(['/usr/bin/systemctl', '--user', 'try-restart', 'pi-broker.service'], check=True)
            clients.return_value = f'u_str 0 0 /run/user/{os.getuid()}/pi-broker.sock 123'
            with self.assertRaisesRegex(RuntimeError, 'connected clients'):
                restart('1.11.0')
            self.assertEqual(run.call_count, 1)

    def test_update_and_sync_in_disposable_checkout(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp)
            repo = home / '.dotfiles'
            tool = repo / 'bin/.local/scripts/pi-update'
            helper = repo / 'bin/.local/lib/sandbox/doctor.py'
            install = home / '.pi/agent/install'
            pi = repo / 'pi'
            sdk = pi / 'node_modules' / doctor.SDK
            for directory in [tool.parent, helper.parent, install, home / '.pi/agent/bin', home / '.local/bin', sdk]:
                directory.mkdir(parents=True)
            shutil.copy(BIN / 'scripts/pi-update', tool)
            shutil.copy(BIN / 'lib/sandbox/doctor.py', helper)
            # Stub only broker discovery in the test copy. No real service actions.
            with helper.open('a') as file:
                file.write("\ndef broker_version(): return 'inactive'\n")
            (install / 'current-version').write_text('1.0.0')
            launcher = home / '.pi/agent/bin/pi'
            launcher.write_text('''#!/bin/bash
[[ $1 == update && $PWD == / ]] || exit 1
echo update >>"$HOME/log"
echo 1.1.0 >"$HOME/.pi/agent/install/current-version"
''')
            launcher.chmod(0o700)
            npm = home / '.local/bin/npm'
            npm.write_text('''#!/bin/bash
echo "$*" >>"$HOME/log"
if [[ $* == *'run test' && -e $HOME/fail-tests ]]; then exit 1; fi
if [[ $* == *install* ]]; then
    [[ $* == *--ignore-scripts* && $* == *--save-exact* && ${!#} == @earendil-works/pi-coding-agent@1.1.0 ]] || exit 1
    sed -i s/1.0.0/1.1.0/g package.json package-lock.json node_modules/@earendil-works/pi-coding-agent/package.json
fi
''')
            npm.chmod(0o700)
            (pi / 'package.json').write_text(json.dumps({'devDependencies': {doctor.SDK: '1.0.0'}}))
            lock = pi / 'package-lock.json'
            lock.write_text(json.dumps({'packages': {'node_modules/' + doctor.SDK: {'version': '1.0.0'}}}))
            (sdk / 'package.json').write_text('{"version":"1.0.0"}')
            env = {'HOME': temp, 'PATH': '/usr/bin', 'GIT_CONFIG_NOSYSTEM': '1'}
            def git(*args):
                subprocess.run(['git', *args], cwd=pi, env=env, check=True)
            git('init', '-q', '..')
            git('add', 'package.json', 'package-lock.json')
            git('-c', 'user.name=test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'fixture')
            def invoke(*args):
                return subprocess.run([tool, *args], env=env, cwd=pi, capture_output=True, text=True, timeout=10)
            lock.write_text('dirty')
            for staged in (False, True):
                if staged:
                    git('add', 'package-lock.json')
                self.assertNotEqual(invoke().returncode, 0)
                self.assertEqual(lock.read_text(), 'dirty')
                self.assertFalse((home / 'log').exists())
            git('restore', '--staged', '--worktree', 'package-lock.json')
            for args in ([], ['--sync']):
                result = invoke(*args)
                self.assertEqual(result.returncode, 0, result.stderr)
            log = (home / 'log').read_text()
            self.assertEqual(log.count('update'), 1)
            self.assertEqual(log.count('install'), 1)
            self.assertEqual(log.count('run test'), 2)
            self.assertEqual(log.count('run typecheck'), 2)

            # Rehearse a compatibility failure and a deliberate rollback, not
            # an automatic downgrade or a second invocation of the updater.
            failure = home / 'fail-tests'
            failure.touch()
            result = invoke('--sync')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Partial sync', result.stderr)
            self.assertEqual(doctor.managed_version(home), '1.1.0')
            failure.unlink()
            candidate = install / 'current-version.tmp'
            candidate.write_text('1.0.0\n')
            candidate.replace(install / 'current-version')
            git('restore', '--source=HEAD', '--worktree', 'package.json', 'package-lock.json')
            self.assertIn('SDK mismatch', invoke('--sync').stderr)
            # Simulate reinstalling the reviewed lockfile in the disposable home.
            (sdk / 'package.json').write_text('{"version":"1.0.0"}')
            result = invoke('--sync')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((home / 'log').read_text().count('update'), 1)


if __name__ == '__main__':
    unittest.main()
