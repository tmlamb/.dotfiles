// Run inside the guest only. Never execute guest Git configuration or inspect
// the guest filesystem on the host. This is a warning, not deletion authority.
const inspect = String.raw`
set -euo pipefail
export GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1 GIT_TERMINAL_PROMPT=0
git() { /usr/bin/git -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@"; }
for tree do
    cd "$tree"
    test -e .git
    changes=$(git status --porcelain=v1 --untracked-files=normal --ignore-submodules=none | wc -l)
    stashes=$(git stash list --format=%H | wc -l)
    refs=$(git for-each-ref --count=1 --format='%(objectname)' refs/remotes)
    commits=unknown
    if [[ -n $refs ]]; then
        commits=$(git rev-list --count HEAD --branches --tags --not --remotes)
    fi
    printf '%s %s %s\n' "$changes" "$stashes" "$commits"
done`;

export async function gitSummary(vm, scope) {
  const trees = scope.kind === 'directory' ? [scope.selected] : scope.worktrees;
  if (!trees?.length) return null;
  try {
    const result = await vm.exec(['bash', '-ec', inspect, 'status', ...trees], {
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
