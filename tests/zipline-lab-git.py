"""Offline Git transport tests with a real guest helper and a local fake GitHub."""
import json
from pathlib import Path
import shutil
import socket
import subprocess as sp
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

LIB = Path(__file__).resolve().parents[1] / 'bin/.local/lib/zipline/lab'
sys.path.insert(0, str(LIB))
import github_app as app
import github_bridge as bridge
import sources
from sources import git


class GitHubApp(unittest.TestCase):
    def test_scoped_credentials_only(self):
        install = {'id': 42, 'account': {'login': 'tmlamb'}, 'repository_selection': 'selected'}
        grant = {'permissions': {'contents': 'write', 'metadata': 'read'}, 'token': 'fixture',
                 'repositories': [{'full_name': 'tmlamb/ansible'}]}
        with patch.object(app, 'jwt', return_value='jwt'), patch.object(app, 'api', side_effect=[install, grant]) as api:
            self.assertEqual(app.token('ansible', 'contents'), 'fixture')
            api.assert_called_with('POST', '/app/installations/42/access_tokens', 'jwt',
                                   {'repositories': ['ansible'], 'permissions': {'contents': 'write'}})
        with patch.object(app, 'jwt', return_value='jwt'), patch.object(app, 'api', side_effect=[install, grant]):
            with self.assertRaises(RuntimeError):
                app.token('.dotfiles', 'contents')

    def test_pr_target_and_ownership(self):
        pr = {'head': {'repo': {'full_name': 'tmlamb/ansible'}, 'ref': 'dev'}, 'base': {'ref': 'main'},
              'number': 3, 'user': {'login': 'somebody'}}
        with patch.object(app, 'token', return_value='fixture'), patch.object(app, 'api', side_effect=[[], pr]) as api:
            self.assertEqual(app.pull_request('ansible', 'Title', 'Body', False), 'https://github.com/tmlamb/ansible/pull/3')
            api.assert_called_with('POST', '/repos/tmlamb/ansible/pulls', 'fixture',
                                   {'base': 'main', 'head': 'dev', 'title': 'Title', 'body': 'Body'})
        with patch.object(app, 'jwt', return_value='jwt'), patch.object(app, 'token', return_value='fixture'), \
             patch.object(app, 'api', side_effect=[[pr], {'slug': 'lab'}]):
            with self.assertRaises(RuntimeError):
                app.pull_request('ansible', 'Title', None, True)


