// Host-only policy for one controller. No guest mount, TCP listener or guest
// authority to change grants. Only exact origins are logged, never URL paths.
import { createServer } from 'node:http';
import { BlockList } from 'node:net';
import { networkInterfaces } from 'node:os';
import { existsSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { once } from 'node:events';
import { githubHooks } from './vm-github.mjs';
import { browserHook, clipboardHook } from './vm-desktop.mjs';

function origin(value) {
  const url = new URL(value);
  if (!['https:', 'http:'].includes(url.protocol) || url.username || url.password ||
      !/^[a-z0-9._-]{1,253}$/.test(url.hostname)) return null;
  return url.origin;
}

// In addition to Gondolin's internal ranges, exclude local interfaces even
// when the workstation has globally routed addresses. Refresh on each dial.
const reserved = new BlockList();
for (const [address, prefix] of [['192.0.2.0', 24], ['198.51.100.0', 24], ['203.0.113.0', 24],
  ['198.18.0.0', 15], ['224.0.0.0', 3]]) reserved.addSubnet(address, prefix);
reserved.addSubnet('2001:db8::', 32, 'ipv6');

export function networkPolicy(sources, file, { interfaces = networkInterfaces, attached = () => false } = {}) {
  const repos = sources.filter(s => s.repo);
  const git = repos.length ? githubHooks(repos) : null;
  const browse = browserHook(repos);
  const copy = clipboardHook(attached);
  const gitKeys = new Set(repos.map(s => `git:${s.repo}:${s.branch}`));
  const blocked = new Map();
  const grants = new Map();
  function validate(key) {
    if (typeof key !== 'string' || !(key === 'web' || gitKeys.has(key) || origin(key) === key)) {
      throw new Error('Invalid grant');
    }
  }
  if (existsSync(file)) {
    const saved = JSON.parse(readFileSync(file, 'utf8'));
    if (JSON.stringify(saved.sources) !== JSON.stringify(sources)) throw new Error('VM network grant identity changed');
    for (const key of saved.keys) {
      validate(key);
      grants.set(key, 'always');
    }
  }
  function change(key, action) {
    validate(key);
    if (!['session', 'always', 'revoke'].includes(action)) throw new Error('Invalid action');
    if (action === 'always' || grants.get(key) === 'always') {
      const keys = [...grants.keys()].filter(k => k !== key && grants.get(k) === 'always');
      if (action === 'always') keys.push(key);
      writeFileSync(`${file}.tmp`, JSON.stringify({ sources, keys }), { mode: 0o600 });
      renameSync(`${file}.tmp`, file);
    }
    if (action === 'revoke') grants.delete(key);
    else grants.set(key, action);
    blocked.delete(key);
  }
  function permitted(key) {
    return grants.has(key) || (!gitKeys.has(key) && grants.has('web'));
  }
  function check(request) {
    const key = git?.grantFor(request.url) ?? origin(request.url);
    if (!key) return false;
    if (permitted(key)) return true;
    const count = (blocked.get(key)?.count ?? 0) + 1;
    blocked.delete(key);
    blocked.set(key, { count, time: new Date().toISOString().slice(11, 19),
      method: /^(GET|HEAD|POST|PUT|DELETE|PATCH|OPTIONS)$/.test(request.method) ? request.method : 'OTHER' });
    if (blocked.size > 64) blocked.delete(blocked.keys().next().value);
    return false;
  }
  function list() {
    const keys = new Set([...blocked.keys()].reverse().concat([...grants.keys()], [...gitKeys], 'web'));
    return [...keys].map(key => ({ key, grant: grants.get(key) ?? '',
      denied: permitted(key) ? undefined : blocked.get(key) }));
  }
  // Gondolin 0.15 may prefetch DNS concurrently with onRequest. Its native
  // list gates that lookup; the JS hooks still enforce scheme, port and Git.
  // Git-only requests terminate in onRequest, never in native web egress.
  function hosts() {
    if (grants.has('web')) return ['*'];
    return [...new Set([...grants.keys()].filter(key => !gitKeys.has(key)).map(key => new URL(key).hostname))];
  }
  return { list, change, hosts, hooks: {
    // A synthetic response from onRequest can bypass isRequestAllowed.
    // Check here too, before the host can obtain any credentials.
    async onRequest(request) {
      const { hostname } = new URL(request.url);
      if (hostname === 'browser.internal') return browse(request);
      if (hostname === 'clipboard.internal') return copy(request);
      if (!check(request)) return new Response('Zipline: blocked. Select the VM in the host picker and press Ctrl-E.\n', { status: 403 });
      if (git?.grantFor(request.url)) return git.onRequest(request);
    },
    isRequestAllowed: check,
    // Recheck at connection time as well (including redirect destinations).
    // Git-only permissions terminate inside onRequest, never in general egress.
    isIpAllowed({ protocol, hostname, port, ip, family }) {
      if (protocol !== 'https' && protocol !== 'http') return false;
      const key = origin(`${protocol}://${hostname}:${port}`);
      if (!key || !permitted(key) || !ip) return false;
      const type = family === 6 ? 'ipv6' : 'ipv4';
      if (reserved.check(ip, type)) return false;
      const local = new BlockList();
      for (const entry of Object.values(interfaces()).flat()) {
        local.addAddress(entry.address, entry.family.toLowerCase());
      }
      return !local.check(ip, type);
    },
  } };
}

// Gondolin 0.15 exposes policy_update to its SDK for secret changes, but not
// yet for live host lists. Require the native rules and an acknowledged update.
// Never keep a VM running with an uncertain (possibly stale) DNS permission.
export function liveNetwork(vm, policy, fatal) {
  const { transport, nativeNetwork } = vm.server;
  const base = nativeNetwork?.net?.config?.policy;
  if (!base?.rules?.block_internal_ranges || base.allow_websockets !== false ||
      JSON.stringify(base.rules.allowed_hosts) !== JSON.stringify(policy.hosts()) || !transport?.request) {
    throw new Error('Gondolin native DNS policy unavailable');
  }
  let pending = false;
  return { list: policy.list, async change(key, action) {
    if (pending) throw new Error('Network update in progress');
    const before = policy.hosts();
    policy.change(key, action);
    const hosts = policy.hosts();
    if (JSON.stringify(before) === JSON.stringify(hosts)) return;
    pending = true;
    const timer = setTimeout(fatal, 5000);
    try {
      await transport.request('policy_update', { policy: {
        ...base, rules: { ...base.rules, allowed_hosts: hosts },
      } });
      pending = false;
    } catch (error) {
      fatal();
      throw error;
    } finally {
      clearTimeout(timer);
    }
  } };
}

// A new random socket name per launch prevents stale menus from granting a
// replacement VM access. Only the owning host user can traverse its directory.
export async function listenNetwork(policy, path, ingress, refreshConfig) {
  const server = createServer(async (req, res) => {
    res.setHeader('Content-Type', 'application/json');
    try {
      const url = new URL(req.url, 'http://localhost');
      if (req.method === 'GET' && url.pathname === '/lan') {
        return res.end(JSON.stringify(ingress.networks()));
      }
      if (req.method === 'POST' && url.pathname === '/profile') {
        try {
          await refreshConfig();
          return res.writeHead(204).end();
        } catch (error) {
          console.warn('Zipline: live configuration refresh failed', error);
          return res.writeHead(500).end();
        }
      }
      if (req.method === 'POST') {
        const key = url.searchParams.get('key');
        const action = url.searchParams.get('action');
        if (key?.startsWith('port:')) await ingress.change(key.slice(5), action);
        else await policy.change(key, action);
      } else if (req.method !== 'GET') throw new Error('Bad method');
      res.end(JSON.stringify([...policy.list(), ...ingress.list()]));
    } catch (error) {
      if (error.code === 'EADDRINUSE') return res.writeHead(409).end('Host port already in use');
      res.writeHead(400).end('Invalid network grant or could not save policy');
    }
  });
  server.listen(path);
  await once(server, 'listening');
  return server;
}
