#!/usr/bin/bash
# Exercise real staging and freshness decisions without KVM, network or host caches.
set -euo pipefail
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
export HOME=$fixture/home
lib=$fixture/bin/.local/lib/zipline
runtime=$fixture/runtime
node=$(command -v node)
source bin/.local/lib/zipline/vm-disks.sh
bundle=$runtime/profile-v$generation.tar.gz
template=$runtime/ready-v$generation.ext4
base_image=$runtime/dev-v$generation.ext4
mkdir -p "$lib" "$runtime" "$fixture/arch" "$fixture/zsh" "$fixture/personal/.config/personal" "$HOME"
cp -R bin/.local/lib/zipline/{profile,vm-profile.sh,vm-build.sh,bundle.mts} "$lib/"
cp -R nvim "$fixture/"
cp arch/pnpm.versions "$fixture/arch/"
touch "$fixture/zsh/.zshrc" "$fixture/personal/.config/personal/alias" "$base_image"
cd "$fixture"
git init -q
git add nvim zsh personal
git -c user.name=fixture -c user.email=fixture@example.invalid commit -qm baseline
# shellcheck source=bin/.local/lib/zipline/vm-build.sh
source "$lib/vm-build.sh"
die() { echo "$*" >&2; exit 1; }
vm_image_check() { test -f "$1"; }
vm_task() {
    echo "$1" >>"$runtime/tasks"
    case $1 in
        profile)
            sleep 0.1
            gzip -c "$2/config/parsers.txt" >"$2/profile.tar.gz" ;;
        prepare)
            [[ ! -e $runtime/fail ]] || exit 1
            gzip -dc "$6" >"$4" ;;
    esac
}

# Concurrent opens share one build, even on first launch.
build_profile --auto & first=$!
build_profile --auto & second=$!
wait "$first"
wait "$second"
[[ $(wc -l <"$runtime/tasks") == 2 ]]
grep -qx markdown_inline "$template"
echo 'vim.g.test = 1' >>nvim/.config/nvim/init.lua
build_profile --auto
[[ $(wc -l <"$runtime/tasks") == 2 ]]

# Only parser names count, not host binaries. Failed preparation must leave
# both published artifacts and the freshness marker alone until a retry.
cache=$HOME/.local/share/nvim/lazy/nvim-treesitter/parser
mkdir -p "$cache"
touch "$cache/yaml.so" "$runtime/fail"
sha256sum "$bundle" "$template" "$runtime/profile-v$generation.inputs" "$bundle.digest" >before
build_profile --auto & failed=$!
if wait "$failed"; then exit 1; fi
sha256sum -c before
rm "$runtime/fail"
build_profile --auto
grep -qx yaml "$template"
echo changed >"$cache/yaml.so"
build_profile --auto
[[ $(wc -l <"$runtime/tasks") == 6 ]]

# Uncommitted lock updates and build recipe changes invalidate the stamp.
lock=nvim/.config/nvim/lazy-lock.json
jq '."nvim-treesitter".commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' "$lock" >new-lock
mv new-lock "$lock"
build_profile --auto
echo '# changed' >>"$lib/profile/build"
build_profile --auto
[[ $(wc -l <"$runtime/tasks") == 10 ]]
rm "$template"
build_profile --auto
[[ $(wc -l <"$runtime/tasks") == 11 && -s $template ]]
