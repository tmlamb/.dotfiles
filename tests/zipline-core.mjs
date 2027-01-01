import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { mkdtempSync, mkdirSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { launchState } from '../bin/.local/lib/zipline/storage/state.mts';
import { transports, filterOverrides } from '../bin/.local/lib/zipline/host/git-policy.mts';
import { permissionChoices } from '../bin/.local/lib/zipline/host/network-menu.mts';
import { networkItems, worktreeRows, repoRows } from '../bin/.local/lib/zipline/host/picker.mts';
import { sessionDecision } from '../bin/.local/lib/zipline/host/sessions.mts';
import { sessionEditor } from '../bin/.local/lib/zipline/shared/config.mts';
import runtime from '../bin/.local/lib/zipline/runtime.json' with { type: 'json' };
import { parseRequest } from '../bin/.local/lib/zipline/request.mts';
import { matchingContexts, parseScope, workspaceKey } from '../bin/.local/lib/zipline/shared/workspace.mts';
import { windowPlan } from '../bin/.local/lib/zipline/host/windows.mts';
import { homeLinks } from '../bin/.local/lib/zipline/lab/home-links.mts';
import { candidates, inspect, inventory } from '../bin/.local/lib/zipline/storage/inventory.mts';
import { bundleDigest } from '../bin/.local/lib/zipline/bundle.mts';

const lib = new URL('../bin/.local/lib/zipline/', import.meta.url).pathname;
const worktrees = ['/projects/a/main', '/projects/b/main'];
const scope = { backend: 'vm', workspaces: '/projects', context: '/projects/team', selected: worktrees[0], worktrees };
const directory = { ...scope, context: '', worktrees: [], kind: 'directory',
  policy: { class: 'development', access: 'read-write', agent: 'off', approval: false } };
const fixture = t => {
  const dir = mkdtempSync(join(tmpdir(), 'zl-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
};

test('workspace keys match existing jq encoding for all supported scope shapes', () => {
  for (const input of [scope, directory, { ...scope, context: '', worktrees: [scope.selected] },
    { ...directory, selected: '/projects/✨ "line"' }]) {
    const raw = JSON.stringify(input);
    const expected = execFileSync('bash', ['-o', 'pipefail', '-c', `jq -ceS '{root:(if .context == "" then .selected else .context end),worktrees,policy}' | sha256sum | cut -d' ' -f1`], { input: raw, encoding: 'utf8' });
    assert.equal(workspaceKey(parseScope(raw)), expected.trim());
  }
  assert.equal(workspaceKey(scope), workspaceKey({ ...scope, selected: scope.context }));
  assert.notEqual(workspaceKey(directory), workspaceKey({ ...directory, policy: { ...directory.policy, agent: 'on' } }));
});

test('Lab home links use exact registered origins and reject ambiguous contexts', () => {
  const dotfiles = { repo: 'tmlamb/.dotfiles', path: '/projects/custom/topic' };
  const ansible = { repo: 'TMLAMB/ansible', path: '/projects/playbooks/topic' };
  const sources = [dotfiles, ansible, { repo: 'other/.dotfiles', path: '/projects/dotfiles/dev' },
    { repo: '', path: '/projects/ansible' }];
  assert.deepEqual([...homeLinks(sources)], [['.dotfiles', dotfiles.path], ['ansible', ansible.path]]);
  assert.equal(homeLinks(sources, {}).size, 0);
  assert.throws(() => homeLinks([...sources, { ...dotfiles, path: '/projects/dotfiles/main' }]), /Multiple/);
  for (const name of ['.ssh', '..', '.dotfiles/other', '/home/tom/ansible']) {
    assert.throws(() => homeLinks(sources, { [dotfiles.repo]: name }), /Invalid/);
  }
});

test('Lab uses the same source validation but never inherits Sandbox disks or grants', () => {
  for (const input of [scope, directory]) {
    const lab = { ...input, profile: 'lab' };
    const raw = JSON.stringify(lab);
    assert.notEqual(workspaceKey(input), workspaceKey(lab));
    assert.deepEqual(parseScope(raw), lab);
    assert.throws(() => parseScope(JSON.stringify({ ...input, profile: 'untrusted' })));
    assert.equal(sessionDecision('workspace', '1', raw, input.selected, raw), 'mode');
    assert.equal(sessionDecision('lab', '1', raw, input.selected, raw), 'reuse');
    assert.equal(sessionDecision('lab', '1', JSON.stringify(input), input.selected, raw), 'mode');
  }
  const lab = { ...scope, profile: 'lab' };
  const args = ['workspace', '--socket', '/run/test', '--session', '$1', '--scope', JSON.stringify(lab),
    '--sources', JSON.stringify([lab.context, ...lab.worktrees].map(path => ({path, identity: 'id', repo: '', branch: null})))];
  const disk = input => `/vms/${workspaceKey(input)}/root.ext4`;
  assert.throws(() => parseRequest([...args, '--disk', disk(scope)]));
  assert.equal(parseRequest([...args, '--disk', disk(lab)]).scope.profile, 'lab');
});

test('request types reject unexpected flags, unsafe paths, foreign sources and disk mismatches', () => {
  const disk = `/vms/${workspaceKey(scope)}/root.ext4`;
  const sources = [scope.context, ...worktrees].map(path => ({ path, identity: '123', repo: '', branch: null }));
  const args = ['workspace', '--disk', disk, '--socket', '/run/test', '--session', '$0', '--scope', JSON.stringify(scope)];
  assert.equal(parseRequest([...args, '--sources', JSON.stringify(sources)]).disk, disk);
  assert.throws(() => parseRequest([...args, '--sources', '[]']));
  assert.throws(() => parseRequest([...args, '--sources', JSON.stringify(sources), '--disk', '/other/root.ext4']));
  assert.throws(() => parseRequest(['recovery', '--disk', disk, '--scope', '{}']));
  assert.throws(() => parseRequest(['prepare', '--disk', disk]));
  assert.throws(() => parseScope(JSON.stringify({ ...scope, selected: '/unrelated' })));
  assert.throws(() => parseScope(JSON.stringify({ ...directory, selected: '/projects/a/../b' })));
  assert.throws(() => parseScope(JSON.stringify({ ...directory, policy: { ...directory.policy, agent: true } })));
});

test('context membership distinguishes active, ambiguous, archived and symlinked manifests', t => {
  const root = fixture(t);
  const ctx = { name: 'team', version: 1, type: 'context', branch: 'main', repos: [{ repo_root: '/projects/a', worktree_dir: scope.selected }] };
  for (const name of ['team', 'other', 'linked']) mkdirSync(join(root, name));
  const file = name => join(root, name, '.zipline.json');
  writeFileSync(file('team'), JSON.stringify(ctx));
  symlinkSync(file('team'), file('linked'));
  writeFileSync(file('other'), JSON.stringify(ctx));
  assert.deepEqual(matchingContexts(root, scope.selected, true), []);
  writeFileSync(file('other'), JSON.stringify({ ...ctx, archived: true }));
  assert.deepEqual(matchingContexts(root, scope.selected, true), [join(root, 'team')]);
  assert.equal(matchingContexts(root, scope.selected).length, 2);
});

test('window plans preserve agent location, focus and the no-agent boundary', () => {
  const team = { ...scope, selected: scope.context };
  const roles = plan => plan.windows.map(w => w.role);
  assert.deepEqual(roles(windowPlan(team, 'vm')), ['agent', 'editor', 'editor', 'shell']);
  assert.deepEqual(roles(windowPlan(team, 'host')), ['agent', 'editor', 'editor']);
  assert.equal(windowPlan(team, 'vm').focus, 0);
  assert.equal(windowPlan(scope, 'vm').windows[1].cwd, scope.context);
  assert.deepEqual(roles(windowPlan(directory, 'vm')), ['editor', 'shell']);
  assert.equal(windowPlan(directory, 'vm').focus, 1);
});

test('launch distinguishes new, interrupted, missing, stale and incompatible disks', t => {
  const dir = join(fixture(t), workspaceKey(scope));
  mkdirSync(dir);
  const disk = join(dir, 'root.ext4');
  const meta = `${disk}.origin.json`;
  const sources = [scope.context, ...worktrees].map(path => ({ path, identity: '123', repo: '', branch: null }));
  const origin = { ...scope, generation: runtime.image.generation, sources };
  assert.equal(launchState(dir, sources), 'new');
  writeFileSync(`${disk}.initializing`, '');
  assert.throws(() => launchState(dir, sources), /unpublished/);
  writeFileSync(meta, JSON.stringify(origin));
  assert.equal(launchState(dir, sources), 'resume');
  rmSync(`${disk}.initializing`);
  assert.throws(() => launchState(dir, sources), /missing/);
  writeFileSync(disk, '');
  assert.equal(launchState(dir, sources), 'current');
  for (const change of [{ identity: '456' }, { branch: 'new' }, { repo: 'org/other' }]) {
    assert.throws(() => launchState(dir, [...sources.slice(0, 2), { ...sources[2], ...change }]), /identity changed/);
  }
  writeFileSync(meta, JSON.stringify({ ...origin, worktrees: [] }));
  assert.throws(() => launchState(dir, sources), /does not match/);
  writeFileSync(meta, JSON.stringify({ ...origin, generation: 0 }));
  assert.equal(launchState(dir, sources), 'rebuild');
});

test('session reuse requires matching mode, marker, and pinned scope', () => {
  const raw = JSON.stringify(scope);
  const decide = (mode, marker, data) => sessionDecision(mode, marker, data, scope.selected, raw);
  assert.equal(decide('workspace', '1', raw), 'reuse');
  assert.equal(decide('false', '1', raw), 'mode');
  assert.equal(decide('workspace', '1', JSON.stringify({ ...scope, worktrees: [] })), 'scope');
  assert.equal(decide('workspace', '1', JSON.stringify({ ...scope, network: 'host' })), 'scope');
  assert.throws(() => decide('workspace', '', raw), /incomplete/);
  assert.throws(() => decide('workspace', '1', ''), /incomplete/);
  const editor = (mode, port) => sessionEditor(['vm', 'none', mode, '', 'pi', port, '/projects']);
  assert.equal(editor('workspace', '65535'), 'nvim');
  assert.equal(editor('lab', '3000'), 'nvim');
  assert.throws(() => editor('workspace', '65536'));
  assert.throws(() => editor('false', '3000'));
});

test('Git policy never widens explicit transports or executes configured filters', () => {
  assert.equal(transports('protocol.allow\nnever\0protocol.ssh.allow\nalways\0', undefined, '1'), 'ssh');
  assert.equal(transports('', undefined, '0'), 'ssh:https');
  assert.equal(transports('', '', '1'), '');
  assert.equal(transports('', 'ext:git:https', '1'), 'https');
  assert.throws(() => transports('protocol.allow\ninvalid\0', undefined, '1'));
  assert.throws(() => transports('protocol.allow\nnever\nprotocol.file.allow always\0', undefined, '1'));
  assert.throws(() => transports('protocol.allow\nnever', undefined, '1'));
  assert.deepEqual(filterOverrides('filter.lfs.clean\0filter.lfs.process\0'), [
    'filter.lfs.process=', 'filter.lfs.clean=/usr/bin/false', 'filter.lfs.smudge=/usr/bin/false', 'filter.lfs.required=true',
  ]);
  assert.throws(() => filterOverrides('filter.bad name.clean\0'));
  assert.throws(() => filterOverrides('filter.lfs.clean'));
});

test('picker rows separate machine fields from labels and reject injected rows', () => {
  assert.deepEqual(worktreeRows('worktree /r/a\0branch refs/heads/x/y\0\0worktree /r/evil\nrow\0\0', '/r/.bare'), ['a\t/r/a\tx/y']);
  assert.deepEqual(repoRows(JSON.stringify([{ source: 'user:tmlamb', name: 'a', full_name: 'a\tb', ssh_url: 'url' }])), []);
  assert.deepEqual(networkItems(JSON.stringify([{ key: 'port:3000', grant: 'session', address: '192.168.1.2' }])),
    [{ key: 'port:3000', state: 'lan', status: 'Forwarding', label: 'http://192.168.1.2:3000  [LAN]' }]);
  assert.throws(() => networkItems(JSON.stringify([{ key: 'web\nalways', grant: '' }])));
  assert.deepEqual(permissionChoices('port:3000', 'lan').map(c => c[0]), ['revoke', 'session']);
  assert.deepEqual(permissionChoices('web', 'always').map(c => c[0]), ['revoke']);
});

test('inventory preserves incomplete states, stale snapshots and retention ties', t => {
  const root = fixture(t);
  const dir = join(root, 'a'.repeat(64));
  mkdirSync(dir);
  const file = join(dir, 'root.ext4');
  writeFileSync(`${file}.origin.json`, '{}');
  assert.equal(inspect(dir).state, 'missing');
  writeFileSync(`${file}.initializing`, '');
  assert.equal(inspect(dir).state, 'publishing');
  rmSync(`${file}.initializing`);
  writeFileSync(file, '');
  const meta = { gitSummary: { changes: 0, commits: 0, stashes: 0, unknown: false }, stoppedAtMtime: String(statSync(file, { bigint: true }).mtimeNs) };
  writeFileSync(`${file}.origin.json`, JSON.stringify(meta));
  assert.equal(inspect(dir).summary, 'No Git changes detected');
  writeFileSync(`${file}.origin.json`, JSON.stringify({ ...meta, stoppedAtMtime: '0' }));
  const [row] = inventory(root);
  assert.match(row.summary, /stale/);
  const tied = Array.from({ length: 16 }, () => ({ ...row, used: 1 }));
  assert.deepEqual(candidates(tied, Date.now()), []);
  assert.equal(candidates([...tied, { ...row, used: 0 }], Date.now()).length, 1);
});

test('bundle digest cache invalidates on replacement or malformed metadata', async t => {
  const file = join(fixture(t), 'profile');
  writeFileSync(file, 'a');
  execFileSync(process.execPath, [join(lib, 'bundle.mts'), file]);
  const first = await bundleDigest(file, true);
  assert.equal(first, await bundleDigest(file));
  writeFileSync(file, 'b');
  assert.notEqual(await bundleDigest(file, true), first);
  writeFileSync(`${file}.digest`, '{');
  assert.equal(await bundleDigest(file, true), await bundleDigest(file));
});
