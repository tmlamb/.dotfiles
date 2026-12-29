// One systemd user service owns the only writable handle to a workspace disk.
// No host mounts. Never mount, parse or execute the guest filesystem on the host.
import { createRequire } from 'node:module';
import { personalConfig, stageConfig, applyConfig, activateConfig } from './vm-profile.mjs';
import { workspaceIngress } from './vm-ingress.mjs';
import { gitSummary } from './vm-usage.mjs';
import { statSync } from 'node:fs';
import { networkPolicy, liveNetwork, listenNetwork } from './vm-network.mjs';
import { brokerSocket, installPi, piProfile } from './vm-pi.mjs';
import { execFileSync, spawn } from 'node:child_process';
import { createReadStream, createWriteStream, existsSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { once } from 'node:events';
import { createServer, connect } from 'node:net';
import { createHash, randomBytes } from 'node:crypto';
import { PassThrough } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { setTimeout as sleep } from 'node:timers/promises';

const [runtime, version, disk, socket, session, rawScope, forward, rawSources] = process.argv.slice(2);
const generation = Number(version);
if (!Number.isSafeInteger(generation) || generation < 1) throw new Error('Invalid VM image generation');
const { VM, createHttpHooks, IngressGateway } = await import(createRequire(`${runtime}/package.json`).resolve('@earendil-works/gondolin'));
const template = `${runtime}/dev-v${generation}.ext4`;
// The stock QEMU kernel ships matching netfilter/bridge modules; krun's does not.
const qemuPath = '/usr/bin/qemu-system-x86_64';
if (!existsSync(qemuPath)) throw new Error('Install qemu-system-x86 first');
const build = !disk;
const recovery = socket === '--recover';
const profileBuild = socket === '--profile';
const prepare = socket === '--prepare';
const workspace = !build && !profileBuild && !prepare && !recovery;
const profile = prepare ? session : `${runtime}/profile-v${generation}.tar.gz`;
const scope = workspace ? JSON.parse(rawScope) : {};
if (recovery && !existsSync(disk)) throw new Error('Recovery disk missing');
const fresh = build || !existsSync(disk);
const target = build ? template : disk;
// Only .importing is disposable. .initializing may be the recoverable
// publication step of a synced import or a restore and must be retained.
const path = fresh ? `${target}.${workspace ? 'importing' : 'initializing'}` : target;
if (fresh) {
  rmSync(path, { force: true });
  const source = build ? `${runtime}/image/rootfs.ext4` : workspace ? `${runtime}/ready-v${generation}.ext4` : template;
  execFileSync('/usr/bin/cp', ['--reflink=auto', '--sparse=always', source, path]);
}

// An authenticated, per-boot TCP mapping to exactly one Unix endpoint. The
// secret grants inference only; provider credentials never enter the VM.
const token = randomBytes(32);
const broker = createServer(client => {
  client.on('error', () => client.destroy());
  client.setTimeout(5000, () => client.destroy());
  function authenticate() {
    const key = client.read(token.length);
    if (!key) return;
    client.off('readable', authenticate);
    if (!key.equals(token)) return client.destroy();
    client.setTimeout(0);
    const upstream = connect(brokerSocket);
    upstream.on('error', () => client.destroy());
    client.on('close', () => upstream.destroy());
    client.pipe(upstream).pipe(client);
  }
  client.on('readable', authenticate);
});
const sources = rawSources ? JSON.parse(rawSources) : [];
const github = sources.filter(source => source.repo);
const policy = workspace && networkPolicy(sources, `${disk}.network.json`, {
  attached: () => Number(tmux('display-message', '-p', '-t', `${session}:`, '#{session_attached}')) > 0,
});
let control, ingress;
const agent = workspace && scope.policy?.agent !== 'off';
if (agent) {
  broker.maxConnections = 32;
  broker.listen(0, '127.0.0.1');
  await once(broker, 'listening');
}
const vm = await VM.create({
  sandbox: { vmm: 'qemu', qemuPath, accel: 'kvm', imagePath: `${runtime}/image`, rootDiskPath: path,
             rootDiskFormat: 'raw', rootDiskReadOnly: false, rootDiskDeleteOnClose: false },
  // Expand the sparse filesystem once during template preparation, not once per import.
  rootfs: { size: build ? '4G' : '32G' }, tmpfs: {}, memory: '6G', cpus: 4,
  ...(agent && { tcp: { hosts: { 'broker.internal:9000': `127.0.0.1:${broker.address().port}` } } }),
  ...(policy && { allowWebSockets: false, dns: { mode: 'synthetic' },
    httpHooks: createHttpHooks({ allowedHosts: policy.hosts(), blockInternalRanges: true, ...policy.hooks }).httpHooks }),
  ...((recovery || prepare) && { allowWebSockets: false,
    httpHooks: { isRequestAllowed: () => false, isIpAllowed: () => false } }),
});

async function run(command, stdin) {
  const result = await vm.exec(command, { stdin, stderr: 'inherit', stdout: 'inherit' });
  if (!result.ok) throw new Error(`guest command failed (${result.exitCode})`);
}

async function seed(dir, kind) {
  const source = spawn('/usr/bin/bash', ['-p', `${import.meta.dirname}/vm.sh`, 'seed', kind, dir],
    { stdio: ['ignore', 'pipe', 'inherit'] });
  const done = once(source, 'exit');
  // Retain short bundles even if the producer exits before guest boot.
  const input = source.stdout.pipe(new PassThrough());
  try {
    // Don't ask Git to consume an empty or partial bundle on a host error.
    await run(['sh', '-ec', 'cat > /var/tmp/zipline-import'], input);
    if ((await done)[0] !== 0) throw new Error(`cannot import ${kind} from ${dir}`);
  } finally { source.kill(); }

  const file = '/var/tmp/zipline-import';
  if (kind === 'git') {
    await run(['git', 'clone', '-q', file, dir]);
    await run(['git', '-C', dir, 'remote', 'remove', 'origin']);
  } else {
    await run(['mkdir', '-p', dir]);
    await run(['tar', '-xf', file, '-C', dir]);
  }
  await run(['rm', file]);
}

function tmux(...args) {
  return execFileSync('/usr/bin/tmux', ['-S', socket, ...args], { encoding: 'utf8', timeout: 3000 }).trimEnd();
}

let docker;
async function startDocker() {
  await run(['test', '-x', '/usr/bin/dockerd']);
  await run(['sh', '-ec', 'test -e /sys/fs/cgroup/cgroup.controllers || mount -t cgroup2 none /sys/fs/cgroup']);
  // Only the guest daemon and its local workers resolve this runc adapter.
  await run(['sh', '-ec', `
    test -s /run/gondolin/ca-certificates.crt && test -x /usr/bin/runc && test -x /usr/bin/python3 || exit 1
    mkdir -p /run/zipline-docker
    cat >/run/zipline-docker/runc
    chmod 755 /run/zipline-docker/runc
  `], readFileSync(`${import.meta.dirname}/vm-docker-runc.py`));
  docker = vm.exec(['sh', '-ec', 'export PATH=/run/zipline-docker:$PATH; exec dockerd >/var/log/dockerd.log 2>&1']);
  await run(['sh', '-ec', `
    for i in $(seq 1 150); do
      docker info >/dev/null 2>&1 && exit 0
      sleep 0.1
    done
    tail -20 /var/log/dockerd.log >&2; exit 1
  `]);
}

async function recover() {
  const origin = JSON.parse(readFileSync(`${disk}.origin.json`, 'utf8'));
  const paths = origin.context ? [origin.context, ...origin.worktrees] : [origin.selected];
  if (!paths.every(p => typeof p === 'string' && p.startsWith('/') && p.length > 1 && !p.split('/').includes('..'))) {
    throw new Error('Invalid recovery paths');
  }
  const proc = vm.exec(['tar', '-C', '/', '-cf', '-', '--', ...paths.map(p => p.slice(1))],
    { stdout: 'pipe', stderr: 'inherit' });
  await pipeline(proc.stdout, process.stdout, { end: false });
  if (!(await proc).ok) throw new Error('Recovery failed; discard partial output');
}

async function buildProfile() {
  const dir = dirname(disk);
  await run(['sh', '-ec', 'mkdir -p /opt/workspace; tar -C /opt/workspace -xf -'], createReadStream(`${dir}/config.tar`));
  await run(['bash', '/opt/workspace/build']);
  const proc = vm.exec(['tar', '-C', '/opt/workspace', '-czf', '-', '.'], { stdout: 'pipe', stderr: 'inherit' });
  await pipeline(proc.stdout, createWriteStream(`${dir}/profile.tar.gz`, { flags: 'wx' }));
  if (!(await proc).ok) throw new Error('Profile packaging failed');
}

async function softwareDigest() {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(profile)) hash.update(chunk);
  return hash.digest('hex');
}

