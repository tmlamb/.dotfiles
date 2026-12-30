#!/usr/bin/bash
# Run only in a new private build directory, never against an existing Lab disk.
set -euo pipefail
umask 077
export PATH=/usr/bin LC_ALL=C
lib=$(dirname "$(realpath "$0")")
repo=$(realpath "$lib/../../../../..")
manifest=$lib/../runtime.json
version=$(jq -er .gondolin.version "$manifest")
gen=$(jq -er .image.generation "$manifest")
pi=$(jq -er .guest.pi "$manifest")
runtime=$HOME/.local/state/sandbox/gondolin-$version
mkdir -p boot payload seed/home/{.local/{bin,state,lib},.ssh,.dotfiles,ansible/tasks}
# The Ansible checkout also contains private data. Never copy it wholesale or
# evaluate its playbook on the host. Include only the required local task graph.
for file in local.yml tasks/{lab,dotfiles,node-setup,zsh-setup,release-tools,sandbox}.yml; do
    src=$HOME/ansible/$file
    [[ -f $src && $(realpath "$src") == "$src" ]] || { echo "Missing trusted $src" >&2; exit 1; }
    install -m600 "$src" "seed/home/ansible/$file"
done
(cd seed/home/ansible && sha256sum local.yml tasks/*.yml) > seed/ansible.sha256
# Only a source snapshot. No working tree, Git configuration, remotes or history.
revision=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" archive "$revision" bin arch tests docs install README.md stowdirs .gitignore \
    tmux nvim zsh pi pi-broker personal/.config/personal/{alias,env} | tar -C seed/home/.dotfiles -xf -
printf '%s\n' "$revision" > seed/revision
python -I "$lib/packages.py"
cp "$lib/configure" seed/
# The prepared bundle includes a superset of the guest's default parsers.
# Verify freshness before adapting its stamp to the guest's empty parser cache.
git -C "$repo" diff --quiet HEAD -- arch/pnpm.versions nvim/.config/nvim/{parsers.txt,lazy-lock.json} \
    bin/.local/lib/zipline/{profile,vm-profile.sh} || { echo 'Commit profile inputs first' >&2; exit 1; }
cp "$repo/pi-broker/.local/lib/pi-broker/extension.ts" seed/broker.ts
ssh-keygen -q -N '' -t ed25519 -f client
cp client.pub seed/home/.ssh/authorized_keys
ssh-keygen -q -N '' -t ed25519 -f seed/ssh_host_ed25519_key
printf 'zipline-lab %s\n' "$(<seed/ssh_host_ed25519_key.pub)" > known_hosts
# Provide caches, not installed shims: Ansible runs the normal n and Corepack steps.
node_version=$("$HOME/.local/bin/node" -p process.versions.node)
[[ $node_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
printf '%s\n' "$node_version" > seed/node-version
mkdir -p seed/home/.local/n/versions/node seed/home/.cache/node/corepack/v1/pnpm
cp -a "$HOME/.local/n/versions/node/$node_version" seed/home/.local/n/versions/node/
tar -czf seed/n.tgz --transform='s,^,package/,' -C "$HOME/.local/.npm-global/lib/node_modules/n" bin package.json LICENSE README.md
while read -r pin; do
    [[ $pin =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    cp -a "$HOME/.cache/node/corepack/v1/pnpm/$pin" seed/home/.cache/node/corepack/v1/pnpm/
done < seed/home/.dotfiles/arch/pnpm.versions
# Only committed framework and plugin sources, no host caches or Git metadata.
git -C "$HOME/.oh-my-zsh" archive --prefix=.oh-my-zsh/ HEAD > seed/zsh.tar
git -C "$HOME/.oh-my-zsh/custom/themes/powerlevel10k" archive --prefix=.oh-my-zsh/custom/themes/powerlevel10k/ HEAD > theme.tar
tar -Af seed/zsh.tar theme.tar
# Powerlevel10k normally downloads this on the first interactive prompt.
install -Dm755 "$HOME/.cache/gitstatus/gitstatusd-linux-x86_64" \
    seed/home/.cache/gitstatus/gitstatusd-linux-x86_64
mkdir -p seed/home/.local/share/nvim/lazy
jq -er 'to_entries[] | [.key, .value.commit] | @tsv' seed/home/.dotfiles/nvim/.config/nvim/lazy-lock.json > plugins
while read -r plugin commit; do
    [[ $plugin =~ ^[a-zA-Z0-9_][a-zA-Z0-9._-]*$ && $commit =~ ^[a-f0-9]{40}$ ]]
    git --no-lazy-fetch -C "$HOME/.local/share/nvim/lazy/$plugin" archive --prefix="$plugin/" "$commit" |
        tar -C seed/home/.local/share/nvim/lazy -xf -
done < plugins
cp -a "$HOME/.pi/agent/install/releases/$pi/node_modules" seed/pi
cp -a "$repo/pi/node_modules" seed/home/.dotfiles/pi/
node --input-type=module - "$lib/../vm-pi.mts" <<'JS'
import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
const { piProfile } = await import(process.argv[2]);
const { files, defaults } = piProfile(process.env.HOME);
for (const [name, data] of Object.entries({ ...files, 'settings.json': JSON.stringify(defaults ?? {}) })) {
  const path = `seed/home/.pi/agent/${name}`;
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, data);
}
JS
# Only the trusted software templates. Never copy vms/, backups or broker state.
(
    cd "$runtime"
    exec 8<build.lock
    flock -s 8
    [[ $(bash "$lib/../vm-profile.sh" --digest) == "$(<"profile-v$gen.inputs")" ]] || {
        echo 'Refresh the trusted Zipline profile first' >&2; exit 1;
    }
    tar -Scf - image node_modules package.json package-lock.json "dev-v$gen.ext4" \
        "ready-v$gen.ext4" "profile-v$gen.tar.gz" "profile-v$gen.inputs"
) > seed/runtime.tar
printf 'gondolin-%s\n' "$version" > seed/runtime
bsdtar -xOf seed/packages/linux-[0-9]* 'usr/lib/modules/*/vmlinuz' > boot/kernel
[[ -s boot/kernel ]]
# The provisioning kernel and pacman run in the VM. No host mounts or sudo.
mkdir -p payload/{dev,proc,sys,run,tmp,mnt,seed,etc,usr/bin,usr/lib}
ln -s usr/lib payload/lib
ln -s usr/lib payload/lib64
ln -s usr/bin payload/bin
for file in /usr/bin/{bash,mount,umount,pacman,mkdir,chroot,sync,ln,rm} /usr/lib/initcpio/busybox; do
    install -m755 "$file" "payload/usr/bin/${file##*/}"
    ldd "$file" > libs
    while read -r dep; do cp -L "$dep" payload/usr/lib/; done < <(
        awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\// {print $1}' libs)
done
install -m755 "$lib/provision" payload/init
(cd payload && find . -print0 | cpio --quiet --owner=0:0 -0 -o -H newc) > boot/install.cpio
truncate -s "$(($(du -sm seed | cut -f1) + 1536))M" boot/seed
mkfs.ext4 -q -m0 -d seed boot/seed
truncate -s 96G disk
mkfs.ext4 -q -m1 disk
