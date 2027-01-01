"""Offline checks for the editable, filtered Arch template seeds."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/zipline/lab'))
from sources import checkout, git


def commit(repo, message):
    git(repo, 'add', '--all')
    git(repo, '-c', 'user.name=Fixture', '-c', 'user.email=test@example.org', 'commit', '-qm', message)
    return git(repo, 'rev-parse', 'HEAD').decode().strip()


class LabSeed(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.seed = self.root / 'seed'
        git(self.root, 'init', '-q', '--template=', '-b', 'topic/test')

    def test_local_branch_without_history_remote_or_uncommitted_changes(self):
        file = self.root / 'README.md'
        file.write_text('old content')
        previous = commit(self.root, 'old')
        old_blob = git(self.root, 'rev-parse', 'HEAD:README.md').decode().strip()
        file.write_text('current')
        (self.root / 'bin').mkdir()
        (self.root / 'bin/.env').write_text('private')
        base = commit(self.root, 'current')
        file.write_text('uncommitted')
        git(self.root, 'remote', 'add', 'origin', 'https://example.invalid/repo')
        checkout(self.root, self.seed, '.dotfiles', base, 'topic/test')
        self.assertEqual(git(self.seed, 'branch', '--show-current'), b'topic/test\n')
        self.assertEqual(git(self.seed, 'remote'), b'')
        self.assertEqual(git(self.seed, 'rev-parse', 'HEAD').decode().strip(), base)
        self.assertEqual((self.seed / 'README.md').read_text(), 'current')
        for obj in (previous, old_blob, 'HEAD:bin/.env'):
            with self.assertRaises(RuntimeError):
                git(self.seed, 'cat-file', '-e', obj)
        (self.seed / 'README.md').write_text('edited')
        commit(self.seed, 'guest edit')
        self.assertEqual(file.read_text(), 'uncommitted')

    def test_ansible_keeps_only_approved_inputs(self):
        (self.root / 'tasks').mkdir()
        (self.root / 'tasks/lab.yml').write_text('allowed')
        (self.root / 'tasks/private.yml').write_text('excluded')
        checkout(self.root, self.seed, 'ansible', commit(self.root, 'seed'), 'topic/test')
        self.assertTrue((self.seed / 'tasks/lab.yml').is_file())
        self.assertFalse((self.seed / 'tasks/private.yml').exists())
        with self.assertRaises(RuntimeError):
            git(self.seed, 'cat-file', '-e', 'HEAD:tasks/private.yml')

    def test_rejects_symlinks_in_approved_paths(self):
        (self.root / 'README.md').symlink_to('/etc/passwd')
        with self.assertRaisesRegex(RuntimeError, 'Unsupported source mode'):
            checkout(self.root, self.seed, '.dotfiles', commit(self.root, 'link'), 'topic/test')


if __name__ == '__main__':
    unittest.main()
