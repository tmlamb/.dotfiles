import { lstatSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { createHash } from 'node:crypto';

export function record(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}
function text(value: unknown): value is string {
  return typeof value === 'string' && value.length > 0 && !/[\x00-\x1f\x7f]/.test(value);
}
function absolute(value: unknown): value is string {
  return text(value) && value.startsWith('/') && value.length > 1 && !value.split('/').includes('..');
}

interface CommonScope {
  backend: 'vm';
  profile?: 'lab';
  workspaces: string;
  selected: string;
  context: string;
  worktrees: string[];
}
interface DirectoryPolicy {
  class: 'development'; access: 'read-write'; agent: 'on' | 'off'; approval: false;
}
export type Scope = CommonScope & (
  | { kind: 'directory'; policy: DirectoryPolicy }
  | { kind?: undefined; policy?: undefined }
);
export interface Source { path: string; identity: string; repo: string; branch: string | null }

// paths.mts validates filesystem ownership and Git registrations. Check the wire
// format separately before using any of it to construct a VM or select a disk.
export function parseScope(raw: string): Scope {
  const s: unknown = JSON.parse(raw);
  if (!record(s) || s.backend !== 'vm' || (s.profile !== undefined && s.profile !== 'lab') ||
      'network' in s || !absolute(s.workspaces) || !absolute(s.selected) ||
      !(s.context === '' || absolute(s.context)) || !Array.isArray(s.worktrees) || !s.worktrees.every(absolute)) {
    throw new Error('Invalid workspace scope');
  }
  if (s.kind === 'directory') {
    const p = s.policy;
    if (s.context || s.worktrees.length || !record(p) || p.class !== 'development' || p.access !== 'read-write' ||
        p.approval !== false || (p.agent !== 'on' && p.agent !== 'off')) throw new Error('Invalid directory policy');
  } else if (s.kind !== undefined || s.policy !== undefined || !s.worktrees.length ||
      (!s.context && s.worktrees.length !== 1) || (s.selected !== s.context && !s.worktrees.includes(s.selected))) {
    throw new Error('Invalid worktree membership');
  }
  return s as unknown as Scope;
}

export function parseSources(raw: string, scope: Scope): Source[] {
  const values: unknown = JSON.parse(raw);
  const paths = scope.kind === 'directory' ? [scope.selected] : [scope.context, ...scope.worktrees].filter(Boolean);
  if (!Array.isArray(values) || values.length !== paths.length || !values.every((s, i) =>
    record(s) && s.path === paths[i] && text(s.identity) && (s.branch === null || text(s.branch)) &&
    typeof s.repo === 'string' && (!s.repo || (s.branch && scope.worktrees.includes(s.path))))) {
    throw new Error('VM sources do not match scope');
  }
  return values;
}

// Match the existing jq -cS serializer byte-for-byte, including the newline.
export function workspaceKey(scope: unknown): string {
  if (!record(scope) || !absolute(scope.selected) || !(scope.context === '' || absolute(scope.context)) ||
      !Array.isArray(scope.worktrees) || !scope.worktrees.every(absolute)) throw Error('invalid workspace identity');
  const p = scope.policy;
  if (p != null && (!record(p) || Object.values(p).some(value => value !== null && typeof value === 'object')))
    throw Error('invalid workspace policy');
  const policy = p == null ? null : Object.fromEntries(Object.keys(p).sort().map(key => [key, p[key]]));
  // Preserve every existing Alpine key. Lab disks and saved grants never alias them.
  if (scope.profile !== undefined && scope.profile !== 'lab') throw Error('invalid VM profile');
  const id = { policy, profile: scope.profile, root: scope.context || scope.selected, worktrees: scope.worktrees };
  return createHash('sha256').update(JSON.stringify(id) + '\n').digest('hex');
}

export interface Manifest {
  version: 1; type: 'context'; name: string; branch: string; archived?: boolean;
  repos: { repo_root: string; worktree_dir: string }[];
}
export function parseManifest(raw: string): Manifest {
  const data: unknown = JSON.parse(raw);
  if (!record(data) || data.type !== 'context' || data.version !== 1 || !text(data.branch) || !text(data.name) ||
      !Array.isArray(data.repos) || !data.repos.length || !data.repos.every(r => record(r) && absolute(r.repo_root) && absolute(r.worktree_dir)) ||
      new Set(data.repos.map(r => r.repo_root)).size !== data.repos.length) throw new SyntaxError('invalid context membership');
  return data as unknown as Manifest;
}

export interface Context { path: string; archived: boolean; trees: Set<string> }
// Discovery only. Mutations and session launches revalidate the selected
// manifest and registrations under the existing host checks.
export function contexts(root: string): Context[] {
  const found: Context[] = [];
  if (!lstatSync(root, { throwIfNoEntry: false })) return found;
  for (const dir of readdirSync(root, { withFileTypes: true })) {
    if (!dir.isDirectory() || !text(dir.name)) continue;
    const path = join(root, dir.name);
    const file = join(path, '.zipline.json');
    try {
      if (!lstatSync(file, { throwIfNoEntry: false })?.isFile()) continue;
      const data = parseManifest(readFileSync(file, 'utf8'));
      const trees = new Set(data.repos.map(r => r.worktree_dir));
      if (text(path)) found.push({ path, archived: data.archived === true, trees });
    } catch (error) {
      if (!(error instanceof SyntaxError) && (error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
    }
  }
  return found;
}

export function matchingContexts(root: string, tree?: string, unique = false): string[] {
  const matches = contexts(root).filter(c => (!tree || c.trees.has(tree)) && (!unique || !c.archived));
  return unique && matches.length !== 1 ? [] : matches.map(c => c.path);
}
