import { basename } from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import { parseScope, workspaceKey } from '../shared/workspace.mts';
import { launchState } from '../storage/state.mts';
import { git } from './git-command.mts';
import { hostSources } from './git.mts';
import { validate } from './paths.mts';
import { describe } from './sessions.mts';

// Run only after flock and the exact systemd ownership check. Bootstrap the
// whole batch in one process; no project Git runs before path validation.
export function launchPlan(dir: string, raw: string) {
  const scope = parseScope(raw);
  if (workspaceKey(scope) !== basename(dir)) throw Error('workspace key changed');
  if (scope.kind === 'directory') {
    const policy = validate('directory', [scope.selected], scope.policy.agent);
    if (!isDeepStrictEqual(policy, scope.policy)) throw Error('VM directory policy changed; reopen the picker');
  } else {
    const current = describe(scope.workspaces, scope.selected, scope.context, 'repository', 'null', scope.profile);
    if (!isDeepStrictEqual(current, scope)) throw Error('workspace membership changed; reopen the picker');
    if (scope.context) validate('context', [scope.context]);
    else validate('worktree', scope.worktrees);
  }
  const sources = hostSources(scope);
  const state = launchState(dir, sources);
  if (state === 'new' || state === 'rebuild') {
    for (const { path, branch } of sources) {
      if (!branch) continue;
      const status = git(path, 'status', '--porcelain', '--untracked-files=normal');
      if (status.status) throw Error(`cannot inspect ${path}`);
      if (status.output) throw Error(`first VM launch requires a clean worktree: ${path}. Commit or stash changes (including untracked files), or select a fresh branch.`);
      if (git(path, 'rev-parse', '--verify', '-q', 'HEAD').status) throw Error(`VM import requires an initial commit in ${path}`);
    }
  }
  return { state, sources };
}