// Used both by the offline template builder (no personal configuration) and
// for software upgrades on persistent disks. Markers move with their trees.
async function installSoftware(software, configDigest = '') {
  await run(['bash', '-ec', `
    mkdir -p /opt
    cd /opt
    previous=$(readlink /opt/workspace || :)
    if [[ -e workspace || -L workspace ]]; then
      [[ $previous =~ ^/opt/zipline-profile[.][a-zA-Z0-9]{8}$ && -f workspace/version ]] || {
        echo 'Unmanaged /opt/workspace' >&2; exit 1; }
    fi
    stage=$(mktemp -d /opt/zipline-profile.XXXXXXXX)
    trap 'rm -rf -- "$stage" /run/zipline-config' EXIT
    cd "$stage"
    tar -xzf -
    bash install
    touch host-p10k.zsh gitconfig
    if [[ -n $2 ]]; then
      ${applyConfig}
    fi
    mkdir config.baseline
    ln -s config.baseline defaults
    echo "$1" >software.digest
    echo "$2" >defaults/config.digest
    mv nvim/parser parsers
    ln -s /opt/workspace/parsers nvim/parser
    for file in .zshrc zshrc alias p10k.zsh host-p10k.zsh gitconfig nvim; do
      mv "$file" defaults/
      ln -s "/run/zipline-current/$file" "$file"
    done
    rm -rf apk
    ln -s "$stage" "$stage.link"
    mv -Tf "$stage.link" /opt/workspace
    trap - EXIT
    if [[ -n $previous ]]; then rm -rf -- "$previous"; fi
  `, 'install', software, configDigest], createReadStream(profile));
  await run(['sync']);
}

