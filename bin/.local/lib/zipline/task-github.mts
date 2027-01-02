// Host-only App authentication. The guest never supplies an API path, base,
// head, installation or credential. Only new, registered task imports opt in.
import { createSign } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { existsSync, lstatSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import type { Source } from './shared/workspace.mts';
import { githubGrant } from './shared/github.mts';

type Member = { repo: string; branch: string; base: string };
type Config = { appId: number; installations: Record<string, number> };
const configDir = `${process.env.HOME}/.config/zipline`;
const encode = (value: object) => Buffer.from(JSON.stringify(value)).toString('base64url');
function jwt(appId: number) {
  const key = `${configDir}/task-app.pem`;
  const info = lstatSync(key);
  if (!info.isFile() || info.uid !== process.getuid!() || info.mode & 0o077) throw Error('Require private task-app.pem');
  const now = Math.floor(Date.now() / 1000);
  const body = `${encode({ alg: 'RS256', typ: 'JWT' })}.${encode({ iss: appId, iat: now - 60, exp: now + 480 })}`;
  return `${body}.${createSign('RSA-SHA256').update(body).sign(readFileSync(key), 'base64url')}`;
}

type Pull = Member & { number: number };
export function taskApp(config: Config, members: Member[], send = fetch, sign = jwt, record?: (pull: Pull) => void) {
  const valid = (id: number) => Number.isSafeInteger(id) && id > 0;
  if (!valid(config.appId) || !members.length || new Set(members.map(m => m.repo)).size !== members.length)
    throw Error('Invalid task App configuration');
  for (const { repo, base, branch } of members) {
    githubGrant(repo, branch);
    githubGrant(repo, base);
    if (!valid(config.installations[repo]) || !/^agent\/[0-9a-f]{16}$/.test(branch) || branch === base)
      throw Error('Unapproved task member');
  }
  async function api(path: string, auth: string, data?: object) {
    const result = await send(`https://api.github.com${path}`, {
      method: data ? 'POST' : 'GET', redirect: 'error', signal: AbortSignal.timeout(15000),
      headers: { authorization: `Bearer ${auth}`, 'user-agent': 'zipline-task', 'content-type': 'application/json' },
      body: data && JSON.stringify(data),
    });
    if (!result.ok) throw Error(`GitHub request failed (${result.status})`);
    return result.json();
  }
  const cached = new Map<string, { value: string; until: number }>();
  async function token(repo: string, readOnly = false) {
    if (!members.some(m => m.repo === repo)) throw Error('Not a task member');
    const key = `${repo}:${readOnly}`;
    const hit = cached.get(key);
    if (hit && hit.until > Date.now()) return hit.value;
    const result = await api(`/app/installations/${config.installations[repo]}/access_tokens`, sign(config.appId), {
      repositories: [repo.split('/')[1]],
      permissions: readOnly ? { pull_requests: 'read' } : { contents: 'write', pull_requests: 'write' },
    });
    if (typeof result.token !== 'string' || !result.token) throw Error('Missing installation credential');
    cached.set(key, { value: result.token, until: Date.parse(result.expires_at) - 60000 });
    return result.token as string;
  }
  const published = new Map<string, string>();
  const pending = new Set<string>();
  async function publish(request: Request, permitted: (key: string) => boolean) {
    const denied = () => new Response('Task PR request refused', { status: 403 });
    if (request.url !== 'http://task.internal/pulls' || request.method !== 'POST') return denied();
    let lock = '';
    try {
      const raw = await request.text();
      if (raw.length > 16384) return denied();
      const { repo, title, body } = JSON.parse(raw);
      const member = members.find(m => m.repo === repo);
      if (!member || typeof title !== 'string' || !title.trim() || title.length > 200 || typeof body !== 'string') return denied();
      const { branch, base } = member;
      const key = githubGrant(repo, branch).id;
      if (!permitted(key) || pending.has(repo)) return denied();
      if (published.has(repo)) return new Response(published.get(repo));
      pending.add(repo);
      lock = repo;
      const auth = await token(repo);
      if (!permitted(key)) return denied();
      const result = await api(`/repos/${repo}/pulls`, auth, { head: branch, base, title, body });
      if (!Number.isSafeInteger(result.number) || result.number < 1) return denied();
      const url = `https://github.com/${repo}/pull/${result.number}`;
      record?.({ ...member, number: result.number });
      published.set(repo, url);
      return new Response(url);
    } catch { return denied(); }
    finally { if (lock) pending.delete(lock); }
  }
  async function status({ repo, branch, base, number }: Pull) {
    if (!members.some(m => m.repo === repo && m.base === base && m.branch === branch) ||
        !Number.isSafeInteger(number) || number < 1) throw Error('Invalid task PR');
    const pr = await api(`/repos/${repo}/pulls/${number}`, await token(repo, true));
    if (pr.number !== number || pr.base?.ref !== base || pr.head?.ref !== branch ||
        pr.base?.repo?.full_name !== repo || pr.head?.repo?.full_name !== repo) throw Error('PR identity changed');
    return { head: pr.head.sha, url: `https://github.com/${repo}/pull/${number}`,
      state: pr.merged === true && pr.merged_at ? 'merged' : pr.state === 'closed' ? 'closed' : 'open' };
  }
  // Host maintenance only. Never expose this operation through the VM broker.
  async function cleanup(repo: string, head: string, pull: Pull | undefined, remove: boolean, check = remoteBranch) {
    const member = members.find(m => m.repo === repo);
    if (!member || !/^[a-f0-9]{40}$/.test(head)) throw Error('Unknown task head');
    let merged = '';
    if (pull) {
      const result = await status(pull);
      if (pull.repo !== repo || result.state !== 'merged' || !/^[a-f0-9]{40}$/.test(result.head)) throw Error('Not merged');
      merged = result.head;
      if (head !== merged) {
        const comparison = await api(`/repos/${repo}/compare/${head}...${merged}`, await token(repo));
        if (comparison.merge_base_commit?.sha !== head || comparison.behind_by !== 0) throw Error('Unpublished guest HEAD');
      }
    }
    check(member, await token(repo), merged, remove);
  }
  return { token, publish, status, cleanup };
}

export async function checkPulls(diskId: string, id: string) {
  if (!/^[a-f0-9]{64}$/.test(diskId) || !/^[a-f0-9]{16}$/.test(id)) throw Error('Invalid task ID');
  const file = `${process.env.HOME}/.local/state/sandbox/vms/${diskId}/root.ext4.task.json`;
  if (!existsSync(file)) return [];
  const pulls: Pull[] = JSON.parse(readFileSync(file, 'utf8'));
  if (pulls.some(p => p.branch !== `agent/${id}`)) throw Error('Stale task PR records');
  const app = taskApp(JSON.parse(readFileSync(`${configDir}/task-app.json`, 'utf8')), pulls);
  return Promise.all(pulls.map(p => app.status(p)));
}

// Use a clean repository and explicit lease: REST ref deletion cannot compare
// the old SHA atomically. No checkout config, hooks or credential helpers.
export function leasedDelete(ref: string, current: string, merged: string) {
  if (!current) return;
  if (!/^refs\/heads\/agent\/[0-9a-f]{16}$/.test(ref) || !/^[0-9a-f]{40}$/.test(merged) ||
      current !== `${merged}\t${ref}`) throw Error('Remote branch changed or unaccounted for');
  return [`--force-with-lease=${ref}:${merged}`, `:${ref}`];
}

function remoteBranch({ repo, branch }: Member, token: string, merged: string, remove: boolean) {
  const cwd = mkdtempSync(`${tmpdir()}/zipline-lease-`);
  const url = `https://github.com/${repo}.git`, ref = `refs/heads/${branch}`;
  const auth = Buffer.from(`x-access-token:${token}`).toString('base64');
  const env = { PATH: '/usr/bin', HOME: cwd, GIT_CONFIG_NOSYSTEM: '1', GIT_TERMINAL_PROMPT: '0',
    GIT_CONFIG_COUNT: '1', GIT_CONFIG_KEY_0: 'http.extraHeader', GIT_CONFIG_VALUE_0: `Authorization: Basic ${auth}` };
  const git = (...args: string[]) => execFileSync('/usr/bin/git', ['-c', 'http.followRedirects=false', ...args],
    { env, cwd, encoding: 'utf8', timeout: 30000, stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  try {
    git('init', '--bare', '--template=');
    const lease = leasedDelete(ref, git('ls-remote', '--refs', url, ref), merged);
    if (remove && lease) git('push', lease[0], url, lease[1]);
  } finally { rmSync(cwd, { recursive: true, force: true }); }
}

export async function cleanupBranches(raw: string, remove: boolean) {
  const { members, pulls, heads }: { members: Member[]; pulls: Pull[]; heads: string[] } = JSON.parse(raw);
  if (!pulls.length || heads.length !== members.length || new Set(pulls.map(p => p.repo)).size !== pulls.length ||
      pulls.some(p => !members.some(m => m.repo === p.repo))) throw Error('Incomplete task PR records');
  const app = taskApp(JSON.parse(readFileSync(`${configDir}/task-app.json`, 'utf8')), members);
  for (const [i, member] of members.entries()) {
    await app.cleanup(member.repo, heads[i], pulls.find(p => p.repo === member.repo), remove);
  }
}

export function publishingFor(sources: Source[], disk: string) {
  const config = `${configDir}/task-app.json`;
  const trees = sources.filter(s => s.branch);
  const id = /^agent\/([0-9a-f]{16})$/.exec(trees[0]?.branch ?? '')?.[1];
  if (!id || !existsSync(config)) return;
  const file = `${process.env.HOME}/.local/state/zipline/tasks/${id}.json`;
  if (!existsSync(file)) return;
  const task = JSON.parse(readFileSync(file, 'utf8'));
  if (task.id !== id || task.state !== 'provisioning' || task.trees.length !== trees.length) return;
  const settings: Config = JSON.parse(readFileSync(config, 'utf8'));
  if (trees.some(s => !s.repo || !settings.installations[s.repo])) return;
  const pulls: Pull[] = [];
  return taskApp(settings, trees.map(source => {
    const tree = task.trees.find((t: { worktree_dir: string }) => t.worktree_dir === source.path);
    if (!tree || source.branch !== `agent/${id}`) throw Error('Unexpected task source');
    return { repo: source.repo, branch: source.branch, base: tree.base };
  }), fetch, jwt, pull => {
    const next = [...pulls, pull];
    writeFileSync(`${disk}.task.tmp`, JSON.stringify(next), { mode: 0o600, flush: true });
    renameSync(`${disk}.task.tmp`, `${disk}.task.json`);
    pulls.push(pull);
  });
}
