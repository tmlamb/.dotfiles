import { execFile } from 'node:child_process';
import { capture } from '../shared/process.mts';
import { diskSnapshot, image, origin, requireDisk } from './state.mts';
import { randomBytes } from 'node:crypto';
import { lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, unlinkSync, writeFileSync } from 'node:fs';
import { basename, dirname } from 'node:path';
import { promisify } from 'node:util';
import runtime from '../runtime.json' with { type: 'json' };
import { workspaceKey } from '../shared/workspace.mts';

const stat = (path: string) => lstatSync(path, { throwIfNoEntry: false });
const run = promisify(execFile);
function digest(dir: string) {
  const files = stat(`${dir}/${origin}`)?.isFile() ? [image, origin] : [image];
  return run('/usr/bin/sha256sum', ['--', ...files], { cwd: dir }).then(r => r.stdout);
}
function sync(dir: string) { capture('/usr/bin/sync', ['-f', dir]); }
function copy(src: string, dest: string) {
  const files = [image, origin].filter(f => f === image || stat(`${src}/${f}`)?.isFile());
  capture('/usr/bin/cp', ['--reflink=auto', '--sparse=always', '--', ...files.map(f => `${src}/${f}`), `${dest}/`]);
}

// Caller holds the workspace directory flock through publication and sync.
export async function backup(dir: string) {
  const token = requireDisk(dir);
  const base = `${dirname(dirname(dir))}/vm-backups`;
  mkdirSync(base, { recursive: true, mode: 0o700 });
  if (realpathSync(base) !== base || stat(base)?.uid !== process.getuid!()) throw Error('unsafe backup path');
  const dest = `${base}/${basename(dir)}.${randomBytes(4).toString('hex')}`;
  const tmp = `${dest}.partial`;
  mkdirSync(tmp, { mode: 0o700 });
  try {
    copy(dir, tmp);
    const [original, clone] = await Promise.allSettled([digest(dir), digest(tmp)]);
    if (original.status !== 'fulfilled' || clone.status !== 'fulfilled' || original.value !== clone.value)
      throw Error('backup verification failed; original disk unchanged');
    requireDisk(dir, token);
    writeFileSync(`${tmp}/SHA256SUMS`, original.value, { flag: 'wx' });
    if (stat(dest)) throw Error('backup name collision');
    renameSync(tmp, dest);
    sync(base);
    console.error(`Zipline: backup saved to ${dest}`);
  } finally { rmSync(tmp, { force: true, recursive: true }); }
}

function revoke(dir: string) {
  for (const suffix of ['network.json', 'refresh', 'task.json', 'task.tmp', 'owner.json', 'cleanup.json']) rmSync(`${dir}/${image}.${suffix}`, { force: true });
}
export async function reset(dir: string, choice: string, expected: string) {
  if (!expected) throw Error('missing disk selection');
  requireDisk(dir, expected);
  if (choice === 'b') await backup(dir);
  else if (choice !== 'd') throw Error('invalid deletion choice');
  requireDisk(dir, expected);
  revoke(dir);
  unlinkSync(`${dir}/${image}`);
  rmSync(`${dir}/${origin}`, { force: true });
  rmSync(`${dirname(dir)}/.review-notice`, { force: true });
}

export function toggleProfile(dir: string, bundle: string) {
  const marker = `${dir}/${image}.refresh`;
  if (stat(marker)?.isFile()) {
    unlinkSync(marker);
    return 'Zipline: pending profile refresh cancelled.';
  }
  const { state } = diskSnapshot(dir);
  if (state.kind !== 'ready' || workspaceKey(state.metadata) !== basename(dir)) throw Error('profile requires a compatible disk');
  if (state.metadata.profile === 'lab') throw Error('Lab uses the editable guest Stow checkout, not an Alpine profile bundle');
  if (!stat(bundle)?.size) throw Error('run vm.sh build-profile first');
  writeFileSync(marker, '', { flag: 'wx', mode: 0o600 });
  return 'Zipline: will refresh the managed guest profile offline at next launch.';
}

export async function restore(dir: string, src: string, confirmation: string) {
  if (!stat(`${src}/SHA256SUMS`)?.isFile()) throw Error('backup has no checksum; use vm-recover instead');
  if (diskSnapshot(src).state.kind !== 'ready') throw Error('incompatible generation; use vm-recover instead');
  const disk = `${dir}/${image}`, meta = `${dir}/${origin}`;
  function checkDestination() {
    const { state } = diskSnapshot(dir);
    if (state.kind !== 'absent' && state.kind !== 'missing')
      throw Error('restore never replaces an existing or pending disk; back up and reset first');
    if (state.kind === 'missing' && confirmation !== `RESTORE ${basename(dir).slice(0, 12)}`)
      throw Error('metadata retained; interactive restore required');
  }
  checkDestination();
  const tmp = mkdtempSync(`${dir}/.restore.`);
  try {
    copy(src, tmp);
    if (await digest(tmp) !== readFileSync(`${src}/SHA256SUMS`, 'utf8')) throw Error('backup verification failed; nothing restored');
    const data = JSON.parse(readFileSync(`${tmp}/${origin}`, 'utf8'));
    if (data.generation !== runtime.image.generation || workspaceKey(data) !== basename(dir)) throw Error('backup workspace identity mismatch');
    sync(tmp);
    checkDestination();
    if (stat(meta)) {
      const orphan = mkdtempSync(`${dir}/.orphan.`);
      renameSync(meta, `${orphan}/origin.json`);
      console.error(`Zipline: previous metadata archived at ${orphan}`);
    }
    revoke(dir);
    renameSync(`${tmp}/${image}`, `${disk}.initializing`);
    sync(dir);
    renameSync(`${tmp}/${origin}`, meta);
    renameSync(`${disk}.initializing`, disk);
    sync(dir);
  } finally { rmSync(tmp, { recursive: true, force: true }); }
}