async function refreshProfile(force, config) {
  const digest = createHash('sha256').update(config).digest('hex');
  const software = existsSync(profile) ? await softwareDigest() : null;
  const installed = !force && (await vm.exec(['sh', '-ec', `
    cd /opt/workspace
    test -f version && test -L defaults && test -d defaults || exit 1
    test -z "$1" || test "$(cat software.digest 2>/dev/null)" = "$1"
  `, 'check', software ?? ''])).ok;
  if (installed && (await vm.exec(['grep', '-qxF', digest, '/opt/workspace/defaults/config.digest'])).ok) return;
  if (!installed && !software) throw new Error('Missing offline profile bundle');
  await run(['node', '-e', stageConfig], config);
  if (!installed) return installSoftware(software, digest);

  // Boot-time config refresh: validate a small sibling tree, then atomically
  // exchange it with the last good defaults before mounting software read-only.
  await run(['bash', '-ec', `
    cd /opt/workspace
    previous=$(readlink defaults)
    stage=$(mktemp -d /opt/workspace/config.XXXXXXXX)
    trap 'rm -rf -- "$stage" "$stage.link" /run/zipline-config' EXIT
    cp -R defaults/. "$stage"/
    cd "$stage"
    ${applyConfig}
    echo "$1" >config.digest
    cd /opt/workspace
    ln -s "$(basename "$stage")" "$stage.link"
    mv -Tf "$stage.link" defaults
    trap - EXIT
    if [[ $previous =~ ^config[.][a-zA-Z0-9]{8}$ ]]; then rm -rf -- "$previous"; fi
  `, 'config', digest]);
}

// Guest-local bind mounts disappear on shutdown, before the next update.
// Guard against accidental edits even from root shells. This is not a host
// security boundary: guest root can unmount them. Never bind a host path.
async function readOnly(...paths) {
  await run(['sh', '-ec', `
    for path do
      test -e "$path" || continue
      path=$(readlink -f "$path")
      mount --bind "$path" "$path"
      mount -o remount,bind,ro "$path" "$path"
    done
  `, 'profile', ...paths]);
}

async function setupWorkspace() {
  if (fresh) {
    if (scope.context) await seed(scope.context, 'context');
    if (scope.kind === 'directory') {
      const git = Boolean(sources.find(source => source.path === scope.selected)?.branch);
      if (git !== existsSync(`${scope.selected}/.git`)) throw new Error('Directory changed during VM import');
      await seed(scope.selected, git ? 'git' : 'directory');
    }
    for (const dir of scope.worktrees) await seed(dir, 'git');
    await run(['sync']);
  }
  // Add only a credential-free remote, also for already-created disks. This
  // config makes plain git push/pull work; enforcement is entirely host-side.
  for (const { path: tree, repo, branch } of github) {
    await run(['sh', '-ec', `
      test -d "$1/.git" || exit 0
      cd "$1"
      if ! git config --local --get remote.origin.url >/dev/null; then
        git remote add origin "$2"
        git config --local "branch.$3.remote" origin
        git config --local "branch.$3.merge" "refs/heads/$3"
      fi
    `, 'git-origin', tree, `https://github.com/${repo}.git`, branch]);
  }
  if (github.length) {
    await run(['sh', '-ec', `
      mkdir -p /run/zipline/bin
      cat >/run/zipline/bin/xdg-open
      chmod 755 /run/zipline/bin/xdg-open
    `], readFileSync(`${import.meta.dirname}/profile/xdg-open`));
  }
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
  await run(['sh', '-ec', `
    config=/opt/workspace/gitconfig
    if ! git config --system --fixed-value --get include.path "$config" >/dev/null; then
      git config --system --add include.path "$config"
    fi
  `]);
  return currentConfig;
}

