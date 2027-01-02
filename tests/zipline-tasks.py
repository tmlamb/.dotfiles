import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/zipline'))
import tasks
import task_cleanup


class Tasks(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        self.root = Path(fixture.name)
        tasks.STATE = self.root / 'state'
        tasks.ALLOW = self.root / 'delegates'
        for repo in ['one', 'two', 'other']:
            (self.root / repo / '.bare').mkdir(parents=True)
            (self.root / repo / '.git').write_text('gitdir: ./.bare\n')
        (self.root / 'link').symlink_to(self.root / 'other')
        tasks.ALLOW.write_text('one\ntwo\nlink\n')

    def test_scope(self):
        self.assertEqual(tasks.inventory(self.root), ['one', 'two'])
        for args in [['create', 'other'], ['create', '../one'], ['create', 'one', 'one'],
                     ['create', 'link'], ['retire', 'abc'], ['check'], ['cleanup'], ['cleanup', 'a'*16], ['bash']]:
            with self.assertRaises(ValueError):
                tasks.dispatch(self.root, args, 'request')
        for prompt in ['', ' ', 'x' * 16385, 'a\0b']:
            with self.assertRaises(ValueError):
                tasks.dispatch(self.root, ['create', 'one'], prompt)

    def test_provision(self):
        prompt = '$(false)\n"; touch /tmp/not-a-command; #'
        def run(*args, data=''):
            self.assertNotIn(prompt, args)
            if 'task-tree' in args:
                repo, key = args[-2:]
                return json.dumps(dict(repo_root=str(repo), worktree_dir=str(repo / ('agent-' + key))))
            if 'show-options' in args:
                return 'a' * 64
            key, selected = args[-2:]
            manifest = json.loads(data)
            self.assertEqual(manifest['branch'], 'agent/' + key)
            parent = self.root if len(manifest['repos']) > 1 else self.root / 'one'
            self.assertEqual(Path(selected), parent / ('agent-' + key))
            self.assertTrue((tasks.STATE / (key + '.prompt')).read_text().endswith(prompt))
            return '$15'
        with patch.object(tasks, 'run', run):
            for repos in [['one'], ['one', 'two'], ['one']]:
                result = tasks.dispatch(self.root, ['create', *repos], prompt)
                self.assertEqual(result['state'], 'launched')
                self.assertNotIn(prompt, json.dumps(result))
            with self.assertRaises(ValueError):
                tasks.dispatch(self.root, ['create', 'one'], prompt)
            tasks.dispatch(self.root, ['retire', result['id']], host=True)
            self.assertEqual(len(tasks.dispatch(self.root, ['list'])), 2)

    def test_cleanup_requires_fresh_merges_and_preserves_review_records(self):
        tasks.STATE.mkdir()
        key = 'a' * 16
        task = dict(id=key, branch='agent/' + key, disk='1'*64, repositories=['one', 'two'],
                    state='launched', pulls=[{'state': 'merged'}])
        tasks.save(task)
        with patch.object(tasks, 'run') as api, patch.object(task_cleanup, 'cleanup') as remove:
            for states in [[], ['open'], ['merged', 'open'], ['merged', 'closed']]:
                api.return_value = json.dumps([{'state': s} for s in states])
                result = tasks.dispatch(self.root, ['cleanup'], host=True)
                self.assertEqual(result[0]['state'], 'launched')
            remove.assert_not_called()
            self.assertIn('review', result[0])
            api.return_value = '[{"state":"merged"}]'
            tasks.ALLOW.write_text('one\n')
            self.assertEqual(tasks.dispatch(self.root, ['cleanup'], host=True), [])
            remove.assert_not_called()
            tasks.ALLOW.write_text('one\ntwo\n')
            remove.side_effect = task_cleanup.Review('worker busy')
            self.assertEqual(tasks.dispatch(self.root, ['cleanup'], host=True)[0]['review'], 'worker busy')
            self.assertFalse(remove.call_args.kwargs['reviewed'])
            remove.side_effect = None
            self.assertEqual(tasks.dispatch(self.root, ['cleanup', key], host=True)[0]['state'], 'retired')
            self.assertTrue(remove.call_args.kwargs['reviewed'])
            self.assertEqual(tasks.dispatch(self.root, ['list']), [])
            self.assertEqual(tasks.dispatch(self.root, ['cleanup'], host=True), [])
            self.assertEqual(remove.call_count, 2)

    def test_unpublished_member_blocks_entire_task(self):
        branch, head, base = 'agent/' + 'a'*16, '1'*40, '2'*40
        trees = [dict(repo='app', commit=base), dict(repo='lib', commit=base)]
        def audit(output):
            return task_cleanup.audit_heads(output, branch, trees, None, {'app'})
        ok = f'{branch} {head}\n{branch} {base}'
        self.assertEqual(audit(ok), [head, base])
        for invalid in [ok.replace(base, head), ok.splitlines()[0], ok.replace(branch, 'main'), ok+'\nextra']:
            with self.assertRaises(task_cleanup.Review):
                audit(invalid)

    def test_partial_failure(self):
        with patch.object(tasks, 'run', side_effect=OSError('startup failed')):
            with self.assertRaises(OSError):
                tasks.dispatch(self.root, ['create', 'one'], 'test')
        self.assertEqual(tasks.dispatch(self.root, ['list'])[0]['state'], 'failed')


unittest.main()