class LabGit(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.sock = str(self.root / 'github')
        helper = self.root / 'git-remote-lab'
        helper.write_text((LIB / 'guest_github.py').read_text().replace('/run/agent/github.sock', self.sock))
        helper.chmod(0o700)
        (self.root / 'gh').symlink_to(helper)
        self.guest = self.root / 'lab'
        self.guest.mkdir()
        self.remote = self.root / 'upstream'
        self.remote.mkdir()
        git(self.remote, 'init', '--bare', '--template=', '-q')
        # Exercise the real host push adapter and URL selection. Both repos
        # resolve to a local fixture; Git must reject all network transports.
        self.enterContext(patch.dict(sources.ENV, GIT_ALLOW_PROTOCOL='file',
                                     PATH=str(Path(shutil.which('node')).parent) + ':/usr/bin',
                                     GIT_CONFIG_COUNT='2',
                                     GIT_CONFIG_KEY_0=f'url.{self.remote}.insteadOf',
                                     GIT_CONFIG_VALUE_0='https://github.com/tmlamb/.dotfiles.git',
                                     GIT_CONFIG_KEY_1=f'url.{self.remote}.insteadOf',
                                     GIT_CONFIG_VALUE_1='https://github.com/tmlamb/ansible.git'))
        self.enterContext(patch.object(app, 'token', return_value='fixture'))
        self.scan = self.enterContext(patch.object(bridge, 'scan'))
        self.pr = self.enterContext(patch.object(app, 'pull_request', return_value='PR 1'))
        self.src = self.root / 'source'
        self.src.mkdir()
        git(self.src, 'init', '-q', '--template=', '-b', 'main')
        git(self.src, 'config', 'user.name', 'Fixture')
        git(self.src, 'config', 'user.email', 'fixture@example.org')
        (self.src / 'README.md').write_text('initial\n')
        (self.src / '.ssh').mkdir()
        (self.src / '.ssh/key').write_text('excluded fixture')
        git(self.src, 'add', '.')
        git(self.src, 'commit', '-qm', 'base')
        git(self.src, 'push', str(self.remote), 'main')
        self.main = git(self.src, 'rev-parse', 'HEAD').decode().strip()
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(self.sock)
        listener.listen()
        self.addCleanup(listener.close)
        threading.Thread(target=bridge.serve, args=(listener, self.guest, self.root), daemon=True).start()

    def run_guest(self, *cmd, fail=False):
        env = dict(sources.ENV, PATH=str(self.root) + ':/usr/bin', GIT_ALLOW_PROTOCOL='lab')
        result = sp.run(cmd, cwd=self.work, env=env, capture_output=True, timeout=15)
        self.assertEqual(result.returncode != 0, fail, (cmd, result.stdout, result.stderr))
        return result.stdout

    def install(self, hard=False):
        sources.prepare(self.guest, hard)
        self.work = self.guest / 'seed/home/.dotfiles'

    def change(self):
        (self.work / 'README.md').write_text('guest\n')
        git(self.work, 'commit', '-qam', 'manual commit')
        return git(self.work, 'rev-parse', 'HEAD').strip()

    def upstream_dev(self):
        (self.src / 'README.md').write_text('dev\n')
        git(self.src, 'commit', '-qam', 'another developer')
        git(self.src, 'push', str(self.remote), 'HEAD:dev')
        return git(self.src, 'rev-parse', 'HEAD').strip()

    def test_dev_push_and_pr(self):
        self.install()
        self.assertEqual(git(self.work, 'rev-parse', 'dev').strip(), self.main.encode())
        self.assertFalse((self.work / '.ssh').exists())
        with self.assertRaises(RuntimeError):
            git(self.work, 'cat-file', '-e', 'HEAD:.ssh/key')
        head = self.change()
        (self.work / 'README.md').write_text('not committed')
        self.run_guest('git', 'push', '--dry-run', 'origin', 'dev')
        self.assertEqual(git(self.remote, 'branch', '--list', 'dev'), b'')
        self.run_guest('git', 'push', 'origin', 'dev')
        self.assertEqual(git(self.remote, 'rev-parse', 'dev').strip(), head)
        self.assertEqual(git(self.remote, 'show', 'dev:.ssh/key'), b'excluded fixture')
        self.assertEqual(git(self.remote, 'show', 'dev:README.md'), b'guest\n')
        self.run_guest('gh', 'pr', 'create', '--base', 'main', '--head', 'dev', '-t', 'Title', '-b', 'Body')
        self.pr.assert_called_once_with('.dotfiles', 'Title', 'Body', False)
        self.run_guest('gh', 'pr', 'edit', '-b', 'Update')
        self.assertTrue(self.scan.called)
        git(self.work, 'commit', '-qam', 'second')
        self.run_guest('git', 'push')
        self.assertEqual(git(self.remote, 'rev-parse', 'dev'), git(self.work, 'rev-parse', 'HEAD'))

    def test_hard_reset_fetch_and_lease(self):
        old = self.upstream_dev()
        self.install(hard=True)
        self.assertEqual(git(self.work, 'rev-parse', 'dev').strip(), self.main.encode())
        self.assertEqual(git(self.remote, 'rev-parse', 'dev').strip(), old)
        head = self.change()
        self.run_guest('git', 'push', 'origin', 'dev', fail=True)
        self.run_guest('git', 'push', '--force', 'origin', 'dev', fail=True)
        self.run_guest('git', 'fetch', 'origin', 'dev')
        self.assertEqual(git(self.work, 'rev-parse', 'origin/dev').strip(), old)
        self.run_guest('git', 'push', '--force-with-lease', 'origin', 'dev')
        self.assertEqual(git(self.remote, 'rev-parse', 'dev').strip(), head)

    def test_fetch_rebase_push_after_upstream_change(self):
        self.upstream_dev()
        self.install()
        self.change()
        (self.src / 'docs').mkdir()
        (self.src / 'docs/upstream.md').write_text('keep me')
        git(self.src, 'add', '.')
        git(self.src, 'commit', '-qm', 'upstream update')
        git(self.src, 'push', str(self.remote), 'HEAD:dev')
        self.run_guest('git', 'fetch', 'origin', 'dev')
        self.run_guest('git', 'push', 'origin', 'dev', fail=True)
        self.run_guest('git', 'rebase', '--onto', 'origin/dev', 'lab-base', 'dev')
        self.run_guest('git', 'push', 'origin', 'dev')
        self.assertEqual(git(self.remote, 'rev-parse', 'dev^'), git(self.src, 'rev-parse', 'HEAD'))
        self.assertEqual(git(self.remote, 'show', 'dev:docs/upstream.md'), b'keep me')
        self.assertEqual(git(self.remote, 'show', 'dev:README.md'), b'guest\n')
        self.run_guest('gh', 'pr', 'create', '-t', 'Rebased')

    def test_upstream_moves_during_validation(self):
        self.upstream_dev()
        self.install()
        self.change()

        def advance(*_):
            git(self.src, 'commit', '--allow-empty', '-qm', 'racing writer')
            git(self.src, 'push', str(self.remote), 'HEAD:dev')

        self.scan.side_effect = advance
        self.run_guest('git', 'push', 'origin', 'dev', fail=True)
        self.scan.assert_called_once()
        self.assertEqual(git(self.remote, 'rev-parse', 'dev'), git(self.src, 'rev-parse', 'HEAD'))

    def test_host_rejects_stale_or_unleased_replacement(self):
        self.install()
        dev = self.upstream_dev().decode()
        change = dict(repo='.dotfiles', op='push', ref='refs/heads/dev', old=dev,
                      base=self.main, head=self.main, commits=[])
        for override in ({}, {'old': ''}, {'lease': self.main}, {'lease': dev, 'base': 'HEAD'}):
            with tempfile.TemporaryDirectory() as tmp, self.assertRaises(ValueError):
                bridge.handle(self.guest, Path(tmp), change | override)
        self.assertEqual(git(self.remote, 'rev-parse', 'dev').strip().decode(), dev)

    def test_stale_lease_and_denials(self):
        self.install()
        self.change()
        for spec in ('dev:main', 'dev:other', 'dev:refs/tags/tag', ':main'):
            self.run_guest('git', 'push', 'origin', spec, fail=True)
        self.run_guest('gh', 'pr', 'merge', fail=True)
        self.run_guest('gh', 'pr', 'create', '--base', 'dev', fail=True)
        self.scan.side_effect = ValueError('Secret detected')
        self.run_guest('git', 'push', 'origin', 'dev', fail=True)
        self.scan.side_effect = None
        old = self.upstream_dev()
        self.run_guest('git', 'fetch', 'origin', 'dev')
        git(self.src, 'commit', '--allow-empty', '-qm', 'concurrent update')
        git(self.src, 'push', str(self.remote), 'HEAD:dev')
        self.run_guest('git', 'push', '--force-with-lease', 'origin', 'dev', fail=True)
        self.assertEqual(git(self.remote, 'rev-parse', 'dev^').strip(), old)
        self.run_guest('git', 'fetch', 'origin', 'dev')
        self.run_guest('git', 'push', '--force-with-lease', 'origin', 'dev')
        self.assertEqual(git(self.remote, 'rev-parse', 'dev'), git(self.work, 'rev-parse', 'HEAD'))
        self.assertEqual(git(self.remote, 'rev-parse', 'main').strip(), self.main.encode())
        for request in (dict(repo='other', op='list'), dict(repo='ansible', op='merge'),
                        dict(repo='ansible', op='fetch', oid='HEAD:.ssh/key')):
            with self.assertRaises(ValueError):
                bridge.handle(self.guest, self.root, request)

    def test_ansible_workflow_denied(self):
        old = self.upstream_dev()
        self.install()
        self.work = self.guest / 'seed/home/ansible'
        self.assertEqual(git(self.work, 'rev-parse', 'dev').strip(), old)
        path = self.work / '.github/workflows/bad.yml'
        path.parent.mkdir(parents=True)
        path.write_text('workflow')
        git(self.work, 'add', '.')
        git(self.work, 'commit', '-qm', 'workflow')
        self.run_guest('git', 'push', 'origin', 'dev', fail=True)
        self.assertEqual(git(self.remote, 'rev-parse', 'dev').strip(), old)


if __name__ == '__main__':
    unittest.main()
