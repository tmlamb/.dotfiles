// Normal Git smart HTTPS, with a host-only credential on four exact URLs.
// Never pass through guest headers, cookies, redirects or a guest-chosen URL.
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const run = promisify(execFile);
async function githubToken() {
  const { stdout } = await run('/usr/bin/gh', ['auth', 'token', '--hostname', 'github.com'], {
    cwd: '/', timeout: 10000, maxBuffer: 8192,
    env: { HOME: process.env.HOME, PATH: '/usr/bin', GH_PROMPT_DISABLED: '1',
      DBUS_SESSION_BUS_ADDRESS: `unix:path=${process.env.XDG_RUNTIME_DIR}/bus` },
  });
  if (!stdout.trim()) throw new Error('Missing GitHub login');
  return stdout.trim();
}

// receive-pack v0: one pkt-line with old/new OIDs and the destination,
// optional capabilities, a flush packet, then pack data. Reject other forms
// rather than guessing. Force and ordinary updates look identical here;
// GitHub rulesets must enforce fast-forwards, reviews and protected branches.
export function allowedUpdate(body: Buffer, branch: string) {
  const prefix = body.subarray(0, 4).toString('latin1');
  if (!/^[0-9a-fA-F]{4}$/.test(prefix)) return false;
  const end = parseInt(prefix, 16);
  if (end < 4 || end > 65520 || body.subarray(end, end + 4).toString('latin1') !== '0000') return false;
  const line = body.subarray(4, end).toString('latin1');
  const update = /^[0-9a-f]{40} ([0-9a-f]{40}) (refs\/heads\/[^\0\s]+)(?:\0([ -~]*))?\n?$/.exec(line);
  if (!update || /^0+$/.test(update[1]) || update[3]?.includes('push-options')) return false;
  return Buffer.from(update[2], 'latin1').equals(Buffer.from(`refs/heads/${branch}`));
}

interface Route { method: 'GET' | 'POST'; service: string; branch: string; grant: string }
export function githubHooks(grants: { repo: string; branch: string | null }[], { token = githubToken, send = fetch } = {}) {
  const routes = new Map<string, Route>();
  for (const { repo, branch } of grants) {
    if (!/^[\w-]+\/[\w.-]+$/.test(repo) || /^\.+$/.test(repo.split('/')[1]) || !branch) {
      throw new Error('Invalid GitHub workspace grant');
    }
    const grant = `git:${repo}:${branch}`;
    for (const service of ['git-upload-pack', 'git-receive-pack']) {
      const base = `https://github.com/${repo}.git`;
      routes.set(`${base}/info/refs?service=${service}`, { method: 'GET', service, branch, grant });
      routes.set(`${base}/${service}`, { method: 'POST', service, branch, grant });
    }
  }
  return { grantFor: (url: string) => routes.get(url)?.grant, async onRequest(request: Request) {
    const route = routes.get(request.url);
    if (!route) return; // Ordinary mediated web traffic gets no credentials.
    const { method, service, branch } = route;
    const denied = (message: string) => new Response(`Zipline: ${message}\n`, { status: 403 });
    if (request.method !== method) return denied('unsupported Git request');
    const headers: Record<string, string> = { 'user-agent': 'git/zipline', 'accept-encoding': 'identity' };
    const encoding = request.headers.get('content-encoding');
    if (encoding) {
      if (service !== 'git-upload-pack' || method !== 'POST' || encoding !== 'gzip') return denied('unsupported Git encoding');
      headers['content-encoding'] = 'gzip';
    }
    let body;
    if (method === 'POST') {
      headers['content-type'] = `application/x-${service}-request`;
      if (request.headers.get('content-type') !== headers['content-type']) return denied('unsupported Git content type');
      body = Buffer.from(await request.arrayBuffer());
      // Before a chunked push Git sends a flush-only auth probe. Answer it
      // locally; only the subsequent, fully checked request can reach GitHub.
      if (service === 'git-receive-pack' && body.equals(Buffer.from('0000'))) {
        return new Response(null, { headers: { 'content-type': 'application/x-git-receive-pack-result' } });
      }
      if (service === 'git-receive-pack' && !allowedUpdate(body, branch)) {
        return denied(`only a single update to refs/heads/${branch} is allowed; no deletions or tags`);
      }
    }
    try {
      const auth = Buffer.from(`x-access-token:${await token()}`).toString('base64');
      headers.authorization = `Basic ${auth}`;
    } catch {
      return denied('GitHub login unavailable. Run gh auth login on the host');
    }
    try {
      const result = await send(request.url, { method, headers, body, redirect: 'error', signal: AbortSignal.timeout(120000) });
      const type = `application/x-${service}-${method === 'GET' ? 'advertisement' : 'result'}`;
      if (result.status !== 200 || result.headers.get('content-type') !== type) {
        await result.body?.cancel();
        return denied(`GitHub refused ${service} (HTTP ${result.status}); check the host account and repository permissions`);
      }
      return new Response(result.body, { headers: { 'content-type': type, 'cache-control': 'no-store' } });
    } catch {
      return new Response('Zipline: GitHub transport failed\n', { status: 502 });
    }
  } };
}
