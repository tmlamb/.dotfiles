import assert from 'node:assert/strict';
import { existsSync, readFileSync, readdirSync, readlinkSync } from 'node:fs';
import { VM } from '@earendil-works/gondolin';

const base = '/tmp/boot';
assert.equal(process.argv[1], `${base}/outer.mjs`);
assert.ok(['stock', 'first', 'second'].includes(process.argv[2]));
assert.match(process.argv[3], /^net:\[\d+\]$/);
assert.notEqual(readlinkSync('/proc/self/ns/net'), process.argv[3]);
assert.deepEqual(readdirSync('/sys/class/net'), ['lo']);
assert.ok(!existsSync('/run/user') && !existsSync('/home/tom'));
const stock = process.argv[2] === 'stock';
const disk = stock ? '/tmp/disk/stock.ext4' : '/tmp/disk/arch.ext4';
const vm = await VM.create({
  sandbox: {
    vmm: 'qemu', qemuPath: `${base}/qemu`, accel: 'kvm', cpu: 'host',
    imagePath: stock ? `${base}/image` : {
      kernelPath: `${base}/kernel`, initrdPath: `${base}/initrd`, rootfsPath: disk,
    },
    ...(stock ? {} : {
      machineType: 'q35',
      append: 'console=ttyS0 root=/dev/vda rw init=/usr/lib/systemd/systemd panic=1',
    }),
    rootDiskPath: disk,
    rootDiskFormat: 'raw', rootDiskReadOnly: false, rootDiskDeleteOnClose: false,
    netEnabled: false, debug: ['qemu'],
  },
  memory: '3G', cpus: 2, allowWebSockets: false, dns: { mode: 'synthetic' },
  httpHooks: { isRequestAllowed: () => false, isIpAllowed: () => false },
});
async function check(script) {
  const result = await vm.exec(['/bin/sh', '-ec', script]);
  assert.equal(result.exitCode, 0, `${script}: ${result.stdout} ${result.stderr}`);
  return result.stdout.trim();
}

async function checkLogin() {
  await check('systemctl is-system-running --wait || { systemctl --failed; exit 1; }');
  const login = await vm.exec([
    'systemd-run', '--pty', '--wait', '--uid=tom', '-p', 'PAMName=login',
    '--working-directory=/home/tom', '/bin/bash', '-l',
  ], { pty: true, stdin: true });
  if (!login.stdout.includes('LOGIN_OK') || login.exitCode !== 0) {
    throw Error(`${login.stdout} ${login.stderr} ${await check('journalctl -b -n 16')}`);
  }
  const tty = await vm.exec(['/bin/bash', '-ec', 'test -t 0; read -r input; echo "reply:$input"'],
    { pty: true, stdin: 'hello\n' });
  assert.match(tty.stdout, /reply:hello/);
  const child = vm.exec(['/bin/bash', '-c', 'touch /run/signal-test; exec sleep 60']);
  await check('until test -e /run/signal-test; do sleep .05; done');
  child.kill('SIGTERM');
  assert.equal((await child).signal, 15);
}

async function checkNested() {
  await check('test -c /dev/kvm; grep -Eqw "svm|vmx" /proc/cpuinfo');
  const probe = ['node', '--input-type=module', '-e', 'import {inner} from "/inner.mjs"; await inner()'];
  const unit = ['systemd-run', '--uid=tom', '--wait', '--pipe'];
  const allowed = await vm.exec([...unit, ...probe]);
  assert.equal(allowed.exitCode, 0, allowed.stdout + allowed.stderr);
  assert.match(allowed.stdout, /ZIPLINE_LAB_GONDOLIN_OK/);
  const denied = await vm.exec([...unit, '-p', 'PrivateDevices=yes', ...probe]);
  assert.notEqual(denied.exitCode, 0);
  assert.match(denied.stdout + denied.stderr, /failed to initialize kvm|Could not access KVM/i);
  await check(`
    for exe in /proc/*/exe; do
      case $(readlink "$exe") in */qemu-system-x86_64|*/gondolin) exit 1;; esac
    done
    if grep -Ei 'gondolin|qemu' /proc/net/unix; then exit 1; fi
    inode=$(stat -c %i /image/rootfs.ext4)
    if grep ":$inode " /proc/locks; then exit 1; fi
  `);
}

function checkLauncher() {
  const commands = readdirSync('/proc').filter(name => /^\d+$/.test(name)).map(pid => {
    try { return readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0'); }
    catch (error) { if (error.code !== 'ENOENT') throw error; return []; }
  });
  const qemu = commands.filter(args => args[0] === '/usr/bin/qemu-system-x86_64');
  assert.equal(qemu.length, 1);
  const args = qemu[0];
  const option = flag => args.includes(flag) ? args[args.indexOf(flag) + 1] : 'absent';
  assert.equal(option('-sandbox'), 'on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny');
  assert.equal(option('-accel'), 'kvm');
  assert.equal(option('-cpu'), 'host');
  console.log('QEMU:', option('-machine'), option('-cpu'), option('-accel'), option('-sandbox'));
}

try {
  const kernel = await check('uname -r');
  checkLauncher();
  assert.equal(await check('ls /sys/class/net'), 'lo');
  assert.equal(await check('cat /proc/1/comm'), stock ? 'sandboxd' : 'systemd');
  if (stock) {
    await check('test -s /etc/alpine-release');
  } else {
    await checkLogin();
    await check(process.argv[2] === 'first' ? 'echo persistent > /marker' : 'grep -qx persistent /marker');
    await checkNested();
    // Stopping the unit closes exec before the command can return. Require
    // a normal QEMU exit, not just a disconnected control channel.
    await assert.rejects(check('systemctl poweroff --no-block; exec sleep 60'),
      /^Error: error sandbox_stopped: sandbox exited \(code=0\)$/);
  }
  console.log('PASS:', process.argv[2], kernel);
} finally {
  await vm.close();
}
