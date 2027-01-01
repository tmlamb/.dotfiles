import { capture } from '../shared/process.mts';
import { backupKey, diskKey, diskSnapshot, stat } from './state.mts';
import { readdirSync } from 'node:fs';
import { basename, join } from 'node:path';
import runtime from '../runtime.json' with { type: 'json' };
import { record } from '../shared/workspace.mts';

type Metadata = Record<string, unknown>;
const day = 86_400_000;
const keep = 15;
const minimumAge = 30 * day;

// Inventory is advisory. Only the locked management path can authorize a
// mutation. Never open a root filesystem, even for a missing metadata file.
export function inspect(dir: string) {
  const name = basename(dir);
  if (!(diskKey.test(name) || backupKey.test(name)) || !stat(dir)?.isDirectory()) return;
  const { disk, meta, generation, state: snapshot, token } = diskSnapshot(dir);
  if (snapshot.kind === 'absent' || snapshot.kind === 'invalid') return;
  const label = meta.context || meta.selected;
  const paths = [meta.selected, meta.context, ...(Array.isArray(meta.worktrees) ? meta.worktrees : [])];
  const branches = Array.isArray(meta.sources) ? meta.sources.flatMap(s =>
    record(s) && typeof s.branch === 'string' ? [s.branch] : []) : [];
  const state = snapshot.kind === 'ready' ? 'current' : snapshot.kind === 'incompatible' ? 'rebuild'
    : snapshot.kind === 'initializing' || snapshot.kind === 'unpublished' ? 'publishing' : snapshot.kind;
  const modified = Number(disk?.mtimeMs ?? 0);
  return {
    name, id: name.slice(0, 12), generation, state, paths,
    label: typeof label === 'string' ? (meta.profile === 'lab' ? '[Lab] ' : '') + JSON.stringify(label) : 'unknown',
    branches: JSON.stringify([...new Set(branches)].sort().join(', ')),
    modified, used: Math.max(modified, typeof meta.lastUsed === 'number' && Number.isSafeInteger(meta.lastUsed) ? meta.lastUsed : 0),
    bytes: Number(disk?.blocks ?? 0) * 512,
    token,
    summary: summary(meta, disk?.mtimeNs.toString()),
  };
}
export type Disk = NonNullable<ReturnType<typeof inspect>>;

function summary(meta: Metadata, mtime?: string): string {
  const git = meta.gitSummary;
  if (!mtime || !record(git) || meta.stoppedAtMtime !== mtime) return 'Git unknown (missing or stale snapshot)';
  const parts = [];
  for (const [key, label] of [['changes', 'changed/untracked'], ['stashes', 'stashes'], ['commits', 'local-only commits']]) {
    const count = git[key];
    if (typeof count !== 'number' || !Number.isSafeInteger(count) || count < 0) return 'Git unknown';
    if (count) parts.push(`${count} ${label}`);
  }
  if (git.unknown !== false) parts.push('publication unknown (no remote refs)');
  return parts.join(', ') || 'No Git changes detected';
}

export function inventory(root: string, backups = false): Disk[] {
  if (!stat(root)?.isDirectory()) return [];
  const pattern = backups ? backupKey : diskKey;
  const rows = [];
  for (const name of readdirSync(root).sort()) {
    if (!pattern.test(name)) continue;
    const row = inspect(join(root, name));
    if (row) rows.push(row);
  }
  return rows;
}

// Batch only the display query. vm_lock still checks LoadState for the exact
// unit after acquiring the directory lock, including during shutdown.
function loadedUnits(): Set<string> | undefined {
  try {
    const output = capture('/usr/bin/systemctl', ['--user', 'list-units', '--all', '--plain', '--no-legend',
      '--no-pager', '--full', 'zipline-vm-*.service'], { timeout: 5000 });
    return new Set([...output.matchAll(/zipline-vm-([a-f0-9]{64})\.service/g)].map(m => m[1]));
  } catch { return undefined; }
}

function date(ms: number) {
  const time = new Date(ms);
  return new Date(ms - time.getTimezoneOffset() * 60000).toISOString().slice(0, 16).replace('T', ' ');
}
export function list(root: string, backups: boolean) {
  const rows = inventory(root, backups);
  if (backups) {
    console.log('BACKUP-ID              CREATED           GENERATION  INTEGRITY   WORKSPACE');
    for (const row of rows) {
      if (!row.token) continue;
      const dir = join(root, row.name);
      const integrity = stat(join(dir, 'SHA256SUMS'))?.isFile() ? 'checksum' : 'unsealed';
      console.log(`${row.id}${row.name.slice(64)}  ${date(Number(stat(dir)?.mtimeMs))}  ${String(row.generation).padEnd(10)}  ${integrity.padEnd(10)}  ${row.label}`);
    }
    return;
  }
  console.log(`ID            STATE     GENERATION  REQUIRED=${runtime.image.generation}    DISK-MODIFIED     SIZE      WORKSPACE / IMPORTED BRANCHES`);
  const units = rows.length ? loadedUnits() : undefined;
  for (const row of rows) {
    if (!row.token) {
      console.log(`${row.id}  ${row.state}   ${row.label}. Check vm-backups.`);
      continue;
    }
    const state = !units ? 'unknown' : units.has(row.name) ? 'busy' : 'stopped';
    const size = `${(row.bytes / 2 ** 30).toFixed(2)}G`;
    console.log(`${row.id}  ${state.padEnd(8)}  ${String(row.generation).padEnd(10)}  ${row.state.padEnd(12)}  ${date(row.modified)}  ${size.padEnd(8)}  ${row.label}  ${row.branches}`);
  }
}

export function candidates(rows: Disk[], now: number): Disk[] {
  const sorted = rows.filter(row => row.token && row.state !== 'publishing').sort((a, b) => b.used - a.used);
  if (sorted.length <= keep) return [];
  // Never split a tie at the retention boundary.
  const cutoff = Math.min(now - minimumAge, sorted[keep - 1].used);
  return sorted.slice(keep).filter(row => row.used < cutoff).reverse();
}
export function review(root: string, single: boolean) {
  const now = Date.now();
  const rows = single ? [inspect(root)] : candidates(inventory(root), now);
  const loaded = single || !rows.length ? new Set<string>() : loadedUnits();
  if (!loaded) throw new Error('Cannot verify running VMs');
  for (const row of rows) {
    if (!row?.token) throw new Error('Missing or unsafe VM disk');
    if (loaded.has(row.name)) continue;
    const age = Math.max(0, Math.floor((now - row.used) / day));
    const details = `${age}d  ${(row.bytes / 2 ** 30).toFixed(1)} GiB  ${row.summary}  ${row.label}`;
    const fields = single ? [row.token, row.generation, row.label] : [row.name, row.token, row.bytes];
    console.log([...fields, details].join('\t'));
  }
}
