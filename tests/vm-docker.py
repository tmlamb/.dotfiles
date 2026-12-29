"""Exercise the disposable OCI specs without a daemon, VM or real runc."""
import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest

runtime = runpy.run_path('bin/.local/lib/zipline/vm-docker-runc.py')
prepare = runtime['prepare']
target = runtime['TARGET']


class RuntimeTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(directory.name)
        self.file = Path('config.json')
        self.spec = {'mounts': [{'destination': '/dev', 'type': 'tmpfs'}],
                     'process': {'env': ['SSL_CERT_FILE=/override'], 'args': ['echo', 'hi']}}
        self.file.write_text(json.dumps(self.spec))

    def test_build_and_exec(self):
        prepare(['--log-format', 'json', 'run', '--bundle', '.', '--keep', 'build'])
        spec = json.loads(self.file.read_text())
        self.assertEqual(spec['process']['args'], ['echo', 'hi'])
        self.assertEqual(spec['mounts'][-1]['destination'], target)
        self.assertIn('ro', spec['mounts'][-1]['options'])
        self.assertEqual([v for v in spec['process']['env'] if v.startswith('SSL_CERT_FILE=')],
                         ['SSL_CERT_FILE=/override'])
        process = Path('process.json')
        process.write_text('{}')
        prepare(['exec', '--process', str(process), 'container'])
        self.assertIn('NODE_EXTRA_CA_CERTS=' + target, json.loads(process.read_text())['env'])
        self.assertEqual(json.loads(self.file.read_text()), spec)

    def test_skip(self):
        for options in ([], ['features'], ['--version'], ['delete', 'container']):
            prepare(options)
            self.assertEqual(json.loads(self.file.read_text()), self.spec)
        for spec in (dict(self.spec, mounts=[]),
                     dict(self.spec, process={'env': ['ZIPLINE_DOCKER_CA=off']}),
                     dict(self.spec, mounts=self.spec['mounts'] + [{'destination': target}])):
            self.file.write_text(json.dumps(spec))
            prepare(['create', '--bundle', '.', 'container'])
            self.assertEqual(json.loads(self.file.read_text()), spec)
            prepare(['exec', '--process', 'must-not-open', 'container'])


if __name__ == '__main__':
    unittest.main()
