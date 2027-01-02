// Host-only policy for one controller. No guest mount, TCP listener or guest
// authority to change grants. Only exact origins are logged, never URL paths.
import type { Source } from './shared/workspace.mts';
import { BlockList } from 'node:net';
import { networkInterfaces } from 'node:os';
import { existsSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { githubHooks } from './vm-github.mts';
import { browserHook, clipboardHook } from './vm-desktop.mts';

import type { taskApp } from './task-github.mts';
interface NetworkOptions { interfaces?: typeof networkInterfaces; attached?: () => boolean; app?: ReturnType<typeof taskApp> }
interface Dial { protocol: string; hostname: string; port: number; ip: string; family: number }
type Grant = 'session' | 'always';
export type NetworkPolicy = ReturnType<typeof networkPolicy>;

function origin(value: string) {
  const url = new URL(value);
  if (!['https:', 'http:'].includes(url.protocol) || url.username || url.password ||
      !/^[a-z0-9._-]{1,253}$/.test(url.hostname)) return null;
  return url.origin;
}

// In addition to Gondolin's internal ranges, exclude local interfaces even
// when the workstation has globally routed addresses. Refresh on each dial.
const reserved = new BlockList();
for (const [address, prefix] of [['192.0.2.0', 24], ['198.51.100.0', 24], ['203.0.113.0', 24],
  ['198.18.0.0', 15], ['224.0.0.0', 3]] as const) reserved.addSubnet(address, prefix);
reserved.addSubnet('2001:db8::', 32, 'ipv6');

export function networkPolicy(sources: Source[], file: string, { interfaces = networkInterfaces, attached = () => false, app }: NetworkOptions = {}) {
  const repos = sources.filter(s => s.repo);
  const git = repos.length ? githubHooks(repos, { token: app?.token }) : null;
  const browse = browserHook(repos);
  const copy = clipboardHook(attached);
  const gitKeys = new Set(repos.map(s => `git:${s.repo}:${s.branch}`));
  const blocked = new Map<string, { count: number; time: string; method: string }>();
  let grants = new Map<string, Grant>();
  if (app) for (const key of gitKeys) grants.set(key, 'session');
  function validate(key: unknown): asserts key is string {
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
  function propose(key: string, action: string) {
    validate(key);
    if (action !== 'always' && action !== 'session' && action !== 'revoke') throw new Error('Invalid action');
    const next = new Map(grants);
    if (action === 'revoke') next.delete(key);
    else next.set(key, action);
    const persistent = (action === 'always') !== (grants.get(key) === 'always');
    return { hosts: hosts(next), commit() {
      if (persistent) {
        const keys = [...next.keys()].filter(k => next.get(k) === 'always');
        writeFileSync(`${file}.tmp`, JSON.stringify({ sources, keys }), { mode: 0o600, flush: true });
        renameSync(`${file}.tmp`, file);
      }
      grants = next;
      blocked.delete(key);
    } };
  }
  function change(key: string, action: string) {
    propose(key, action).commit();
  }
  function permitted(key: string) {
    return grants.has(key) || (!gitKeys.has(key) && grants.has('web'));
  }
  function check(request: Request) {
    const key = git?.grantFor(request.url) ?? origin(request.url);
    if (!key) return false;
    if (permitted(key)) return true;
    const count = (blocked.get(key)?.count ?? 0) + 1;
    blocked.delete(key);
    blocked.set(key, { count, time: new Date().toISOString().slice(11, 19),
      method: /^(GET|HEAD|POST|PUT|DELETE|PATCH|OPTIONS)$/.test(request.method) ? request.method : 'OTHER' });
    if (blocked.size > 64) blocked.delete(blocked.keys().next().value!);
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
  function hosts(state = grants) {
    if (state.has('web')) return ['*'];
    return [...new Set([...state.keys()].filter(key => !gitKeys.has(key)).map(key => new URL(key).hostname))];
  }
  return { list, propose, change, hosts, hooks: {
    // A synthetic response from onRequest can bypass isRequestAllowed.
    // Check here too, before the host can obtain any credentials.
    async onRequest(request: Request) {
      const { hostname } = new URL(request.url);
      if (hostname === 'task.internal') return app ? app.publish(request, permitted) : new Response(null, { status: 403 });
      if (hostname === 'browser.internal') return browse(request);
      if (hostname === 'clipboard.internal') return copy(request);
      if (!check(request)) return new Response('Zipline: blocked. Select the VM in the host picker and press Ctrl-E.\n', { status: 403 });
      if (git?.grantFor(request.url)) return git.onRequest(request);
    },
    isRequestAllowed: check,
    // Recheck at connection time as well (including redirect destinations).
    // Git-only permissions terminate inside onRequest, never in general egress.
    isIpAllowed({ protocol, hostname, port, ip, family }: Dial) {
      if (protocol !== 'https' && protocol !== 'http') return false;
      const key = origin(`${protocol}://${hostname}:${port}`);
      if (!key || !permitted(key) || !ip) return false;
      const type = family === 6 ? 'ipv6' : 'ipv4';
      if (reserved.check(ip, type)) return false;
      const local = new BlockList();
      for (const entry of Object.values(interfaces()).flat()) {
        if (entry) local.addAddress(entry.address, entry.family === 'IPv6' ? 'ipv6' : 'ipv4');
      }
      return !local.check(ip, type);
    },
  } };
}
