#!/usr/bin/bash
# Host-side lifecycle tests use an isolated HOME and small fake disk files.
set -euo pipefail
cd "$(dirname "$0")/.."
node=$(command -v node)
export HOME
HOME=$(mktemp -d)
lib=$PWD/bin/.local/lib/zipline
mkdir -p "$HOME/.local/bin"
ln -s "$node" "$HOME/.local/bin/node"
trap 'rm -rf -- "$HOME"' EXIT
zl=bin/.local/scripts/zipline
root=$HOME/.local/state/sandbox
source bin/.local/lib/zipline/core.sh
source bin/.local/lib/zipline/vm-disks.sh
scope=$(jq -cn --arg home "$HOME" --argjson generation "$generation" '{selected:($home + "/fixture"), context:"", worktrees:[], generation:$generation}')
key=$(vm_key <<<"$scope")
id=${key:0:12}
dir=$root/vms/$key
mkdir -p "$dir"
printf 'irreplaceable\0data' >"$dir/root.ext4"
cp "$dir/root.ext4" "$HOME/original"
meta=$dir/root.ext4.origin.json
reset() {
    printf '%s\n' "$1" | script -qec "$zl vm-reset $id" /dev/null >"$HOME/prompt"
}
[[ $($zl vm-list) == *'unknown '*rebuild* ]]
echo '{' >"$meta"
[[ $($zl vm-list) == *'unknown '*rebuild* ]]
printf '%s\n' "$scope" >"$meta"
[[ $($zl vm-list) == *"$id "*stopped*current*fixture* ]]
# Reopening via a context member uses the same key. Changing the member
# set or opening a standalone checkout must not silently fork a workspace.
context=$(jq -c '.context = "/ctx" | .worktrees = [.selected]' <<<"$scope")
context_key=$(vm_key <<<"$context")
[[ $(jq -c '.selected = .context' <<<"$context" | vm_key) == "$context_key" && $context_key != "$key" ]]
if (vm_confirm_fork "$context" "$context_key") </dev/null 2>"$HOME/err"; then exit 1; fi
grep -q "related disk $id" "$HOME/err"
vm_confirm_fork "$scope" "$key"
vm_confirm_fork '{"selected":"/unrelated"}' "$context_key"
if $zl vm-reset "$id" </dev/null 2>/dev/null; then exit 1; fi
if reset $'\e'; then exit 1; fi
if reset 'dDELETE wrong-id'; then exit 1; fi
if $zl vm-backup '../' 2>/dev/null; then exit 1; fi
if flock "$dir" "$zl" vm-backup "$id" 2>/dev/null; then exit 1; fi
# An unsuccessful backup must never fall through to deletion.
touch "$root/vm-backups"
if reset "bDELETE $id"; then exit 1; fi
cmp "$HOME/original" "$dir/root.ext4"
rm "$root/vm-backups"
$zl vm-backup "$id"
cmp "$dir/root.ext4" "$root"/vm-backups/*/root.ext4
cmp "$meta" "$root"/vm-backups/*/root.ext4.origin.json
backup=$($zl vm-backups | awk 'NR==2 {print $1}')
[[ $backup == "$id."* ]]
if $zl vm-restore "$backup" 2>/dev/null; then exit 1; fi
touch "$dir/root.ext4.network.json" "$dir/root.ext4.refresh"
reset "dDELETE $id"
[[ ! -e $dir/root.ext4.network.json && ! -e $dir/root.ext4.refresh ]]
$zl vm-restore "$backup"
cmp "$dir/root.ext4" "$HOME/original"
# Missing disks require explicit, verified restore. Never discard a pending publication.
mv "$dir/root.ext4" "$dir/root.ext4.initializing"
if printf 'RESTORE %s\n' "$id" | script -qec "$zl vm-restore $backup" /dev/null >"$HOME/prompt"; then exit 1; fi
mv "$dir/root.ext4.initializing" "$HOME/missing"
if $zl vm-restore "$backup" </dev/null 2>/dev/null; then exit 1; fi
if printf 'cancel\n' | script -qec "$zl vm-restore $backup" /dev/null >"$HOME/prompt"; then exit 1; fi
[[ ! -e $dir/root.ext4 && -f $meta ]]
printf 'RESTORE %s\n' "$id" | script -qec "$zl vm-restore $backup" /dev/null >"$HOME/prompt"
cmp "$meta" "$dir"/.orphan.*/origin.json
cmp "$dir/root.ext4" "$HOME/original"
printf tampered >>"$root"/vm-backups/*/root.ext4
reset "dDELETE $id"
if $zl vm-restore "$backup" >"$HOME/err" 2>&1; then exit 1; fi
grep -q 'verification failed' "$HOME/err"
[[ ! -e $meta && ! -e $dir/root.ext4 ]]
cp "$HOME/original" "$dir/root.ext4"
reset "bDELETE $id"
[[ ! -e $dir/root.ext4 && $(find "$root/vm-backups" -name root.ext4 | wc -l) == 2 ]]
cp "$HOME/original" "$dir/root.ext4"
reset "dDELETE $id"
[[ ! -e $dir/root.ext4 && $(find "$root/vm-backups" -name root.ext4 | wc -l) == 2 ]]
for i in {1..17}; do
    fixture=$(printf '%s/vms/%064x' "$root" "$i")
    mkdir "$fixture"
    echo data >"$fixture/root.ext4"
    touch -d "$((i + 30)) days ago" "$fixture/root.ext4"
    if (( i == 15 )); then [[ -z $(vm_candidates) ]]; fi
done
[[ $(vm_notice) == '2 inactive VM(s)'* ]]
[[ $(vm_candidates | wc -l) == 2 ]]
[[ $(vm_candidates) == *'Git unknown'* ]]
selected=$(vm_candidates | awk 'NR == 1')
# A new launch between selection and confirmation invalidates the row.
fzf() { touch "$fixture/root.ext4"; printf '%s\n' "$selected"; }
if (vm_review) 2>"$HOME/err"; then exit 1; fi
grep -q 'disk changed' "$HOME/err"
[[ -f $fixture/root.ext4 && $(vm_candidates | wc -l) == 2 ]]
unset -f fzf
echo 'VM inventory, lock, verified restore, corruption refusal and destructive confirmation passed.'
