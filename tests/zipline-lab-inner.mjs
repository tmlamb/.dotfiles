// Run only inside the disposable systemd guest in zipline-lab-outer.sh.
import { readdirSync, readlinkSync } from 'node:fs';
import { VM } from '@earendil-works/gondolin';

function kvmVMs() {
  const fds = [];
  for (const pid of readdirSync('/proc').filter(name => /^\d+$/.test(name))) {
    const dir = `/proc/${pid}/fd`;
    try {
      if (readlinkSync(`/proc/${pid}/exe`) !== '/usr/bin/qemu-system-x86_64') continue;
      for (const fd of readdirSync(dir)) fds.push(readlinkSync(`${dir}/${fd}`));
    } catch (error) {
      if (!['ENOENT', 'EACCES'].includes(error.code)) throw error;
    }
  }
  return fds.filter(fd => fd.includes('kvm-vm'));
}

export async function inner() {
  const vm = await VM.create({
    sandbox: {
      vmm: 'qemu', qemuPath: '/usr/bin/qemu-system-x86_64', accel: 'kvm',
      imagePath: '/image', rootDiskPath: '/image/rootfs.ext4',
      rootDiskFormat: 'raw', rootDiskReadOnly: false, rootDiskDeleteOnClose: false,
      debug: ['qemu'],
    },
    memory: '1G', cpus: 1, allowWebSockets: false, dns: { mode: 'synthetic' },
    httpHooks: { isRequestAllowed: () => false, isIpAllowed: () => false },
  });
  try {
    const result = await vm.exec(['sh', '-ec', 'test -s /etc/alpine-release; echo alpine']);
    if (result.exitCode !== 0 || result.stdout.trim() !== 'alpine') throw Error('Gondolin exec failed');
    if (kvmVMs().length !== 1) throw Error('Expected one live KVM VM descriptor');
  } finally {
    await vm.close();
  }
  if (kvmVMs().length) throw Error('Inner VM still running');
  console.log('ZIPLINE_LAB_GONDOLIN_OK');
}
