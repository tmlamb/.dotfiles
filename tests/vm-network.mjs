import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createRequire } from 'node:module';
import test from 'node:test';
import { networkPolicy } from '../bin/.local/lib/zipline/vm-network.mts';
import { liveNetwork } from '../bin/.local/lib/zipline/vm-gondolin.mts';
import { browserHook, clipboardHook } from '../bin/.local/lib/zipline/vm-desktop.mts';

const sources = [{ repo: 'fixture/private', branch: 'topic', identity: 'abc' }];
function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'zipline-policy-'));
  t.after(() => rmSync(dir, { recursive: true }));
  return join(dir, 'network.json');
}

test('browser bridge accepts Rhubarb navigation only and limits launches per VM', async () => {
  const endpoint = 'http://browser.internal/open';
  const root = 'https://github.com/fixture/private';
  const post = body => new Request(endpoint, { method: 'POST', body });
  const opened = [];
  const launch = url => opened.push(url);
  const browse = browserHook(sources, launch);
  assert.equal((await browse(new Request(endpoint))).status, 403);
  for (const url of ['file:///etc/passwd', 'http://127.0.0.1/', 'https://github.com@evil.test/fixture/private',
    'http://github.com/fixture/private', `${root}2`, `${root}/settings`, `${root}/blob/main/../x`,
    `${root}/tree/%2e%2e`, `${root}/blob/main/a%2fb`, `${root}/blob/main/%`, `${root}/commit/x?redirect=foo`,
    `${root}/tree/main#other`, `${root}/tree/main\n`, `${root}/blob/${'x'.repeat(4096)}`]) {
    assert.ok((await browse(post(url))).status >= 400, url);
  }
  assert.deepEqual(opened, []);
  const link = `${root}/blob/topic/a%20b.md?plain=1#L2-L8`;
  assert.equal((await browse(post(link))).status, 204);
  assert.equal((await browse(post(root))).status, 429);
  assert.deepEqual(opened, [link]);
  for (const path of ['', '/tree/main', '/commit/abc', '/commits/topic', '/releases/tag/v1']) {
    assert.equal((await browserHook(sources, launch)(post(root + path))).status, 204);
  }
});

test('clipboard writes are bounded, write-only and require an attached client', async () => {
  const endpoint = 'http://clipboard.internal/copy';
  const post = body => new Request(endpoint, { method: 'POST', body });
  const writes = [];
  const record = value => writes.push(value);
  const copy = clipboardHook(() => true, record);
  assert.equal((await clipboardHook(() => false, record)(post('detached'))).status, 502);
  assert.equal((await copy(new Request(endpoint))).status, 403);
  for (const body of ['', 'a\0b', Uint8Array.of(255), 'x'.repeat(1024 * 1024 + 1)]) {
    assert.ok((await copy(post(body))).status >= 400);
  }
  const text = 'αβ\n\tline two\n';
  assert.equal((await copy(post(text))).status, 204);
  assert.equal((await copy(post('spam'))).status, 429);
  assert.deepEqual(writes, [text]);
});

test('the browser endpoint stays synthetic even under a web grant', async t => {
  const policy = networkPolicy([], fixture(t));
  policy.change('web', 'session');
  for (const path of ['/open', '/other']) {
    const request = new Request(`http://browser.internal${path}`, { method: 'POST', body: 'https://github.com/fixture/private' });
    assert.equal((await policy.hooks.onRequest(request)).status, 403);
  }
});

test('denials are bounded and do not store paths, queries or headers', async t => {
  const policy = networkPolicy([], fixture(t));
  for (let i = 0; i < 100; i++) {
    const request = new Request(`https://${i}.example.org/secret?secret`, { headers: { authorization: 'secret' } });
    assert.equal((await policy.hooks.onRequest(request)).status, 403);
  }
  assert.equal(policy.hooks.isRequestAllowed(new Request('https://99.example.org/secret')), false);
  const rows = policy.list();
  assert.equal(rows.filter(row => row.denied).length, 64);
  assert.equal(rows[0].key, 'https://99.example.org');
  assert.equal(rows[0].denied.count, 2);
  assert.doesNotMatch(JSON.stringify(rows), /secret/);
});

