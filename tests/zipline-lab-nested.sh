#!/usr/bin/bash
# Offline hardware gate: boot Arch Linux under KVM twice, without a disk or NIC.
set -euo pipefail
export PATH=/usr/bin LC_ALL=C
umask 077
here=$(dirname "$(realpath "$0")")
expected=(OUTER_READY INNER_BOOTED INNER_STOPPED)
if (( $# > 1 )) || [[ ${1:-} != '' && $1 != --gondolin ]]; then echo 'Usage: zipline-lab-nested.sh [--gondolin]' >&2; exit 2; fi
kernel=/usr/lib/modules/$(uname -r)/vmlinuz
[[ -r $kernel && -w /dev/kvm ]] || { echo 'Need the running Arch kernel image and KVM access' >&2; exit 1; }
if grep -qw svm /proc/cpuinfo; then vendor=kvm-amd; else vendor=kvm-intel; fi
work=$(mktemp -d /tmp/zipline-lab.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
root=$work/root
mkdir -p "$root"/{dev,proc,sys,tmp,usr/bin,usr/lib,usr/share/qemu} "$work/boot"
ln -s usr/lib "$root/lib"
ln -s usr/lib "$root/lib64"

# Resolve libraries for distro executables only, never files from a project.
add_tools() {
    local exe lib
    for exe; do
        [[ $exe == /* ]] || exe=/usr/bin/$exe
        install -m755 "$exe" "$root/usr/bin/${exe##*/}"
        ldd "$exe" > "$work/libs"
        while read -r lib; do
            cp -L "$lib" "$root/usr/lib/"
        done < <(awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\// {print $1}' "$work/libs")
    done
}
pack() {
    (cd "$root" && find . -print0 | cpio --quiet -0 -o -H newc) > "$1"
}
add_tools bash /usr/lib/initcpio/busybox
cat > "$root/init" <<'INNER'
#!/usr/bin/bash
echo ZIPLINE_LAB_INNER_BOOTED
exec /usr/bin/busybox poweroff -f
INNER
chmod 755 "$root/init"
pack "$work/inner.cpio"
mv "$work/inner.cpio" "$root/inner.cpio"
add_tools mount insmod qemu-system-x86_64
cp /usr/share/qemu/{bios-256k.bin,linuxboot_dma.bin,kvmvapic.bin} "$root/usr/share/qemu/"
cp "$kernel" "$root/vmlinuz"
if [[ ${1:-} == --gondolin ]]; then
    manifest=$here/../bin/.local/lib/zipline/runtime.json
    version=$(jq -er .gondolin.version "$manifest")
    runtime=$HOME/.local/state/sandbox/gondolin-$version
    add_tools ip node
    cp /usr/share/qemu/bios-microvm.bin "$root/usr/share/qemu/"
    cp -a "$runtime/image" "$runtime/node_modules" "$root/"
    jq -e --arg v "$version" '.version == $v' \
        "$root/node_modules/@earendil-works/gondolin/package.json" >/dev/null
    (
        cd "$root/image"
        printf '%s  manifest.json\n' "$(jq -er .gondolin.manifestSha256 "$manifest")" | sha256sum -c --quiet -
        jq -r '. as $m | .assets | to_entries[] | "\($m.checksums[.key])  \(.value)"' manifest.json | sha256sum -c --quiet -
    )
    cp "$here/zipline-lab-gondolin.mjs" "$root/probe.mjs"
    expected+=(GONDOLIN_OK)
fi
modprobe --show-depends "$vendor" > "$work/modules"
i=0
while read -r action file _; do
    [[ $action == builtin ]] && continue
    [[ $action == insmod && $file == *.ko.zst ]] || exit 1
    printf -v target '/module%03d.ko' "$((++i))"
    zstd -dc "$file" > "$root$target"
done < "$work/modules"
cat > "$root/init" <<'OUTER'
#!/usr/bin/bash
set -eu
export PATH=/usr/bin
trap 'exec busybox poweroff -f' EXIT
mount -t devtmpfs devtmpfs /dev
mount -t proc proc /proc
mount -t sysfs sysfs /sys
for module in /module*.ko; do insmod "$module"; done
[[ -c /dev/kvm && $(echo /sys/class/net/*) == /sys/class/net/lo ]]
echo ZIPLINE_LAB_OUTER_READY
qemu-system-x86_64 -no-user-config -nodefaults -machine q35,accel=kvm -cpu host \
    -m 512 -nic none -display none -monitor none -serial stdio -no-reboot \
    -kernel /vmlinuz -initrd /inner.cpio -append 'console=ttyS0 quiet panic=1'
echo ZIPLINE_LAB_INNER_STOPPED
if [[ -f /probe.mjs ]]; then
    export HOME=/tmp
    ip link set lo up
    node /probe.mjs
fi
OUTER
pack "$work/boot/lab.cpio"

# Do not connect a guest-controlled serial stream to the host terminal.
log=$work/serial
check_boot() {
    systemd-run --user --quiet --wait --collect --pipe \
        -p PrivateNetwork=yes -p PrivateIPC=yes -p PrivateTmp=yes \
        -p PrivateDevices=yes -p BindPaths=/dev/kvm -p ProtectHome=yes \
        -p ProtectProc=invisible -p ProtectSystem=strict -p NoNewPrivileges=yes \
        -p 'InaccessiblePaths=/run /var -/mnt -/media -/srv -/opt' \
        -p 'SystemCallFilter=~connect bind listen accept accept4' \
        -p "BindReadOnlyPaths=$work/boot:/tmp/boot" \
        -p LimitFSIZE=1M -p LimitCORE=0 -p MemoryMax=5G -p CPUQuota=200% -p TasksMax=64 -p RuntimeMaxSec=90 \
        /usr/bin/env -i PATH=/usr/bin HOME=/tmp /usr/bin/qemu-system-x86_64 \
        -no-user-config -nodefaults -machine q35,accel=kvm -cpu host -smp 2 \
        -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny \
        -m 4096 -nic none -display none -monitor none -serial stdio -no-reboot \
        -kernel "$kernel" -initrd /tmp/boot/lab.cpio -append 'console=ttyS0 quiet panic=1' \
        </dev/null > "$log" 2>&1 || return 1
    tr -d '\r' < "$log" | grep -x 'ZIPLINE_LAB_.*' > "$work/result" || return 1
    diff -u <(printf 'ZIPLINE_LAB_%s\n' "${expected[@]}") "$work/result" > /dev/null
}
if ! check_boot; then
    tail -c 2048 "$log" | cat -v >&2
    exit 1
fi
echo "PASS: offline nested KVM: ${expected[*]}"