async function setupPi() {
  if (agent) {
    await run(['sh', '-ec', 'mkdir -p /run/agent; cat >/run/agent/broker.ts'],
      readFileSync(`${process.env.HOME}/.local/lib/pi-broker/extension.ts`));
    await run(['node', '-e', installPi], Buffer.from(JSON.stringify(piProfile(process.env.HOME))));
    await run(['sh', '-ec', 'mkdir -p /run/agent/bin; cat >/run/agent/bin/pi; chmod 755 /run/agent/bin/pi'],
      readFileSync(`${import.meta.dirname}/profile/pi`));
    // Keep /run/agent itself writable for the socket and pane notification FIFOs.
    await readOnly(...['bin', 'broker.ts', 'AGENTS.md', 'extensions', 'pi-skills', 'skills'].map(name => `/run/agent/${name}`));
    // Use the existing Pi extension unmodified. This relay runs only in the VM.
    const relay = vm.exec(['node', '-e', `
      const net = require('node:net');
      net.createServer(local => {
        const remote = net.connect(9000, 'broker.internal');
        remote.on('error', () => local.destroy());
        local.on('error', () => remote.destroy());
        remote.write(Buffer.from(process.argv[1], 'hex'));
        local.pipe(remote).pipe(local);
      }).listen('/run/agent/pi-broker.sock', () => console.log('ready'));
    `, token.toString('hex')], { stdout: 'pipe', stderr: 'inherit' });
    const ready = await Promise.race([once(relay.stdout, 'data'), relay.then(() => null)]);
    if (!ready) throw new Error('guest broker relay failed');
  }
}

let closing;
function saveOrigin(data) {
  const metadata = `${disk}.origin.json`;
  writeFileSync(`${metadata}.tmp`, `${JSON.stringify(data)}\n`, { mode: 0o600, flag: 'w', flush: true });
  renameSync(`${metadata}.tmp`, metadata);
}

async function serve() {
  const metadata = `${disk}.origin.json`;
  const origin = fresh ? scope : JSON.parse(readFileSync(metadata, 'utf8'));
  // These use independent guest paths. Wait for all three even on failure so
  // shutdown cannot race a late dockerd launch or an in-progress import.
  const [engine, setup, pi] = await Promise.allSettled([startDocker(), setupWorkspace(), setupPi()]);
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
  ingress = workspaceIngress(vm, IngressGateway);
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
      const config = personalConfig();
      if (currentConfig?.equals(config)) return;
      await run(['node', '-e', stageConfig], config);
      await run(['bash', '-ec', activateConfig]);
      currentConfig = config;
    });
    return pending;
  }
  const permissions = liveNetwork(vm, policy, () => {
    console.error('Zipline: cannot confirm native network policy. Stopping VM.');
    process.exit(1); // systemd tears down the entire service cgroup
  });
  control = await listenNetwork(permissions, `${process.env.XDG_CACHE_HOME}/${process.env.ZIPLINE_OWNER}.sock`, ingress, refreshConfig);
  tmux('set-environment', '-t', session, 'ZIPLINE_VM_ID', vm.id);
  execFileSync('/usr/bin/systemd-notify', ['--ready']);
  await stopped;
  closing = updated;
}

try {
  if (build) {
    await run(['bash', '-ec', `
      apk add --no-cache git zsh neovim vim tar build-base go ripgrep fd curl openssh-client coreutils util-linux docker docker-cli-compose
      npm install -g --no-audit --no-fund @earendil-works/pi-coding-agent@1.12.0 pnpm@12.14.0
      npm cache clean --force
      /usr/local/bin/pi --version
      git config --system user.name Zipline
      git config --system user.email workspace@localhost
      printf '%s\\n' 'export EDITOR=nvim' 'PROMPT="%~ %# "' > /root/.zshrc
    `]);
  } else if (profileBuild) await buildProfile();
  else if (prepare) await installSoftware(await softwareDigest());
  else if (recovery) await recover();
  else await serve();
} finally {
  control?.close();
  await ingress?.close();
  if (agent) broker.close();
  if (docker) {
    // Let dockerd stop containers and flush volumes before powering off.
    await Promise.race([
      vm.exec(['sh', '-c', 'kill -TERM "$(cat /var/run/docker.pid)"']).then(() => docker).catch(() => {}),
      sleep(20000, null, { ref: false }),
    ]);
  }
  if (closing) closing.gitSummary = await gitSummary(vm, scope);
  await Promise.race([vm.exec(['sync']).catch(() => {}), sleep(3000, null, { ref: false })]);
  await vm.close();
  if (closing) {
    closing.lastUsed = Date.now();
    closing.stoppedAtMtime = statSync(disk, { bigint: true }).mtimeNs.toString();
    saveOrigin(closing);
  }
}
if (build || prepare) renameSync(path, target);
