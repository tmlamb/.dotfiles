import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import runtime from '../bin/.local/lib/zipline/runtime.json' with { type: 'json' };
import { workspaceKey } from '../bin/.local/lib/zipline/shared/workspace.mts';
import { capture, CommandFailure, tryRun } from '../bin/.local/lib/zipline/shared/process.mts';
import { validPort } from '../bin/.local/lib/zipline/shared/config.mts';
import { diskSnapshot, launchState, requireDisk, resolveDisk } from '../bin/.local/lib/zipline/storage/state.mts';
import { reset, toggleProfile } from '../bin/.local/lib/zipline/storage/disks.mts';
import { hostSources, prepare } from '../bin/.local/lib/zipline/host/git.mts';
import { bundle } from '../bin/.local/lib/zipline/host/git-command.mts';

const fixture = t => {
  const dir = mkdtempSync(join(tmpdir(), 'zipline-host-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
};
const scope = { backend: 'vm', workspaces: '/projects', selected: '/projects/a/main', context: '', worktrees: ['/projects/a/main'] };
const metadata = JSON.stringify({ ...scope, generation: runtime.image.generation });
const key = workspaceKey(scope);

// All combinations of final, metadata, pending and disposable paths. A
// conflicting path must not turn a failed publication into a fresh import.
test('disk state and destructive eligibility agree at every publication boundary', t => {
  const dir = join(fixture(t), key);
  mkdirSync(dir);
  const paths = ['', '.origin.json', '.initializing', '.importing'].map(s => join(dir, `root.ext4${s}`));
  const states = ['absent', 'incompatible', 'missing', 'ready', 'unpublished', 'unpublished', 'initializing', 'unpublished',
    'importing', 'invalid', 'invalid', 'invalid', 'unpublished', 'unpublished', 'unpublished', 'unpublished'];
  for (const [mask, expected] of states.entries()) {
    for (const [i, path] of paths.entries()) {
      if (mask & (1 << i)) writeFileSync(path, i === 1 ? metadata : '');
      else rmSync(path, { force: true });
    }
    assert.equal(diskSnapshot(dir).state.kind, expected, `mask ${mask}`);
    if (expected === 'ready' || expected === 'incompatible') assert.ok(requireDisk(dir));
    else assert.throws(() => requireDisk(dir));
    if (['missing', 'unpublished', 'invalid'].includes(expected)) assert.throws(() => launchState(dir, []));
  }
});

test('confirmed reset cannot delete a replacement disk or revoke its grants', async t => {
  const dir = join(fixture(t), key);
  mkdirSync(dir);
  const disk = join(dir, 'root.ext4');
  writeFileSync(disk, 'old');
  const token = requireDisk(dir);
  renameSync(disk, `${disk}.saved`);
  writeFileSync(disk, 'replacement');
  writeFileSync(`${disk}.network.json`, 'grants');
  await assert.rejects(reset(dir, 'd', token), /changed/);
  assert.equal(readFileSync(disk, 'utf8'), 'replacement');
  assert.equal(readFileSync(`${disk}.network.json`, 'utf8'), 'grants');
});

test('disk selectors reject ambiguous, redirected and malformed IDs', t => {
  const root = fixture(t);
  const prefix = key.slice(0, 12);
  for (const name of [key, prefix + 'a'.repeat(52)]) {
    mkdirSync(join(root, name));
    writeFileSync(join(root, name, 'root.ext4'), '');
  }
  assert.throws(() => resolveDisk(root, prefix, false), /ambiguous/);
  assert.equal(resolveDisk(root, key, false), join(root, key));
  assert.throws(() => resolveDisk(root, '../', false));
  symlinkSync(join(root, key), join(root, 'f'.repeat(64)));
  assert.throws(() => resolveDisk(root, 'f'.repeat(64), false));
  symlinkSync('/dev/null', join(root, key, 'root.ext4.origin.json'));
  assert.throws(() => launchState(join(root, key), []), /unsafe/);
});

test('profile changes require a compatible identity and never follow a marker symlink', t => {
  const dir = join(fixture(t), key);
  mkdirSync(dir);
  const disk = join(dir, 'root.ext4'), bundle = join(dir, 'bundle');
  writeFileSync(disk, '');
  writeFileSync(bundle, 'safe');
  assert.throws(() => toggleProfile(dir, bundle), /compatible/);
  writeFileSync(`${disk}.origin.json`, metadata);
  toggleProfile(dir, bundle);
  assert.ok(existsSync(`${disk}.refresh`));
  toggleProfile(dir, bundle);
  assert.ok(!existsSync(`${disk}.refresh`));
  symlinkSync(bundle, `${disk}.refresh`);
  assert.throws(() => toggleProfile(dir, bundle));
  assert.equal(readFileSync(bundle, 'utf8'), 'safe');
});

test('replacing an identical directory changes its source identity, not the disk key', t => {
  const selected = join(fixture(t), 'project');
  mkdirSync(selected);
  const dir = { ...scope, kind: 'directory', selected, worktrees: [] };
  const first = hostSources(dir);
  const id = workspaceKey(dir);
  renameSync(selected, `${selected}.previous`);
  mkdirSync(selected);
  assert.notDeepEqual(hostSources(dir), first);
  assert.equal(workspaceKey(dir), id);
});

test('Git source identity refuses switched branches and multiple origin URLs', t => {
  const tree = fixture(t);
  const git = (...args) => execFileSync('/usr/bin/git', ['-C', tree, ...args]);
  git('init', '-q', '-b', 'main');
  git('remote', 'add', 'origin', 'git@github.com:org/repo.git');
  const current = { ...scope, selected: tree, worktrees: [tree] };
  const [first] = hostSources(current);
  assert.equal(first.repo, 'org/repo');
  assert.equal(hostSources({ ...current, kind: 'directory', worktrees: [] })[0].repo, '');
  git('config', '--add', 'remote.origin.url', 'https://github.com/org/other.git');
  assert.equal(hostSources(current)[0].repo, '');
  git('symbolic-ref', 'HEAD', 'refs/heads/other');
  assert.throws(() => bundle(tree, first.branch), /branch changed/);
  assert.throws(() => prepare(tree, 'topic', `${tree}/../outside`), /direct/);
});

test('process failures do not log argv; nonzero status differs from empty output', () => {
  assert.equal(tryRun('/usr/bin/false', []).status, 1);
  assert.equal(capture('/usr/bin/true', []), '');
  assert.throws(() => capture('git', []), /absolute/);
  assert.throws(() => capture('/usr/bin/false', ['private-token']), error =>
    error instanceof CommandFailure && !error.message.includes('private-token'));
  assert.throws(() => capture('/usr/bin/sleep', ['2'], { timeout: 20 }), /ETIMEDOUT/);
});

test('menu, launch and ingress share canonical decimal port bounds', () => {
  for (const value of ['1024', '3000', '65535']) assert.ok(validPort(value));
  for (const value of [1024, '01024', '1023', '65536', '1e4', '1234\n', null]) assert.ok(!validPort(value));
});
