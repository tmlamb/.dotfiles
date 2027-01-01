#!/usr/bin/bash
# Offline, disposable Gondolin-as-outer control. Never point this at a Lab disk.
set -euo pipefail
export PATH=/usr/bin LC_ALL=C
umask 077
here=$(dirname "$(realpath "$0")")
manifest=$here/../bin/.local/lib/zipline/runtime.json
version=$(jq -er .gondolin.version "$manifest")
runtime=$HOME/.local/state/sandbox/gondolin-$version
work=$(mktemp -d /tmp/zlo.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir boot disk
cp -a "$runtime"/{node_modules,image} boot/
cp "$here/zipline-lab-outer.mjs" boot/outer.mjs
cd boot
jq -e --arg v "$version" '.version == $v' node_modules/@earendil-works/gondolin/package.json >/dev/null
(
    cd image
    printf '%s  manifest.json\n' "$(jq -er .gondolin.manifestSha256 "$manifest")" | sha256sum -c --quiet -
    jq -r '. as $m | .assets | to_entries[] | "\($m.checksums[.key])  \(.value)"' manifest.json | sha256sum -c --quiet -
)
sha256sum image/manifest.json node_modules/.bin/gondolind node_modules/@earendil-works/gondolin/dist/src/vm/core.js
cd ..
cp boot/image/rootfs.ext4 disk/stock.ext4
run() {
    systemd-run --user --quiet --wait --collect --pipe --expand-environment=no \
        -p PrivateNetwork=yes -p PrivatePIDs=yes -p PrivateIPC=yes -p PrivateTmp=yes \
        -p PrivateDevices=yes -p BindPaths=/dev/kvm -p ProtectHome=yes \
        -p ProtectProc=invisible -p ProtectSystem=strict -p NoNewPrivileges=yes \
        -p 'InaccessiblePaths=/run /var -/mnt -/media -/srv -/opt' \
        -p RestrictSUIDSGID=yes -p RestrictNamespaces=yes -p LockPersonality=yes -p ProtectKernelTunables=yes \
        -p RestrictAddressFamilies=AF_UNIX -p "BindReadOnlyPaths=$work/boot:/tmp/boot" \
        -p "BindPaths=$work/disk:/tmp/disk" -p UMask=0077 -p MemorySwapMax=0 \
        -p LimitFSIZE=4G -p LimitCORE=0 -p MemoryMax=6G -p CPUQuota=300% -p TasksMax=128 -p RuntimeMaxSec=45 \
        /usr/bin/env -i PATH=/usr/bin HOME=/tmp /usr/bin/node /tmp/boot/outer.mjs "$@" "$(readlink /proc/self/ns/net)" \
        </dev/null > "$work/log" 2>&1 || { tail -c 2300 log | cat -v >&2; exit 1; }
    grep '^QEMU:' log | cat -v
    grep '^PASS:' log | cat -v
}
# SDK 0.15.0 omits Lab's QEMU seccomp policy. Use its supported qemuPath
# option rather than patching the daemon or weakening the Lab policy.
install -m700 "$here/../bin/.local/lib/zipline/lab/qemu" boot/qemu
run stock
rm disk/stock.ext4
# Package files need their normal world traversal/read bits inside the guest.
umask 022
kernel=/usr/lib/modules/$(uname -r)/vmlinuz
cp "$kernel" boot/kernel
mkdir -p root empty
(cd empty && find . | cpio --quiet -o -H newc) > boot/initrd
for pkg in filesystem glibc systemd systemd-libs bash coreutils util-linux util-linux-libs \
    dbus dbus-broker dbus-broker-units pam pambase kmod shadow grep; do
    read -r name ver < <(pacman -Q "$pkg")
    echo "$name $ver"
    archives=(/var/cache/pacman/pkg/"$pkg-${ver#*:}"-*.pkg.tar.zst)
    archive=${archives[0]}
    gpg --no-options --homedir /etc/pacman.d/gnupg --batch --no-auto-check-trustdb --lock-never \
        --status-fd 1 --verify "$archive.sig" "$archive" 2>verify.log | grep -E '^\[GNUPG:\] TRUST_(FULLY|ULTIMATE) ' >/dev/null \
        || { echo "Missing or untrusted: $archive" >&2; exit 1; }
    bsdtar -xf "$archive" -C root --exclude '.*'
done
cp -a boot/{image,node_modules} root/
cp "$here/zipline-lab-inner.mjs" root/inner.mjs
mkdir -p root/usr/share/qemu root/etc/systemd/system/multi-user.target.wants root/home/tom
cp /usr/share/qemu/{bios-microvm.bin,bios-256k.bin,linuxboot_dma.bin,kvmvapic.bin} root/usr/share/qemu/
cp /usr/bin/{node,qemu-system-x86_64,ip} root/usr/bin/
ldd /usr/bin/{node,qemu-system-x86_64,ip,bash,login,systemctl,systemd-run,grep,mount,insmod,ls,cat,id,uname} \
    /usr/lib/systemd/{systemd,systemd-logind,systemd-journald,systemd-udevd} /usr/bin/systemd-sysusers \
    /usr/bin/dbus-broker* /usr/lib/security/*.so > libs
awk '$2 == "=>" && $3 ~ /^\// {print $3}' libs | sort -u | while read -r lib; do
    [[ -e root/usr/lib/${lib##*/} ]] || cp -L "$lib" root/usr/lib/
