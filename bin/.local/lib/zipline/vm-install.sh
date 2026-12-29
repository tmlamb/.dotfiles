#!/usr/bin/bash
# Install outside both the checkout and the per-project writable state.
set -euo pipefail
umask 077
root=$HOME/.local/state/sandbox
version=0.15.0
build=4f070f59-d228-53fd-bdcc-0ad0c8c9e7f9
[[ -r /dev/kvm && -w /dev/kvm ]] || { echo 'Gondolin requires KVM' >&2; exit 1; }
[[ -x /usr/bin/qemu-system-x86_64 ]] || {
    echo 'Install qemu-system-x86 first' >&2; exit 1;
}
mkdir -p "$root"
cd "$root"
[[ $PWD == "$(pwd -P)" && -O . && ! -L . ]] || exit 1
if [[ -d gondolin-$version ]]; then echo "Already installed: $root/gondolin-$version"; exit; fi
tmp=$(mktemp -d "$root/.install.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
# vm.sh deliberately restricts PATH to /usr/bin. A fresh managed Node
# installation need not have distro node or npm installed as well.
node=$HOME/.local/bin/node
npm=$HOME/.local/lib/node_modules/npm/bin/npm-cli.js
[[ -x $node && -f $npm ]] || { echo 'Install the managed Node and npm distribution first' >&2; exit 1; }
"$node" "$npm" install --prefix . --ignore-scripts --no-audit --no-fund "@earendil-works/gondolin@$version"
g=node_modules/.bin/gondolin
# Inspect pulls a missing build by ID. Never substitute a moving tag.
assets=$("$node" "$g" image inspect "$build" | awk -F ': ' '$1 == "assetDir" {print $2}')
[[ -n $assets ]]
cp -R -- "$assets" image
(
    cd image
    echo '7e4f6ec1e204a02a3784c9a3ae07125327227d8f5236fc003d6f7df445b41a8b  manifest.json' | sha256sum -c -
    jq -r '. as $m | .assets | to_entries[] | "\($m.checksums[.key])  \(.value)"' manifest.json | sha256sum -c -
)
mv -T "$tmp" "$root/gondolin-$version"
trap - EXIT
echo "Installed: $root/gondolin-$version"
