#!/usr/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
export HOME=$fixture/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null STOW_FOLDERS=bin
unset DOTFILES DOTFILES_UPDATING
upstream=$fixture/upstream
repo=$HOME/.dotfiles
scripts=$HOME/.local/scripts
mkdir -p "$upstream/bin/.local/scripts" "$upstream/tmux" "$HOME"
cp -R install stowdirs .githooks "$upstream/"
cp bin/.local/scripts/dotfiles-update "$upstream/bin/.local/scripts/"
cd "$upstream"
git init -q -b main
git config user.name Fixture
git config user.email fixture@example.org
touch bin/.local/scripts/{old,gone,private} tmux/{.other,.keep}
git add .
git commit -qm initial
git clone -q . "$repo"
git -C "$repo" config core.hooksPath .githooks
STOW_FOLDERS=bin,tmux "$repo/stowdirs" --apply
ln -sfn missing "$scripts/private"
ln -s gone "$scripts/alias"

git mv bin/.local/scripts/{old,new}
git rm -q bin/.local/scripts/{gone,private} tmux/.other
git commit -qm rename
git -C "$repo" pull --ff-only >pull.log 2>&1
[[ $(grep -c 'Checking Stow packages' pull.log) == 1 ]]
[[ -f $scripts/new && ! -L $scripts/old && ! -L $scripts/gone ]]
[[ -L $scripts/private && -L $scripts/alias && -L $HOME/.other ]]
STOW_FOLDERS=tmux "$repo/stowdirs" >preview 2>&1
grep -q 'Stale link:' preview
[[ -L $HOME/.other ]]
STOW_FOLDERS=tmux "$repo/stowdirs" --apply
[[ ! -L $HOME/.other ]]

git mv bin/.local/scripts/{new,latest}
git commit -qm update
touch "$scripts/latest"
if "$scripts/dotfiles-update" >update.log 2>&1; then exit 1; fi
grep -q 'resolve conflicts manually' update.log
[[ -L $scripts/new && ! -L $scripts/latest ]]
rm "$scripts/latest"
"$scripts/dotfiles-update"
[[ ! -L $scripts/new && -f $scripts/latest ]]
git mv bin/.local/scripts/{latest,final}
git commit -qm final
"$scripts/dotfiles-update" >update.log 2>&1
[[ $(grep -c 'Checking Stow packages' update.log) == 1 ]]
[[ -f $scripts/final && ! -L $scripts/latest ]]

git -C "$repo" switch -qc dev
if "$scripts/dotfiles-update"; then exit 1; fi
git mv bin/.local/scripts/{final,dev}
git commit -qm dev
git -C "$repo" pull --ff-only origin main
[[ -L $scripts/final && ! -L $scripts/dev ]]
