#!/usr/bin/bash
# Stage only reviewed config and committed source, never host plugin working
# trees, caches, credentials, native modules or login scripts.
set -euo pipefail
lib=$(dirname "$(realpath "$0")")
repo=$(realpath "$lib/../../../..")
nvim=$repo/nvim/.config/nvim
# Only names cross from the host parser cache. Compile fresh from pinned
# sources even when the workstation has a different ABI or libc.
parsers() {
    local file name
    {
        cat "$nvim/parsers.txt"
        for file in "$HOME/.local/share/nvim/lazy/nvim-treesitter/parser/"*.so; do
            [[ -f $file ]] || continue
            name=${file##*/}
            [[ $name =~ ^[a-zA-Z0-9_]+\.so$ ]] || continue
            printf '%s\n' "${name%.so}"
        done
    } | LC_ALL=C sort -u
}

# Hash software inputs only. Shell/editor preferences are overlaid separately
# on every boot. Use relative paths so moving the checkout doesn't invalidate it.
if [[ $1 == --digest ]]; then
    cd "$repo"
    {
        sha256sum bin/.local/lib/zipline/{vm-profile.sh,profile/{build,install,plugins,parsers.lua,node,node.versions,toolchain-env}} arch/pnpm.versions
        jq -ceS 'map_values(.commit)' "$nvim/lazy-lock.json"
        parsers
    } | sha256sum | cut -d' ' -f1
    exit
fi

tmp=$1
out=$tmp/config
mkdir -p "$out/lazy"
git -C "$repo" archive HEAD nvim/.config/nvim/{init.lua,lsp,lua} | tar -xf - --strip-components=2 -C "$out"
rm -f "$out/nvim/lua/tom/lazy/copilot.lua"
# Only import lock data, not uncommitted editor code, into the online builder.
jq -eS 'map_values({branch, commit})' "$nvim/lazy-lock.json" >"$out/nvim/lazy-lock.json"
parsers >"$out/parsers.txt"
git -C "$repo" show HEAD:zsh/.zshrc >"$out/zshrc"
git -C "$repo" show HEAD:personal/.config/personal/alias >"$out/alias"
cp "$lib/profile/"{.zshrc,p10k.zsh,build,install,parsers.lua,node.versions,toolchain-env} "$out/"
cp "$lib/profile/node" "$out/node-shim"
cp "$repo/arch/pnpm.versions" "$out/"

# Local objects are an optional download cache. Missing pinned revisions are
# fetched by the disposable builder, not by the developer's host or workspace.
source_tree() {
    local path=$1 url=$2 rev=$3 dest=$4
    [[ $rev =~ ^[0-9a-f]{40}$ ]] || exit 1
    if [[ -d $path/.git ]] && git --no-lazy-fetch -C "$path" cat-file -e "$rev^{commit}" 2>/dev/null; then
        mkdir -p "$out/$dest"
        git --no-lazy-fetch -C "$path" archive "$rev" | tar -xf - -C "$out/$dest"
    else
        printf '%s %s %s\n' "$dest" "$url" "$rev" >>"$out/downloads"
    fi
}
: >"$out/downloads"
source_tree "$HOME/.oh-my-zsh" ohmyzsh/ohmyzsh 85eb471f60886ff4344dc7ede65b247640ccb287 omz
source_tree "$HOME/.oh-my-zsh/custom/themes/powerlevel10k" romkatv/powerlevel10k 604f19a9eaa18e76db2e60b8d446d5f879065f90 omz/custom/themes/powerlevel10k
# Known sources also work on a fresh host. For newly locked plugins only
# accept canonical public GitHub coordinates, never a local or credentialed
# URL. Fetch those in the builder instead of exporting private Git objects.
declare -A projects
while read -r name url; do projects[$name]=$url; done <"$lib/profile/plugins"
jq -er 'to_entries[] | [.key, .value.commit] | @tsv' "$out/nvim/lazy-lock.json" >"$tmp/pins"
while read -r name rev; do
    case $name in copilot.vim|mason-lspconfig.nvim|workspace-diagnostics.nvim) continue ;; esac
    [[ $name =~ ^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$ && $rev =~ ^[0-9a-f]{40}$ ]] || exit 1
    path=$HOME/.local/share/nvim/lazy/$name
    if [[ -n ${projects[$name]:-} ]]; then
        source_tree "$path" "${projects[$name]}" "$rev" "lazy/$name"
    else
        origin=$(git config --no-includes --file "$path/.git/config" --get remote.origin.url)
        [[ ${origin%.git} =~ ^https://github\.com/([a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+)$ ]] || {
            printf 'Unsupported plugin source for %s\n' "$name" >&2; exit 1; }
        printf 'lazy/%s %s %s\n' "$name" "${BASH_REMATCH[1]}" "$rev" >>"$out/downloads"
    fi
done <"$tmp/pins"
tar --owner=0 --group=0 -C "$out" -cf "$tmp/config.tar" .
