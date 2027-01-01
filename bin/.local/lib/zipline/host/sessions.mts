import { lstatSync, realpathSync } from 'node:fs';
import { dirname } from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import { snapshot } from './paths.mts';
import { parseScope, record } from '../shared/workspace.mts';

function owned(path: string, parent?: string) {
  const info = lstatSync(path);
  if (!info.isDirectory() || info.uid !== process.getuid!() || realpathSync.native(path) !== path ||
      (parent && dirname(path) !== parent)) throw Error(`unsafe workspace path: ${path}`);
}

export function describe(workspaces: string, selected: string, context: string, kind = 'repository', raw = 'null', profile = '') {
  let worktrees: string[] = [];
  if (kind === 'directory') {
    if (!selected.startsWith(`${process.env.HOME}/`)) throw Error('invalid directory scope');
    owned(selected);
  } else if (kind !== 'repository') throw Error('invalid sandbox scope kind');
  else if (context) {
    worktrees = snapshot(workspaces, context).repos.map(r => r.worktree_dir)
      .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
    if (selected !== context && !worktrees.includes(selected)) throw Error('selected worktree no longer belongs to context');
  } else {
    owned(dirname(selected), workspaces);
    owned(selected, dirname(selected));
    worktrees = [selected];
  }
  return parseScope(JSON.stringify({ workspaces, selected, context, worktrees, backend: 'vm',
    ...(profile ? { profile } : {}), ...(kind === 'directory' ? { kind, policy: JSON.parse(raw) } : {}) }));
}

export function sessionDecision(mode: string, marker: string, raw: string, selected: string, expected: string) {
  const sandbox = !!raw || marker === '1';
  const scope: unknown = raw ? JSON.parse(raw) : null;
  if (sandbox && (marker !== '1' || !record(scope) || scope.backend !== 'vm'))
    throw Error('incomplete sandbox session; close and recreate it');
  const actual = !sandbox ? 'false' : record(scope) && scope.profile === 'lab' ? 'lab' : 'workspace';
  if (mode !== actual) return 'mode';
  if (!selected) return 'reuse';
  if (!sandbox) return selected === expected ? 'reuse' : 'scope';
  if (!record(scope) || (scope.network !== undefined && scope.network !== 'none')) return 'scope';
  delete scope.network;
  return isDeepStrictEqual(scope, JSON.parse(expected)) ? 'reuse' : 'scope';
}
