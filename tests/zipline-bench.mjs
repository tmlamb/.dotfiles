// Measure complete processes on disposable local fixtures, including Node
// startup and the systemd display query. Never open a user checkout or VM.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const query = fileURLToPath(new URL('../bin/.local/lib/zipline/bridge.mts', import.meta.url));
const root = mkdtempSync(join(tmpdir(), 'zipline-bench-'));
const env = { HOME: root, PATH: '/usr/bin', GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1',
  XDG_RUNTIME_DIR: process.env.XDG_RUNTIME_DIR };
function measure(...args) {
  const timings = [];
  for (let i = 0; i < 6; i++) {
    const start = performance.now();
    execFileSync(process.execPath, [query, ...args], { cwd: root, env, stdio: ['ignore', 'ignore', 'inherit'] });
    if (i) timings.push(performance.now() - start);
  }
  return timings.sort((a, b) => a - b)[2].toFixed(1);
}
try {
  const disks = join(root, 'vms');
  const projects = join(root, 'projects');
  mkdirSync(disks);
  mkdirSync(projects);
  for (let i = 1; i <= 50; i++) {
    const disk = join(disks, i.toString(16).padStart(64, '0'));
    const ctx = join(projects, `team-${i}`);
    mkdirSync(disk);
    mkdirSync(ctx);
    writeFileSync(join(disk, 'root.ext4'), '');
    writeFileSync(join(disk, 'root.ext4.origin.json'), JSON.stringify({ selected: ctx, context: '', generation: 2 }));
    writeFileSync(join(ctx, '.zipline.json'), JSON.stringify({ version: 1, type: 'context', name: `team-${i}`,
      branch: 'main', repos: [{ repo_root: '/a', worktree_dir: '/a/b' }] }));
    if (i === 10 || i === 50) {
      console.log(`${i} records: inventory ${measure('list', disks)} ms; membership ${measure('membership', projects, '/a/b')} ms`);
    }
  }
  const origin = join(root, 'origin');
  const repo = join(projects, 'bench');
  const git = (...args) => execFileSync('/usr/bin/git', args, { cwd: root, env });
  git('init', '-q', '-b', 'main', origin);
  for (let i = 0; i < 250; i++) writeFileSync(join(origin, `file-${i}`), 'fixture\n');
  git('-C', origin, 'add', '.');
  git('-C', origin, '-c', 'user.name=Benchmark', '-c', 'user.email=bench@example.invalid', 'commit', '-qm', 'initial');
  execFileSync(process.execPath, [query, 'git', 'clone', projects, origin, repo], { cwd: root, env, stdio: 'ignore' });
  const main = join(repo, 'main');
  console.log(`50 contexts: picker discovery ${measure('workspaces', projects)} ms`);
  console.log(`250 tracked files: guarded status ${measure('git', 'exec', '-C', main, 'status', '--porcelain')} ms; ` +
    `reuse checkout ${measure('git', 'prepare', repo, 'main', main)} ms; local fetch + sync plan ${measure('git', 'sync', main, 'main', 'idle')} ms`);
} finally { rmSync(root, { recursive: true, force: true }); }
