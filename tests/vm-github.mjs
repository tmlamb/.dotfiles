import assert from 'node:assert/strict';
import test from 'node:test';
import { allowedUpdate, githubHooks } from '../bin/.local/lib/zipline/vm-github.mts';

const branch = 'release/one';
const grants = [{ repo: 'fixture/private', branch }];
const base = 'https://github.com/fixture/private.git';
const receive = `${base}/git-receive-pack`;
const post = (body, headers) => new Request(receive, {
  method: 'POST', headers: { 'content-type': 'application/x-git-receive-pack-request', ...headers }, body,
});
function packet(ref = `refs/heads/${branch}`, oid = '1'.repeat(40), caps = 'report-status-v2 agent=git/2.52.1') {
  const command = `${'0'.repeat(40)} ${oid} ${ref}\0 ${caps}\n`;
  return (Buffer.byteLength(command) + 4).toString(16).padStart(4, '0') + command;
}
const valid = Buffer.from(`${packet()}0000PACK`);

test('one exact branch update, with no additional commands, deletions or push options', () => {
  assert.ok(allowedUpdate(valid, branch));
  for (const command of [
    packet('refs/heads/main'), packet('refs/heads/release/one-extra'), packet('refs/tags/release/one'),
    packet(undefined, '0'.repeat(40)), packet() + packet('refs/heads/main'),
    packet(undefined, undefined, 'push-options'), packet('refs/heads/release/one\nother'),
    packet('refs/heads/release/one\0fake'), '0000', 'ffff', '0001', 'xxx1',
  ]) assert.equal(allowedUpdate(Buffer.from(`${command}0000PACK`), branch), false);
  assert.equal(allowedUpdate(valid.subarray(0, -5), branch), false);
});

test('no authentication outside pinned Git paths or for malformed pushes', async () => {
  let calls = 0;
  const hooks = githubHooks(grants, { token: () => { calls++; throw Error('do not call'); } });
  for (const url of [
    'https://api.github.com/repos/fixture/private', 'https://github.com/fixture/other.git/info/refs?service=git-upload-pack',
    `${base}/info/refs?service=git-upload-pack&extra`, `${base}/hooks`,
    'http://github.com/fixture/private.git/info/refs?service=git-receive-pack',
    'https://github.com.example.org/fixture/private.git/info/refs?service=git-upload-pack',
  ]) assert.equal(await hooks.onRequest(new Request(url)), undefined);
  for (const request of [new Request(receive), post('bad'), post(valid, { 'content-encoding': 'gzip' }),
    post(valid, { 'content-type': 'text/plain' }), post(`${packet('refs/heads/other')}0000`)]) {
    assert.equal((await hooks.onRequest(request)).status, 403);
  }
  assert.equal((await hooks.onRequest(post('0000'))).status, 200);
  assert.equal(calls, 0);
});

test('only the upstream gets credentials; request and response headers are rebuilt', async () => {
  const calls = [];
  const hooks = githubHooks(grants, {
    token: () => 'fake-host-token',
    send: (url, options) => {
      calls.push([url, options]);
      return new Response('ok', { headers: { 'content-type': 'application/x-git-receive-pack-result', 'set-cookie': 'private' } });
    },
  });
  const response = await hooks.onRequest(post(valid, { authorization: 'guest', cookie: 'guest', 'x-extra': 'guest' }));
  assert.equal(await response.text(), 'ok');
  assert.equal(response.headers.get('set-cookie'), null);
  const [[url, { headers, redirect, body }]] = calls;
  assert.equal(url, receive);
  assert.equal(redirect, 'error');
  assert.equal(headers.authorization, `Basic ${Buffer.from('x-access-token:fake-host-token').toString('base64')}`);
  assert.equal(headers.cookie, undefined);
  assert.equal(headers['x-extra'], undefined);
  assert.deepEqual(body, valid);
});

test('credential failures and non-Git upstream responses are not exposed', async () => {
  for (const options of [
    { token: () => { throw Error('private'); } },
    { token: () => 'test', send: () => { throw Error('private'); } },
    { token: () => 'test', send: () => new Response('private', { status: 302 }) },
  ]) {
    const response = await githubHooks(grants, options).onRequest(post(valid));
    assert.equal(response.ok, false);
    assert.doesNotMatch(await response.text(), /private/);
  }
});
