// One systemd user service owns the only writable handle to a workspace disk.
// No host mounts. Never mount, parse or execute the guest filesystem on the host.
import { liveNetwork, loadGondolin } from './vm-gondolin.mts';
import { gitPreferences, personalConfig, stageConfig, activateConfig } from './vm-profile.mts';
import { guestScript, guestTools } from './vm-software.mts';
import { listenBroker } from './vm-broker.mts';
import { baseImage, generation, parseRequest, runtime } from './request.mts';
import type { WorkspaceRequest } from './request.mts';
import type { Scope } from './shared/workspace.mts';
import config from './runtime.json' with { type: 'json' };
import { workspaceIngress } from './vm-ingress.mts';
import { gitSummary } from './vm-usage.mts';
import { githubGrant } from './shared/github.mts';
import { publishingFor } from './task-github.mts';
import { networkPolicy } from './vm-network.mts';
import { listenNetwork } from './vm-control.mts';
import { installPi, piProfile } from './vm-pi.mts';
import { capture, stream } from './shared/process.mts';
import { bundle } from './host/git-command.mts';
import { chmodSync, existsSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { once } from 'node:events';
import { dirname } from 'node:path';
import { PassThrough } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { setTimeout as sleep } from 'node:timers/promises';

const request = parseRequest(process.argv.slice(2));
const { disk, kind } = request;
const workspace = request.kind === 'workspace' ? request : undefined;
const archTemplate = `${process.env.HOME}/.local/state/sandbox/lab/template`;
const arch = workspace?.scope.profile === 'lab' || (kind === 'recovery' &&
  JSON.parse(readFileSync(`${disk}.origin.json`, 'utf8')).profile === 'lab');
if (arch && JSON.stringify(JSON.parse(readFileSync(`${archTemplate}/manifest.json`, 'utf8'))) !== JSON.stringify(config.gondolin)) {
  throw Error('Incompatible Lab template. Check the pinned SDK before launching.');
}
const user = arch ? ['runuser', '-u', 'tom', '--'] : [];
async function timed<T>(phase: string, operation: () => Promise<T>): Promise<T> {
  const start = performance.now();
  try { return await operation(); }
  finally {
    if (process.env.ZIPLINE_TRACE === '1') console.error(`Zipline: ${phase} ${Math.round(performance.now() - start)}ms`);
  }
}
const { create, createHttpHooks, IngressGateway } = await loadGondolin(runtime);
// The stock QEMU kernel ships matching netfilter/bridge modules; krun's does not.
const qemuPath = kind === 'audit' ? `${dirname(disk)}/qemu` : arch ? `${import.meta.dirname}/lab/qemu` : '/usr/bin/qemu-system-x86_64';
if (!existsSync(qemuPath)) throw new Error('Install qemu-system-x86 first');
const build = kind === 'base';
const profile = request.kind === 'prepare' ? request.archive : `${runtime}/profile-v${generation}.tar.gz`;
if (kind === 'recovery' && !existsSync(disk)) throw new Error('Recovery disk missing');
const fresh = build || !existsSync(disk);
// Only .importing is disposable. .initializing may be the recoverable
// publication step of a synced import or a restore and must be retained.
const path = fresh ? `${disk}.${workspace ? 'importing' : 'initializing'}` : disk;
if (fresh) {
  rmSync(path, { force: true });
  const source = arch ? `${archTemplate}/root.ext4` : build ? `${runtime}/image/rootfs.ext4`
    : workspace ? `${runtime}/ready-v${generation}.ext4` : baseImage;
  capture('/usr/bin/cp', ['--reflink=auto', '--sparse=always', source, path]);
  if (arch) chmodSync(path, 0o600);
}

const sources = workspace?.sources ?? [];
const github = sources.filter(source => source.repo);
const app = fresh && !arch && workspace ? publishingFor(sources, disk) : undefined;
const policy = workspace && networkPolicy(sources, `${disk}.network.json`, {
  app,
  attached: () => Number(tmux('display-message', '-p', '-t', `${workspace.session}:`, '#{session_attached}')) > 0,
});
const resources: {
  control?: Awaited<ReturnType<typeof listenNetwork>>;
  ingress?: ReturnType<typeof workspaceIngress>;
  docker?: PromiseLike<unknown>;
  closing?: Record<string, unknown>;
} = {};
const broker = workspace && workspace.scope.policy?.agent !== 'off' ? await listenBroker() : undefined;
const vm = await timed('Gondolin creation', () => create({
  sandbox: { vmm: 'qemu', qemuPath, accel: 'kvm', rootDiskPath: path,
    rootDiskFormat: 'raw', rootDiskReadOnly: false, rootDiskDeleteOnClose: false,
    ...(arch ? {
      machineType: 'q35', cpu: 'host',
      append: 'console=ttyS0 root=/dev/vda rw quiet panic=1 net.ifnames=0',
      imagePath: { kernelPath: `${archTemplate}/kernel`, initrdPath: `${archTemplate}/initrd`, rootfsPath: path },
    } : { imagePath: `${runtime}/image` }),
  },
  // Expand the sparse filesystem once during template preparation, not once per import.
  ...(!arch && { rootfs: { size: `${build ? config.image.baseGiB : config.image.workspaceGiB}G` } }), tmpfs: {},
  memory: `${config.guest.memoryGiB}G`, cpus: config.guest.cpus,
  ...(broker && { tcp: { hosts: { 'broker.internal:9000': `127.0.0.1:${broker.port}` } } }),
  ...(policy && { allowWebSockets: false, dns: { mode: 'synthetic' },
    httpHooks: createHttpHooks({ allowedHosts: policy.hosts(), blockInternalRanges: true, ...policy.hooks }).httpHooks }),
  ...((kind === 'recovery' || kind === 'prepare' || kind === 'audit') && { allowWebSockets: false,
    httpHooks: { isRequestAllowed: () => false, isIpAllowed: () => false } }),
}));
const { run, readOnly, buildProfile, installSoftware, refreshProfile } = guestTools(vm, disk, profile);

async function seed(dir: string, kind: 'git' | 'directory' | 'context') {
  const source = kind === 'git' ? bundle(dir, sources.find(s => s.path === dir)?.branch)
    : stream('/usr/bin/tar', ['-C', dir, ...(kind === 'directory'
      ? ['--one-file-system', '--exclude=.git', '--exclude=.ssh', '--exclude=.gnupg', '--exclude=.aws', '--exclude=.kube', '-cf', '-', '.']
      : ['-cf', '-', '.zipline.json', 'AGENTS.md'])]);
  const done = once(source, 'exit');
  // Retain short bundles even if the producer exits before guest boot.
  const input = source.stdout.pipe(new PassThrough());
  try {
    // Don't ask Git to consume an empty or partial bundle on a host error.
    await run([...user, 'sh', '-ec', 'cat > /var/tmp/zipline-import'], input);
    if ((await done)[0] !== 0) throw new Error(`cannot import ${kind} from ${dir}`);
  } finally { source.kill(); }

  const file = '/var/tmp/zipline-import';
  if (kind === 'git') {
    await run([...user, 'git', 'clone', '-q', file, dir]);
    await run([...user, 'git', '-C', dir, 'remote', 'remove', 'origin']);
  } else {
    await run([...user, 'mkdir', '-p', dir]);
    await run([...user, 'tar', '-xf', file, '-C', dir]);
  }
  await run(['rm', file]);
}

function tmux(...args: string[]) {
  if (!workspace) throw new Error('No tmux workspace');
  return capture('/usr/bin/tmux', ['-S', workspace.socket, ...args], { timeout: 3000 }).trimEnd();
}

async function startDocker() {
  await run(['test', '-x', '/usr/bin/dockerd']);
  await run(['sh', '-ec', 'test -e /sys/fs/cgroup/cgroup.controllers || mount -t cgroup2 none /sys/fs/cgroup']);
  // Only the guest daemon and its local workers resolve this runc adapter.
  await run(['sh', '-ec', guestScript('docker-prepare')], readFileSync(`${import.meta.dirname}/vm-docker-runc.py`));
  resources.docker = vm.exec(['sh', '-ec', 'export PATH=/run/zipline-docker:$PATH; exec dockerd >/var/log/dockerd.log 2>&1']);
  await run(['sh', '-ec', guestScript('docker-ready')]);
}

async function recover() {
  const origin = JSON.parse(readFileSync(`${disk}.origin.json`, 'utf8'));
  const paths: string[] = origin.context ? [origin.context, ...origin.worktrees] : [origin.selected];
  if (!paths.every(p => typeof p === 'string' && p.startsWith('/') && p.length > 1 && !p.split('/').includes('..'))) {
    throw new Error('Invalid recovery paths');
  }
  const proc = vm.exec(['tar', '-C', '/', '-cf', '-', '--', ...paths.map(p => p.slice(1))],
    { stdout: 'pipe', stderr: 'inherit' });
  await pipeline(proc.stdout, process.stdout, { end: false });
  if (!(await proc).ok) throw new Error('Recovery failed; discard partial output');
}

async function refreshArchGit() {
  await run(['sh', '-ec', 'cat >/run/zipline-gitconfig.new; chmod 644 /run/zipline-gitconfig.new; mv /run/zipline-gitconfig.new /run/zipline-gitconfig'],
    Buffer.from(gitPreferences(process.env.HOME!)));
}

async function setupWorkspace(scope: Scope) {
  if (arch) {
    await run(['bash', '-ec', `
      test "$(</proc/1/comm)" = systemd
      test -c /dev/kvm
      test -s /run/gondolin/ca-certificates.crt
      runuser -u tom -- env XDG_RUNTIME_DIR=/run/user/1000 systemctl --user is-system-running --wait
    `]);
    await refreshArchGit();
  }
  if (fresh) {
    if (scope.context) await seed(scope.context, 'context');
    if (scope.kind === 'directory') {
      const git = Boolean(sources.find(source => source.path === scope.selected)?.branch);
      if (git !== existsSync(`${scope.selected}/.git`)) throw new Error('Directory changed during VM import');
      await seed(scope.selected, git ? 'git' : 'directory');
    }
    for (const dir of scope.worktrees) await seed(dir, 'git');
    if (arch && github.length) {
      const { homeLinks } = await import('./lab/home-links.mts');
      for (const [name, tree] of homeLinks(github)) {
        await run([...user, 'bash', '-ec', guestScript('lab-home-link'), 'lab-home-link', name, tree]);
      }
    }
    await run(['sync']);
  }
  // Add only a credential-free remote, also for already-created disks. This
  // config makes plain git push/pull work; enforcement is entirely host-side.
  for (const { path: tree, repo, branch } of github) {
    if (!branch) throw new Error('GitHub source missing branch');
    await run([...user, 'sh', '-ec', guestScript('git-origin'), 'git-origin', tree, githubGrant(repo, branch).url, branch]);
  }
  if (github.length) {
    await run(['sh', '-ec', guestScript('install-browser')], readFileSync(`${import.meta.dirname}/profile/xdg-open`));
  }
  if (arch) return; // Keep the guest's editable Stow checkout instead of the Alpine overlay.
  const refresh = `${disk}.refresh`;
  const force = existsSync(refresh);
  let currentConfig;
  try {
    const config = personalConfig();
    await refreshProfile(force, config);
    currentConfig = config;
    if (force) rmSync(refresh);
  } catch (cause) {
    if (force || fresh) throw new Error('Guest profile failed. Check host dotfiles and the offline profile bundle.', { cause });
    console.warn('Zipline: automatic profile refresh failed; keeping the existing setup. Will retry at next boot.', cause);
  }
  await run(['sh', '-ec', 'ln -sfn /opt/workspace/defaults /run/zipline-current']);
  await readOnly('/opt/workspace');
  // Apply after the image defaults, without rewriting ~/.gitconfig or any
  // repository. Each Git invocation follows the live, read-only profile.
  await run(['sh', '-ec', guestScript('git-preferences')]);
  return currentConfig;
}

async function setupPi() {
  if (broker) {
    await run(['sh', '-ec', 'mkdir -p /run/agent; cat >/run/agent/broker.ts'],
      readFileSync(`${process.env.HOME}/.local/lib/pi-broker/extension.ts`));
    await run([...user, 'node', '-e', installPi], Buffer.from(JSON.stringify(piProfile(process.env.HOME!))));
    await run(['sh', '-ec', 'mkdir -p /run/agent/bin; cat >/run/agent/bin/pi; chmod 755 /run/agent/bin/pi'],
      readFileSync(`${import.meta.dirname}/profile/pi`));
    if (app) await run(['sh', '-ec', 'cat >/run/agent/bin/task-pr; chmod 755 /run/agent/bin/task-pr'],
      readFileSync(`${import.meta.dirname}/guest/task-pr.cjs`));
    // Keep /run/agent itself writable for the socket and pane notification FIFOs.
    await readOnly(...['bin', 'broker.ts', 'AGENTS.md', 'keybindings.json', 'extensions', 'pi-skills', 'skills'].map(name => `/run/agent/${name}`));
    // Use the existing Pi extension unmodified. This relay runs only in the VM.
    const relay = vm.exec([...user, 'node', '-e', guestScript('relay.cjs'), broker.token.toString('hex')], { stdout: 'pipe', stderr: 'inherit' });
    const ready = await Promise.race([once(relay.stdout, 'data'), relay.then(() => null)]);
    if (!ready) throw new Error('guest broker relay failed');
  }
}

function saveOrigin(data: Record<string, unknown>) {
  const metadata = `${disk}.origin.json`;
  writeFileSync(`${metadata}.tmp`, `${JSON.stringify(data)}\n`, { mode: 0o600, flag: 'w', flush: true });
  renameSync(`${metadata}.tmp`, metadata);
}

async function serve({ scope, session, forward, rawScope }: WorkspaceRequest) {
  const metadata = `${disk}.origin.json`;
  const origin = fresh ? scope : JSON.parse(readFileSync(metadata, 'utf8'));
  // These use independent guest paths. Wait for all three even on failure so
  // shutdown cannot race a late dockerd launch or an in-progress import.
  const [engine, setup, pi] = await Promise.allSettled([
    timed('Docker', startDocker), timed('workspace', () => setupWorkspace(scope)), timed('Pi', setupPi),
  ]);
  if (engine.status === 'rejected') throw engine.reason;
  if (setup.status === 'rejected') throw setup.reason;
  if (pi.status === 'rejected') throw pi.reason;
  let currentConfig = setup.value;
  const updated = { ...origin, generation, sources, lastUsed: Date.now(), gitSummary: null };
  delete updated.network;
  delete updated.profileDigest;
  delete updated.stoppedAtMtime;
  if (fresh) renameSync(path, `${disk}.initializing`);
  saveOrigin(updated);
  if (fresh) renameSync(`${disk}.initializing`, disk);
  if (app) {
    const { dev, ino } = statSync(disk, { bigint: true });
    writeFileSync(`${disk}.owner.json`, JSON.stringify({ session, owner: process.env.ZIPLINE_OWNER,
      vm: vm.id, disk: `${dev}:${ino}`, sources }), { flag: 'wx', mode: 0o600, flush: true });
  }
  const ingress = resources.ingress = workspaceIngress(vm, IngressGateway);
  if (forward) await ingress.change(forward, 'session');
  if (tmux('show-options', '-qv', '-t', session, '@zipline-sandbox') !== rawScope) {
    throw new Error('workspace vanished during startup');
  }
  // The independent owner watcher covers both boot and the running VM.
  const stopped = once(process, 'SIGTERM');
  // Serialize concurrent picker opens. A failed update never advances the
  // snapshot, so the next open retries even if the inputs haven't changed.
  let pending = Promise.resolve();
  function refreshConfig() {
    pending = pending.catch(() => {}).then(async () => {
      if (arch) return refreshArchGit(); // Keep Stow links and the guest's edits intact.
      const config = personalConfig();
      if (currentConfig?.equals(config)) return;
      await run(['node', '-e', stageConfig], config);
      await run(['bash', '-ec', activateConfig]);
      currentConfig = config;
    });
    return pending;
  }
  if (!policy) throw new Error('Missing workspace policy');
  const permissions = liveNetwork(vm, policy, () => {
    console.error('Zipline: cannot confirm native network policy. Stopping VM.');
    process.exit(1); // systemd tears down the entire service cgroup
  });
  resources.control = await listenNetwork(permissions, `${process.env.XDG_CACHE_HOME}/${process.env.ZIPLINE_OWNER}.sock`, ingress, refreshConfig);
  tmux('set-environment', '-t', session, 'ZIPLINE_VM_ID', vm.id);
  capture('/usr/bin/systemd-notify', ['--ready']);
  await stopped;
  resources.closing = updated;
}

try {
  switch (request.kind) {
    case 'base': await run(['bash', '-ec', guestScript('build-base'), 'base', config.guest.pi, config.guest.pnpm]); break;
    case 'profile': await buildProfile(); break;
    case 'prepare': await installSoftware(); break;
    case 'audit': {
      const origin = JSON.parse(readFileSync(`${dirname(disk)}/origin.json`, 'utf8'));
      const result = await vm.exec(['bash', '-ec', guestScript('task-audit'), 'offline', origin.context, ...origin.worktrees],
        { signal: AbortSignal.timeout(30000), stderr: 'inherit' });
      if (!result.ok) throw Error('Task disk needs review');
      process.stdout.write(result.stdout);
      break;
    }
    case 'recovery': await recover(); break;
    case 'workspace': await serve(request); break;
  }
} finally {
  const { control, ingress, docker, closing } = resources;
  control?.close();
  await Promise.race([ingress?.close().catch(() => {}), sleep(2000, null, { ref: false })]);
  broker?.close();
  if (docker) {
    // Let dockerd stop containers and flush volumes before powering off.
    await Promise.race([
      vm.exec(['sh', '-c', 'kill -TERM "$(cat /var/run/docker.pid)"']).then(() => docker).catch(() => {}),
      sleep(20000, null, { ref: false }),
    ]);
  }
  if (closing && workspace) closing.gitSummary = await gitSummary(vm, workspace.scope);
  await Promise.race([vm.exec(['sync']).catch(() => {}), sleep(5000, null, { ref: false })]);
  if (arch) {
    await vm.exec(['bash', '-ec', 'systemctl poweroff --no-block; exec sleep 12']).catch(error => {
      if (!String(error).includes('sandbox exited (code=0)')) console.warn('Arch poweroff failed:', error);
    });
  }
  await vm.close();
  if (closing) {
    closing.lastUsed = Date.now();
    closing.stoppedAtMtime = statSync(disk, { bigint: true }).mtimeNs.toString();
    saveOrigin(closing);
  }
}
if (build || kind === 'prepare') renameSync(path, disk);
