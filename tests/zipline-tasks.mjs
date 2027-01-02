import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { taskTree, gitTask } from '../bin/.local/lib/zipline/host/git.mts';
import { leasedDelete, taskApp } from '../bin/.local/lib/zipline/task-github.mts';
import { networkPolicy } from '../bin/.local/lib/zipline/vm-network.mts';

function fixture(t) {
  const dir = mkdtempSync(`${tmpdir()}/zipline-tasks-`);
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}
const id = '0123456789abcdef';
const member = { repo: 'test/project', branch: `agent/${id}`, base: 'trunk' };
const config = { appId: 12, installations: { 'test/project': 34 } };

test('fresh worktree uses remote HEAD even if the local default is ahead; never reuse', t => {
  const dir = fixture(t), root = `${dir}/project`, remote = `${dir}/remote`;
  const git = (cwd, ...args) => execFileSync('/usr/bin/git', ['-c', 'user.name=test', '-c', 'user.email=test@test.invalid', ...args],
    { cwd, encoding: 'utf8' }).trim();
  git(dir, 'init', '-qb', 'trunk', remote);
  git(remote, 'commit', '--allow-empty', '-qm', 'initial');
  gitTask(['clone', dir, remote, root]);
  git(`${root}/trunk`, 'commit', '--allow-empty', '-qm', 'unpublished');
  const tree = taskTree(root, id);
  assert.equal(tree.base, 'trunk');
  assert.equal(git(tree.worktree_dir, 'rev-parse', 'HEAD'), git(remote, 'rev-parse', 'HEAD'));
  assert.equal(git(tree.worktree_dir, 'branch', '--show-current'), member.branch);
  assert.throws(() => taskTree(root, id));
  assert.throws(() => taskTree(root, '../bad'));
  git(remote, 'branch', 'agent/1111111111111111');
  assert.throws(() => taskTree(root, '1111111111111111'));
  writeFileSync(`${root}/.git`, 'gitdir: ../remote/.git\n');
  assert.throws(() => taskTree(root, '2222222222222222'));
});

test('App tokens and PR targets are fixed on the host and revocable', async t => {
  const calls = [], recorded = [];
  const app = taskApp(config, [member], async (url, options) => {
    calls.push([url, options]);
    if (url.endsWith('access_tokens')) return Response.json({ token: 'private', expires_at: '2099-01-01T00:00:00Z' });
    return Response.json({ number: 42 });
  }, () => 'signed', p => recorded.push(p));
  const policy = networkPolicy([{ ...member, path: '/repo', identity: 'test' }], `${fixture(t)}/net`, { app });
  const post = (repo, path = '/pulls') => policy.hooks.onRequest(new Request(`http://task.internal${path}`, {
    method: 'POST', body: JSON.stringify({ repo, title: 'Change', body: 'Summary', head: 'main', base: 'attacker' }),
  }));
  assert.equal((await post('other/repo')).status, 403);
  assert.equal((await post(member.repo, '/merge')).status, 403);
  await assert.rejects(app.token('other/repo'));
  assert.equal(calls.length, 0);
  assert.equal(await (await post(member.repo)).text(), 'https://github.com/test/project/pull/42');
  assert.deepEqual(recorded, [{ ...member, number: 42 }]);
  assert.equal(calls[0][0], 'https://api.github.com/app/installations/34/access_tokens');
  assert.deepEqual(JSON.parse(calls[0][1].body), { repositories: ['project'], permissions: { contents: 'write', pull_requests: 'write' } });
  assert.deepEqual(JSON.parse(calls[1][1].body), { head: member.branch, base: 'trunk', title: 'Change', body: 'Summary' });
  assert.equal(calls[1][1].redirect, 'error');
  assert.equal(calls[1][1].headers.authorization, 'Bearer private');
  await post(member.repo);
  assert.equal(calls.length, 2);
  policy.change(`git:${member.repo}:${member.branch}`, 'revoke');
  assert.equal((await post(member.repo)).status, 403);
  assert.throws(() => taskApp(config, [{ ...member, branch: 'main' }]));
  assert.throws(() => taskApp(config, [{ ...member, base: member.branch }]));
});

test('only a matching remote task branch can be deleted with an exact lease', () => {
  const ref = `refs/heads/${member.branch}`, head = '1'.repeat(40);
  const current = `${head}\t${ref}`;
  assert.deepEqual(leasedDelete(ref, current, head), [`--force-with-lease=${ref}:${head}`, `:${ref}`]);
  assert.equal(leasedDelete(ref, '', head), undefined);
  assert.throws(() => leasedDelete(ref, current, '2'.repeat(40)));
  assert.throws(() => leasedDelete(ref, current, ''));
  assert.throws(() => leasedDelete('refs/heads/main', `${head}\trefs/heads/main`, head));
});

test('cleanup permits a merged descendant but refuses divergent guest commits and closed PRs', async () => {
  const repo = { full_name: member.repo }, guest = '1'.repeat(40), merged = '2'.repeat(40);
  const pull = { ...member, number: 42 };
  const result = { number: 42, merged: true, merged_at: '2026-01-01', state: 'closed',
    head: { ref: member.branch, repo, sha: merged }, base: { ref: member.base, repo } };
  const compare = { merge_base_commit: { sha: guest }, behind_by: 0 };
  const app = taskApp(config, [member], async url => Response.json(url.endsWith('access_tokens') ? { token: 'test' }
    : url.endsWith(`/compare/${guest}...${merged}`) ? compare : result), () => 'signed');
  const calls = [], check = (...args) => calls.push(args);
  await app.cleanup(member.repo, guest, pull, true, check);
  compare.behind_by = 1;
  await assert.rejects(app.cleanup(member.repo, guest, pull, true, check));
  result.merged = false;
  await assert.rejects(app.cleanup(member.repo, merged, pull, true, check));
  assert.deepEqual(calls, [[member, 'test', merged, true]]);
});

test('closed is not merged; mismatched PR identity fails closed', async () => {
  const repo = { full_name: member.repo };
  const result = { number: 42, state: 'closed', base: { ref: member.base, repo }, head: { ref: member.branch, repo } };
  const app = taskApp(config, [member], async url => Response.json(url.endsWith('access_tokens') ? { token: 'token' } : result), () => 'signed');
  const pull = { ...member, number: 42 };
  assert.equal((await app.status(pull)).state, 'closed');
  Object.assign(result, { merged: true, merged_at: '2026-01-01' });
  assert.equal((await app.status(pull)).state, 'merged');
  result.head.ref = 'other';
  await assert.rejects(app.status(pull));
});
