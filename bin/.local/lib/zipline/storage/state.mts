import { lstatSync, readFileSync, readdirSync, realpathSync } from 'node:fs';
import { basename } from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import runtime from '../runtime.json' with { type: 'json' };
import { record, workspaceKey, type Source } from '../shared/workspace.mts';

export const stat = (path: string) => lstatSync(path, { bigint: true, throwIfNoEntry: false });
export const image = 'root.ext4', origin = `${image}.origin.json`;
export const diskKey = /^[a-f0-9]{64}$/;
export const backupKey = /^[a-f0-9]{64}\.[A-Za-z0-9]{8}$/;
type Metadata = Record<string, unknown>;
export type DiskState =
  | { kind: 'absent' | 'importing' | 'unpublished' | 'missing' }
  | { kind: 'invalid'; reason: string }
  | { kind: 'incompatible'; generation: number | 'unknown' }
  | { kind: 'ready' | 'initializing'; metadata: Metadata };

// A snapshot is advisory until taken under the workspace flock. Never read
// a special file or follow a symlink while inspecting host metadata.
export function diskSnapshot(dir: string) {
  const file = `${dir}/${image}`;
  const disk = stat(file), metadata = stat(`${file}.origin.json`);
  const pending = stat(`${file}.initializing`), importing = stat(`${file}.importing`);
  let meta: Metadata = {};
  if (metadata?.isFile()) {
    try {
      const parsed: unknown = JSON.parse(readFileSync(`${file}.origin.json`, 'utf8'));
      if (record(parsed)) meta = parsed;
    } catch (error) {
      if (!(error instanceof SyntaxError) && (error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
    }
  }
  const generation = typeof meta.generation === 'number' && Number.isSafeInteger(meta.generation) && meta.generation > 0
    ? meta.generation : 'unknown';
  function classify(): DiskState {
    if ([disk, metadata, pending, importing].some(entry => entry && !entry.isFile()))
      return { kind: 'invalid', reason: 'unsafe VM state path' };
    if (pending && (disk || !metadata || importing)) return { kind: 'unpublished' };
    if (importing && (disk || metadata)) return { kind: 'invalid', reason: 'conflicting import state; inspect recovery state' };
    if (!pending && !disk) return { kind: metadata ? 'missing' : importing ? 'importing' : 'absent' };
    if (generation !== runtime.image.generation) return pending ? { kind: 'unpublished' } : { kind: 'incompatible', generation };
    return { kind: pending ? 'initializing' : 'ready', metadata: meta };
  }
  return { disk, metadata, pending, meta, generation, state: classify(), token: disk && `${disk.dev}:${disk.ino}:${disk.ctimeNs}` };
}

export function launchState(dir: string, sources: Source[]) {
  const { state } = diskSnapshot(dir);
  switch (state.kind) {
    case 'absent': case 'importing': return 'new'; // Only .importing is disposable.
    case 'incompatible': return 'rebuild';
    case 'missing': throw Error('workspace disk missing; metadata retained. Check vm-backups before recreating.');
    case 'unpublished': throw Error('unpublished workspace disk retained; inspect recovery state before launching');
    case 'invalid': throw Error(state.reason);
    case 'ready': case 'initializing': {
      const data = state.metadata;
      if (workspaceKey(data) !== basename(dir)) throw Error('workspace metadata does not match the disk');
      const saved = data.sources;
      if (saved != null && (!Array.isArray(saved) || !isDeepStrictEqual(saved.map((s, i) =>
        record(s) ? { ...s, repo: s.repo ?? sources[i]?.repo } : null), sources)))
        throw Error(`host branch, GitHub origin or directory identity changed; disk ${basename(dir).slice(0, 12)} was not opened. See vm-list, vm-backup and vm-recover.`);
      return state.kind === 'ready' ? 'current' : 'resume';
    }
  }
}

// Partial IDs are display conveniences only. Resolve to an exact, owned
// directory before handing it to flock or starting a disposable recovery.
export function resolveDisk(root: string, id: string, backup: boolean) {
  const pattern = backup ? /^[0-9a-f]{12,64}\.[a-zA-Z0-9]{8}$/ : /^[0-9a-f]{12,64}$/;
  if (!pattern.test(id)) throw Error(backup ? 'use a backup ID from zipline vm-backups' : 'use a disk ID from zipline vm-list');
  const [prefix, suffix] = id.split('.');
  const matches = readdirSync(root).filter(name => name.startsWith(prefix) &&
    (backup ? backupKey.test(name) && name.endsWith(`.${suffix}`) : diskKey.test(name)) &&
    stat(`${root}/${name}`)?.isDirectory() && stat(`${root}/${name}/${image}`)?.isFile());
  if (matches.length !== 1) throw Error(`unknown or ambiguous ${backup ? 'backup' : 'VM disk'} ID`);
  const dir = `${root}/${matches[0]}`;
  if (realpathSync.native(dir) !== dir || stat(dir)?.uid !== BigInt(process.getuid!())) throw Error('unsafe VM state path');
  if (backup) {
    const { metadata, meta } = diskSnapshot(dir);
    if (!metadata?.isFile() || stat(`${dir}/SHA256SUMS`)?.isSymbolicLink()) throw Error('unsafe or incomplete backup');
    if (workspaceKey(meta) !== matches[0].slice(0, 64)) throw Error('backup workspace identity mismatch');
  }
  return dir;
}

export function requireDisk(dir: string, expected?: string) {
  const { state, token } = diskSnapshot(dir);
  if (!token || !['ready', 'incompatible'].includes(state.kind) || (expected && token !== expected))
    throw Error('disk changed or publication pending; review again');
  return token;
}