test('exact scheme, host and port, with separate workspace and session lifetimes', t => {
  const file = fixture(t);
  const policy = networkPolicy(sources, file);
  const allowed = url => policy.hooks.isRequestAllowed(new Request(url));
  for (const key of ['*', 'https://*.example.org', 'https://example.org/path', 'https://user@example.org', 'file:///tmp', 'git:fixture/private:main']) {
    assert.throws(() => policy.change(key, 'always'));
  }
  const target = { hostname: 'example.org', protocol: 'https', port: 443, ip: '8.8.8.8', family: 4 };
  assert.equal(policy.hooks.isIpAllowed(target), false);
  policy.change('https://example.org', 'always');
  assert.equal(policy.hooks.isIpAllowed(target), true);
  assert.equal(policy.hooks.isIpAllowed({ ...target, port: 8443 }), false);
  assert.equal(policy.hooks.isIpAllowed({ ...target, hostname: 'elsewhere.test' }), false);
  assert.ok(allowed('https://example.org/a'));
  for (const url of ['http://example.org', 'https://sub.example.org', 'https://example.org:444', 'https://example.org.attacker.test']) {
    assert.equal(allowed(url), false);
  }
  policy.change('web', 'session');
  assert.ok(allowed('https://elsewhere.test'));
  assert.throws(() => networkPolicy([{ ...sources[0], identity: 'changed' }], file));
  const reopened = networkPolicy(sources, file);
  assert.deepEqual(reopened.list().filter(row => row.grant).map(row => row.key), ['https://example.org']);
  reopened.change('https://example.org', 'revoke');
  assert.ok(!networkPolicy(sources, file).list().some(row => row.grant));
});

test('native DNS list follows live grants; missing or failed policy transport fails closed', async t => {
  const policy = networkPolicy(sources, fixture(t));
  const updates = [];
  let stopped = false;
  const fatal = () => { stopped = true; };
  const base = { allow_websockets: false, rules: { block_internal_ranges: true, allowed_hosts: [] } };
  const server = { nativeNetwork: { net: { config: { policy: base } } } };
  assert.throws(() => liveNetwork({ server }, policy, fatal));
  server.transport = { async request(method, { policy }) {
    assert.equal(method, 'policy_update');
    assert.equal(policy.allow_websockets, false);
    assert.equal(policy.rules.block_internal_ranges, true);
    updates.push(policy.rules.allowed_hosts);
  } };
  const menu = liveNetwork({ server }, policy, fatal);
  await menu.change('git:fixture/private:topic', 'session');
  await menu.change('https://example.org', 'always');
  await menu.change('http://example.org:8080', 'session');
  await menu.change('web', 'session');
  await menu.change('web', 'revoke');
  await menu.change('https://example.org', 'revoke');
  assert.deepEqual(updates, [['example.org'], ['*'], ['example.org']]);
  assert.equal(stopped, false);
  server.transport.request = async () => { throw new Error('transport lost'); };
  await assert.rejects(menu.change('http://example.org:8080', 'revoke'), /transport lost/);
  assert.equal(stopped, true);
  await assert.rejects(menu.change('web', 'session'), /in progress/);
});

test('unacknowledged permanent grants never survive restart; revocations do', async t => {
  for (const action of ['always', 'revoke']) {
    const file = fixture(t);
    const policy = networkPolicy(sources, file);
    if (action === 'revoke') policy.change('web', 'always');
    let stopped = false;
    const base = { allow_websockets: false, rules: { block_internal_ranges: true, allowed_hosts: policy.hosts() } };
    const server = { nativeNetwork: { net: { config: { policy: base } } }, transport: {
      request: async () => {
        assert.deepEqual(policy.hosts(), []);
        assert.deepEqual(networkPolicy(sources, file).hosts(), []);
        throw new Error('not acknowledged');
      },
    } };
    const menu = liveNetwork({ server }, policy, () => { stopped = true; });
    await assert.rejects(menu.change('web', action), /not acknowledged/);
    assert.equal(stopped, true);
    assert.deepEqual(networkPolicy(sources, file).hosts(), []);
  }
});

