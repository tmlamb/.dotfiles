import { readFileSync } from 'node:fs';
import type { Guest } from './vm-gondolin.mts';
import type { Scope } from './shared/workspace.mts';

// Run inside the guest only. Never execute guest Git configuration or inspect
// the guest filesystem on the host. This is a warning, not deletion authority.
const inspect = readFileSync(new URL('./guest/git-summary', import.meta.url), 'utf8');

export async function gitSummary(vm: Guest, scope: Scope) {
  const trees = scope.kind === 'directory' ? [scope.selected] : scope.worktrees;
  if (!trees?.length) return null;
  try {
    const user = scope.profile === 'lab' ? ['runuser', '-u', 'tom', '--'] : [];
    const result = await vm.exec([...user, 'bash', '-ec', inspect, 'status', ...trees], {
      signal: AbortSignal.timeout(2500), stderr: 'ignore',
    });
    if (!result.ok) return null;
    const lines = result.stdout.trim().split('\n');
    if (lines.length !== trees.length) return null;
    let changes = 0, stashes = 0, commits = 0, unknown = false;
    for (const line of lines) {
      const match = /^(\d{1,9}) (\d{1,9}) (\d{1,9}|unknown)$/.exec(line);
      if (!match) return null;
      changes += Number(match[1]);
      stashes += Number(match[2]);
      if (match[3] === 'unknown') unknown = true;
      else commits += Number(match[3]);
    }
    return { changes, stashes, commits, unknown };
  } catch {
    return null; // Busy, missing or non-Git trees: never claim they are clean.
  }
}
