// Loaded only by the disposable VM test controller. Use the real Git HTTP
// server locally instead of contacting GitHub or reading the user's login.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { dirname } from 'node:path';
import { githubHooks as hooks } from './policy.mts';

export function githubHooks(grants) {
  assert.equal(grants.length, 1);
  assert.equal(grants[0].repo, 'fixture/private');
  assert.equal(grants[0].branch, 'topic');
  return hooks(grants, {
    token: async () => 'fixture-only',
    send(url, { method, headers, body, redirect }) {
      const u = new URL(url);
      assert.equal(u.origin, 'https://github.com');
      assert.equal(redirect, 'error');
      assert.equal(headers.authorization, `Basic ${Buffer.from('x-access-token:fixture-only').toString('base64')}`);
      const result = execFileSync('/usr/bin/git', ['http-backend'], {
        env: {
          PATH: '/usr/bin', GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: '/dev/null',
          GIT_PROJECT_ROOT: dirname(process.argv[4]), GIT_HTTP_EXPORT_ALL: '1',
          PATH_INFO: u.pathname, QUERY_STRING: u.search.slice(1), REQUEST_METHOD: method,
          REMOTE_USER: 'fixture', CONTENT_TYPE: headers['content-type'] ?? '',
          CONTENT_LENGTH: String(body?.length ?? 0),
        },
        input: body, timeout: 10000, maxBuffer: 8 * 1024 * 1024,
      });
      const split = result.indexOf('\r\n\r\n');
      assert.ok(split > 0);
      const type = result.subarray(0, split).toString().match(/Content-Type: ([^\r\n]+)/i)[1];
      return new Response(result.subarray(split + 4), { headers: { 'content-type': type } });
    },
  });
}
