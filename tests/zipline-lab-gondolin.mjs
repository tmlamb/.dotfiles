// Initramfs-only fixture. Never open a real workspace or a host broker.
import { existsSync } from 'node:fs';
if (process.argv[1] !== '/probe.mjs' || process.ppid !== 1 || !existsSync('/image/rootfs.ext4')) {
  throw Error('Run via tests/zipline-lab-nested.sh --gondolin');
}
const { VM } = await import('@earendil-works/gondolin');
const vm = await VM.create({
  sandbox: {
    vmm: 'qemu', qemuPath: '/usr/bin/qemu-system-x86_64', accel: 'kvm',
    imagePath: '/image', rootDiskPath: '/image/rootfs.ext4',
    rootDiskFormat: 'raw', rootDiskReadOnly: false, rootDiskDeleteOnClose: false,
  },
  memory: '1G', cpus: 1, allowWebSockets: false, dns: { mode: 'synthetic' },
  httpHooks: { isRequestAllowed: () => false, isIpAllowed: () => false },
});
try {
  const result = await vm.exec(['sh', '-ec', 'test -s /etc/alpine-release; echo alpine']);
  if (result.exitCode !== 0 || result.stdout.trim() !== 'alpine') throw Error('Gondolin exec failed');
} finally {
  await vm.close();
}
console.log('ZIPLINE_LAB_GONDOLIN_OK');
