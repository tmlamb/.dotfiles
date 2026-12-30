import { createReadStream, createWriteStream, existsSync, readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname } from 'node:path';
import type { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import type { Guest } from './vm-gondolin.mts';
import { stageConfig, configScript } from './vm-profile.mts';
import { bundleDigest } from './bundle.mts';

export const guestScript = (name: string) => readFileSync(new URL(`./guest/${name}`, import.meta.url), 'utf8');

export function guestTools(vm: Guest, disk: string, profile: string) {
  async function run(command: string[], stdin?: Buffer | Readable) {
    const result = await vm.exec(command, { stdin, stderr: 'inherit', stdout: 'inherit' });
    if (!result.ok) throw new Error(`guest command failed (${result.exitCode})`);
  }

  // Guest-local bind mounts disappear on shutdown, before the next update.
  // Guard against accidental edits even from root shells. This is not a host
  // security boundary: guest root can unmount them. Never bind a host path.
  async function readOnly(...paths: string[]) {
    await run(['sh', '-ec', guestScript('mount-read-only'), 'profile', ...paths]);
  }

  async function buildProfile() {
    const dir = dirname(disk);
    await run(['sh', '-ec', 'mkdir -p /opt/workspace; tar -C /opt/workspace -xf -'], createReadStream(`${dir}/config.tar`));
    await run(['bash', '/opt/workspace/build']);
    const proc = vm.exec(['tar', '-C', '/opt/workspace', '-czf', '-', '.'], { stdout: 'pipe', stderr: 'inherit' });
    await pipeline(proc.stdout, createWriteStream(`${dir}/profile.tar.gz`, { flags: 'wx' }));
    if (!(await proc).ok) throw new Error('Profile packaging failed');
  }

  // Used both by the offline template builder (no personal configuration) and
  // for software upgrades on persistent disks. Markers move with their trees.
  async function installSoftware(configDigest = '') {
    const software = await bundleDigest(profile);
    await run(['bash', '-ec', configScript('install-software'), 'install', software, configDigest], createReadStream(profile));
    await run(['sync']);
  }

  async function refreshProfile(force: boolean, config: Buffer) {
    const digest = createHash('sha256').update(config).digest('hex');
    const software = existsSync(profile) ? await bundleDigest(profile, true) : null;
    const installed = !force && (await vm.exec(['sh', '-ec', guestScript('check-profile'), 'check', software ?? ''])).ok;
    if (installed && (await vm.exec(['grep', '-qxF', digest, '/opt/workspace/defaults/config.digest'])).ok) return;
    if (!installed && !software) throw new Error('Missing offline profile bundle');
    await run(['node', '-e', stageConfig], config);
    if (!installed) return installSoftware(digest);

    // Boot-time config refresh: validate a small sibling tree, then atomically
    // exchange it with the last good defaults before mounting software read-only.
    await run(['bash', '-ec', configScript('refresh-config'), 'config', digest]);
  }

  return { run, readOnly, buildProfile, installSoftware, refreshProfile };
}
