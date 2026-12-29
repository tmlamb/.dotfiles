#!/usr/bin/bash -p
# Host preflight for one VM input. Never run project Git to discover trust.
set -euo pipefail
export PATH=/usr/bin LC_ALL=C
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
source "$lib/core.sh"

canonical() {
    [[ $1 != *[[:cntrl:]]* && $(realpath -e -- "$1") == "$1" && ! -L $1 ]] || die "unsafe path: $1"
}

check_mounts() {
    local mounts encoded target root
    mounts=$(findmnt --raw --noheadings --output TARGET) || die 'cannot inspect mount table'
    while IFS= read -r encoded; do
        printf -v target '%b' "$encoded"
        for root in "$@"; do
            [[ $target != "$root" && $target != "$root/"* ]] || die "unexpected mount: $target"
        done
    done <<<"$mounts"
}

check_registration() {
    local tree=$1 bare=${1%/*}/.bare admin line entry
    canonical "$bare"
    [[ $tree != "$bare" && -d $bare && -O $bare && -f $tree/.git && ! -L $tree/.git ]] || die 'not a Zipline worktree'
    [[ -f $bare/HEAD && -d $bare/objects && -d $bare/refs ]] || die 'missing common Git metadata'
    for entry in HEAD objects refs packed-refs shallow worktrees; do
        [[ ! -L $bare/$entry ]] || die 'symlinked Git metadata'
    done
    check_mounts "$tree" "$bare"
    IFS= read -r line <"$tree/.git" || die 'invalid gitfile'
    admin=${line#gitdir: }
    [[ $line == "gitdir: $admin" && ${admin%/*} == "$bare/worktrees" && -d $admin ]] || die 'invalid gitfile path'
    canonical "$admin"
    for entry in commondir gitdir HEAD; do
        [[ -f $admin/$entry && ! -L $admin/$entry ]] || die "missing worktree $entry"
    done
    [[ $(<"$admin/commondir") == ../.. && $(<"$admin/gitdir") == "$tree/.git" ]] || die 'mismatched worktree registration'
}

check_directory() {
    local dir=$1 agent=${2:-on} profile target problem
    [[ $dir == "$HOME/workspaces/"* || $dir == "$HOME/go/src/"* ]] || die 'VM import accepts only writable development directories under ~/workspaces or ~/go/src'
    [[ $dir/ != */.git/* && $dir/ != */.bare/* ]] || die 'cannot import Git metadata as a directory'
    [[ $agent == on || $agent == off ]] || die 'invalid agent policy'
    # A relocated credential or tool directory must not become a project.
    for profile in "$HOME"/{.ssh,.gnupg,.aws,.kube,.docker,.password-store,.pki,.mozilla,.azure,.npm,.claude,.pulumi,.expo,.dropbox,.zen,.pi/agent,.local/share/keyrings,.local/share/opencode} \
        "$HOME/.config"/{gh,gcloud,Bitwarden,keepassxc,github-copilot,google-chrome,chromium,mozilla} \
        "$HOME"/{.config,.cache,.local,.dotfiles,.pi,.agents,.oh-my-zsh,bin,go/bin,.local/bin,.local/scripts,.local/lib,.local/share/nvim} "$lib/../.."; do
        [[ -d $profile ]] || continue
        target=$(realpath -e -- "$profile")
        [[ $dir/ != "$target/"* && $target/ != "$dir/"* ]] || die 'directory overlaps a host profile or tool directory'
    done
    check_mounts "$dir"
    problem=$(cd -- "$dir" && find . -xdev -mindepth 1 \
        \( \( -name .git ! -path ./.git -o -name .bare -o -name .zipline.json \) -printf 'nested repository or context' -quit \) -o \
        \( ! -type d ! -type f ! -type l -printf 'socket, FIFO or device' -quit \) -o \
        \( -type f -links +1 -printf 'hard-linked file' -quit \)) || die 'cannot inspect directory contents'
    [[ -z $problem ]] || die "directory contains a $problem; select a narrower directory"
    if [[ -e $dir/.git || -L $dir/.git ]]; then
        [[ -d $dir/.git && ! -L $dir/.git && -f $dir/.git/HEAD ]] || die 'expected a standalone checkout or registered worktree'
    fi
    # Policy is part of the persistent disk key. Keep its canonical shape.
    jq -cn --arg agent "$agent" '{class:"development",access:"read-write",agent:$agent,approval:false}'
}

canonical "$HOME"
canonical "${2:?missing VM source path}"
[[ $EUID != 0 && -O $HOME && $HOME == /home/* && ${HOME#/home/} != */* && $2 == "$HOME/"* && -O $2 && -d $2 ]] || die 'expected a user-owned project below home'
state=$HOME/.local/state/sandbox
for reserved in "$state" "$HOME"/{.pi/agent/install,.local/bin/node,.local/lib/node_modules/npm,.local/lib/node_modules/corepack,.cache/node/corepack}; do
    [[ $2/ != "$reserved/"* && $reserved/ != "$2/"* ]] || die "project overlaps $reserved"
done
check_mounts "$state"
case $1 in
    worktree) check_registration "$2" ;;
    directory) check_directory "$2" "${3:-on}" ;;
    context)
        check_mounts "$2"
        for file in .zipline.json AGENTS.md; do
            [[ -f $2/$file && ! -L $2/$file && -O $2/$file ]] || die "invalid context file: $file"
        done ;;
    *) die 'unknown VM source kind' ;;
esac