done
for exe in sandboxd sandboxfs; do
    debugfs -R "dump /usr/bin/$exe root/usr/bin/$exe" boot/image/rootfs.ext4
    chmod 755 "root/usr/bin/$exe"
done
vendor=kvm-intel
if grep -qw svm /proc/cpuinfo; then vendor=kvm-amd; fi
modprobe --show-depends "$vendor" > modules
i=0
while read -r action file _; do
    [[ $action == builtin ]] && continue
    [[ $action == insmod && $file == *.ko.zst ]]
    ((++i))
    zstd -dc "$file" > "root/module$i.ko"
done < modules
printf 'tom:x:1000:1000::/home/tom:/bin/bash\n' >> root/etc/passwd
printf 'tom:x:1000:\n' >> root/etc/group
printf 'tom:!:19000:0:99999:7:::\n' >> root/etc/shadow
cat > root/home/tom/.bash_profile <<'LOGIN'
set -e
test -t 0
test "$(id -un)" = tom
test -n "$XDG_SESSION_ID"
systemctl --user is-system-running --wait
systemd-run --user --wait --pipe -p Delegate=yes /bin/bash -ec '
    read -r path < /proc/self/cgroup
    cd "/sys/fs/cgroup/${path#0::}"
    mkdir child; rmdir child
'
echo LOGIN_OK
exit
LOGIN
touch root/etc/machine-id
ln -sf /usr/lib/systemd/system/multi-user.target root/etc/systemd/system/default.target
cat > root/etc/systemd/system/probe.service <<'UNIT'
[Unit]
After=systemd-udev-trigger.service
[Service]
ExecStart=/bin/bash /start
StandardError=journal+console
UNIT
ln -s ../probe.service root/etc/systemd/system/multi-user.target.wants/
cat > root/start <<'START'
set -e
for module in /module*.ko; do insmod "$module"; done
ip link set lo up
for port in /sys/class/virtio-ports/*; do
    mkdir -p /dev/virtio-ports
    ln -sf "../${port##*/}" "/dev/virtio-ports/$(cat "$port/name")"
done
mkdir -p /data /etc/gondolin
sandboxfs --mount /data --rpc-path /dev/virtio-ports/virtio-fs &
for ((i=0; i<100; i++)); do
    if grep -q ' /data fuse.sandboxfs ' /proc/mounts; then
        mount --bind /data/etc/gondolin /etc/gondolin
        exec sandboxd
    fi
    sleep .1
done
exit 1
START
chmod -R u+rX root
truncate -s 2G disk/arch.ext4
fakeroot bash -ec '
    chown -hR 0:0 root
    chown -hR 1000:1000 root/{home/tom,image,node_modules}
    mkfs.ext4 -q -d root disk/arch.ext4
'
sha256sum boot/kernel boot/initrd disk/arch.ext4
for pass in first second; do
    run "$pass"
    dumpe2fs -h disk/arch.ext4 | grep -Ex 'Filesystem state: +clean'
    e2fsck -fn disk/arch.ext4
done