test('failed grant publication after native acknowledgement stops the VM without enabling access', async t => {
  const file = fixture(t);
  mkdirSync(`${file}.tmp`);
  const policy = networkPolicy(sources, file);
  const base = { allow_websockets: false, rules: { block_internal_ranges: true, allowed_hosts: [] } };
  let stopped = false;
  const server = { nativeNetwork: { net: { config: { policy: base } } }, transport: { async request() {} } };
  const menu = liveNetwork({ server }, policy, () => { stopped = true; });
  await assert.rejects(menu.change('web', 'always'), { code: 'EISDIR' });
  assert.equal(stopped, true);
  assert.deepEqual(policy.hosts(), []);
  assert.deepEqual(networkPolicy(sources, file).hosts(), []);
});

test('web grant excludes globally addressed workstation interfaces, including later changes', t => {
  const addresses = [];
  const policy = networkPolicy([], fixture(t), { interfaces: () => ({ fixture: addresses }) });
  policy.change('web', 'session');
  const allowed = ip => policy.hooks.isIpAllowed({ hostname: 'example.org', ip,
    family: ip.includes(':') ? 6 : 4, protocol: 'https', port: 443 });
  assert.equal(allowed('8.8.8.8'), true);
  addresses.push({ address: '8.8.8.8', family: 'IPv4' }, { address: '2001:4860:4860::8888', family: 'IPv6' });
  for (const ip of ['8.8.8.8', '::ffff:8.8.8.8', '2001:4860:4860::8888', '192.0.2.1', '224.0.0.1']) {
    assert.equal(allowed(ip), false);
  }
});

// Installed runtime only. Feed synthetic resolver results to the actual IP
// policy without attempting connections to any real workstation service.
test('Gondolin blocks internal destinations even with a broad web grant', { skip: !process.env.ZIPLINE_TEST_RUNTIME }, async t => {
  const resolve = createRequire(join(process.env.ZIPLINE_TEST_RUNTIME, 'package.json')).resolve;
  const { createHttpHooks } = await import(resolve('@earendil-works/gondolin'));
  const policy = networkPolicy([], fixture(t));
  const { httpHooks } = createHttpHooks({ blockInternalRanges: true, isIpAllowed: policy.hooks.isIpAllowed });
  const allowed = ip => httpHooks.isIpAllowed({ hostname: 'example.org', ip, family: ip.includes(':') ? 6 : 4, protocol: 'https', port: 443 });
  assert.equal(await allowed('8.8.8.8'), false);
  policy.change('web', 'session');
  assert.equal(await allowed('8.8.8.8'), true);
  for (const ip of ['127.0.0.1', '10.1.2.3', '192.168.1.1', '169.254.169.254', '172.16.0.1', '100.64.0.1', '::1', 'fc00::1', 'fe80::1', '::ffff:127.0.0.1', '64:ff9b::a9fe:a9fe']) {
    assert.equal(await allowed(ip), false);
  }
});

test('web access does not authorize Git credentials; Git does not authorize web', async t => {
  const policy = networkPolicy(sources, fixture(t));
  const git = new Request('https://github.com/fixture/private.git/info/refs?service=git-upload-pack');
  const key = 'git:fixture/private:topic';
  for (const grant of ['https://github.com', 'web']) {
    policy.change(grant, 'session');
    assert.equal((await policy.hooks.onRequest(git)).status, 403);
    assert.equal(policy.list()[0].key, key);
    policy.change(grant, 'revoke');
  }
  policy.change(key, 'session');
  assert.ok(policy.hooks.isRequestAllowed(git));
  assert.equal(policy.hooks.isIpAllowed({ hostname: 'github.com', protocol: 'https', port: 443 }), false);
  assert.equal(policy.hooks.isRequestAllowed(new Request('https://github.com/fixture/other.git/info/refs?service=git-upload-pack')), false);
  assert.equal(policy.hooks.isRequestAllowed(new Request('https://github.com/fixture/private')), false);
  policy.change(key, 'revoke');
  assert.equal((await policy.hooks.onRequest(git)).status, 403);
});
