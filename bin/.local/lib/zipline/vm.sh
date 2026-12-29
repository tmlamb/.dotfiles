#!/usr/bin/bash -p
# Trusted host entry points. The VM never gets a tmux socket or a host mount.
set -euo pipefail
umask 077
export PATH=/usr/bin
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
source "$lib/core.sh"
source "$lib/git.sh"
root=$HOME/.local/state/sandbox
runtime=$root/gondolin-0.15.0
cache=/run/user/$UID/zipline-vm
node=$HOME/.local/bin/node
cli=$runtime/node_modules/.bin/gondolin
# shellcheck source=bin/.local/lib/zipline/vm-disks.sh
source "$lib/vm-disks.sh"
# shellcheck source=bin/.local/lib/zipline/vm-owner.sh
source "$lib/vm-owner.sh"
template=$runtime/ready-v$generation.ext4
base_image=$runtime/dev-v$generation.ext4
bundle=$runtime/profile-v$generation.tar.gz
source "$lib/vm-build.sh"

seed() {
    local kind=$1 dir=$2 ref
    case $kind in
        git)
            ref=$(zipline_git -C "$dir" symbolic-ref HEAD) || die "expected a checked out branch: $dir"
            zipline_git -C "$dir" bundle create - HEAD "$ref" ;;
        directory) exec tar -C "$dir" --one-file-system --exclude=.git --exclude=.ssh --exclude=.gnupg --exclude=.aws --exclude=.kube -cf - . ;;
        context) exec tar -C "$dir" -cf - .zipline.json AGENTS.md ;;
    esac
}

confirm_vm_import() {
    local selected=$1 agent=$2 answer sensitive
    if [[ -e $selected/.git ]]; then
        [[ $agent == on ]] || return 0
        printf 'Zipline: import committed Git history from %q into a private VM disk.\n' "$selected" >&2
    else
        sensitive=$(find "$selected" -xdev \( -name .git -o -name .ssh -o -name .gnupg -o -name .aws -o -name .kube \) -print -quit) || die 'cannot inspect directory'
        [[ -z $sensitive ]] || die 'directory contains nested Git or credential metadata; choose a narrower development directory'
        printf 'Zipline: copy %q to a private VM disk, INCLUDING hidden files and local configuration. Check for secrets first.\n' "$selected" >&2
    fi
    printf 'Agent: %s. No automatic write-back. An enabled agent can transmit files via the model broker.\n' "$agent" >&2
    [[ -t 0 && -t 2 ]] || die 'interactive confirmation required for directory import'
    read -rp 'Import this directory? [y/N] ' answer || die 'cancelled'
    [[ $answer == [yY] ]] || die 'cancelled; directory not imported'
}

start() {
    local server=$1 session=$2 scope=$3 port=$4 key unit dir tree selected='' agent policy
    [[ -r /dev/kvm && -w /dev/kvm ]] || die 'KVM unavailable'
    if jq -e '.kind == "directory"' <<<"$scope" >/dev/null; then
        jq -e '.policy.class == "development" and .policy.access == "read-write"' <<<"$scope" >/dev/null ||
            die 'VM import accepts only writable development directories or registered worktrees'
        selected=$(jq -er .selected <<<"$scope")
        agent=$(jq -er .policy.agent <<<"$scope")
        policy=$(/usr/bin/bash -p "$lib/vm-paths.sh" directory "$selected" "$agent") || die 'invalid VM directory'
        jq -e --argjson policy "$policy" '.policy == $policy and .context == "" and .worktrees == []' <<<"$scope" >/dev/null || die 'VM directory policy changed; reopen the picker'
    else
        local context
        context=$(jq -er .context <<<"$scope")
        if [[ -n $context ]]; then /usr/bin/bash -p "$lib/vm-paths.sh" context "$context"; fi
        while IFS= read -r tree; do
            /usr/bin/bash -p "$lib/vm-paths.sh" worktree "$tree"
        done < <(jq -r '.worktrees[]' <<<"$scope")
    fi
    # A context opened via a member is the same disk. Network changes don't
    # silently fork the user's files. The systemd unit serializes ownership.
    key=$(vm_key <<<"$scope")
    unit=zipline-vm-$key
    dir=$root/vms/$key
    mkdir -p "$dir" "$cache"
    vm_lock "$dir"
    local rebuild=false sources
    # Only resume an interrupted import after its metadata was published.
    if [[ ! -e $dir/root.ext4 && -e $dir/root.ext4.origin.json ]]; then
        [[ -f $dir/root.ext4.initializing && $(vm_key <"$dir/root.ext4.origin.json") == "$key" ]] ||
            die 'workspace disk missing; metadata retained. Check vm-backups before recreating.'
        vm_image_check "$dir/root.ext4.initializing" 34359738368
        mv -T -- "$dir/root.ext4.initializing" "$dir/root.ext4"
        printf 'Zipline: finished interrupted VM import for %s.\n' "${key:0:12}" >&2
    fi
    sources=$(vm_sources "$scope") || die 'cannot identify VM source paths'
    if [[ -f $dir/root.ext4 && $(vm_generation "$dir") == "$generation" ]]; then
        vm_image_check "$dir/root.ext4" 34359738368
        [[ $(vm_key <"$dir/root.ext4.origin.json") == "$key" ]] || die 'workspace metadata does not match the disk'
        jq -e --argjson sources "$sources" '.sources == null or
            (.sources | to_entries | map(.key as $i | .value | .repo //= $sources[$i].repo)) == $sources' \
            "$dir/root.ext4.origin.json" >/dev/null ||
            die "host branch, GitHub origin or directory identity changed; disk ${key:0:12} was not opened. See vm-list, vm-backup and vm-recover."
    fi
    if [[ -e $dir/root.ext4 && $(vm_generation "$dir") != "$generation" ]]; then
        printf 'Zipline: incompatible workspace VM (%s). A rebuild is required before launch.\n' "${key:0:12}" >&2
        rebuild=true
    fi
    if [[ ! -e $dir/root.ext4 || $rebuild == true ]]; then
        if [[ $rebuild == false ]]; then vm_confirm_fork "$scope" "$key"; fi
        # Report import refusals in the picker, before allocating the VM disk.
        local changes
        while IFS= read -r tree; do
            [[ -e $tree/.git ]] || continue
            changes=$(zipline_git -C "$tree" status --porcelain --untracked-files=normal) || die "cannot inspect $tree"
            [[ -z $changes ]] || die "first VM launch requires a clean worktree: $tree. Commit or stash changes (including untracked files), or select a fresh branch."
            zipline_git -C "$tree" rev-parse --verify -q HEAD >/dev/null || die "VM import requires an initial commit in $tree"
        done < <(jq -r 'if .kind == "directory" then .selected else .worktrees[] end' <<<"$scope")
        if [[ -n $selected ]]; then confirm_vm_import "$selected" "$agent"; fi
    fi
    jq -e '.backend == "vm" and (has("network") | not)' <<<"$scope" >/dev/null || die 'invalid VM scope'
    ensure_profile
    if [[ ! -e $dir/root.ext4 || $rebuild == true ]]; then
        vm_image_check "$template" 34359738368
    fi
    if [[ -f $dir/root.ext4.refresh && ! -s $bundle ]]; then die 'offline profile unavailable'; fi
    if [[ $rebuild == true ]]; then vm_reset "$dir"; fi
    local nonce
    nonce=$(< /proc/sys/kernel/random/uuid)
    mark_owner
    printf 'Zipline: starting workspace VM (%s). Files stay on its private disk.\n' "${key:0:12}" >&2
    systemd-run --user --quiet --collect --unit="$unit" --service-type=notify --expand-environment=no \
        -p "ExecStopPost=/usr/bin/rm -f -- $cache/$nonce.sock $dir/root.ext4.importing" \
        -p NotifyAccess=all -p KillMode=mixed -p TimeoutStartSec=10min -p TimeoutStopSec=35s \
        -p NoNewPrivileges=yes -p UMask=0077 -p MemoryMax=8G -p CPUQuota=400% -p TasksMax=512 \
        -p ProtectSystem=strict -p "ReadWritePaths=$dir $cache" \
        /usr/bin/bash -p "$lib/vm.sh" supervise "$server" "$session" "$key" "$nonce" \
        "$dir/root.ext4" "$server" "$session" "$scope" "$port" "$sources" ||
        die "VM startup failed or disk busy. See journalctl --user -u $unit -n 25"
}

# Recovery boots only a disposable copy. No host checkout or broker is needed.
vm_recover() (
    local src=$1 tmp
    [[ -f /dev/stdout ]] || die 'redirect vm-recover output to a new tar file'
    [[ -f $src/root.ext4.origin.json ]] || die 'no workspace metadata for recovery'
    mkdir -p "$cache"
    tmp=$(mktemp -d "$root/.recover.XXXXXXXX")
    trap 'rm -rf -- "$tmp"' EXIT
    cp --reflink=auto --sparse=always -- "$src/root.ext4" "$src/root.ext4.origin.json" "$tmp/"
    if [[ -f $src/SHA256SUMS ]]; then
        vm_digest "$tmp" | cmp - "$src/SHA256SUMS" >&2 || die 'backup verification failed'
    fi
    vm_task recovery "$tmp" "$tmp/root.ext4" --recover
)

client() {
    exec env -i HOME="$HOME" PATH=/usr/bin XDG_CACHE_HOME="$cache" TERM="${TERM:-screen-256color}" \
        "$node" "$cli" "$@"
}

attach() {
    local scope=$1 mode=$2 id=${ZIPLINE_VM_ID:-} cwd
    shift 2
    [[ $id =~ ^[0-9a-f-]{36}$ ]] || die 'workspace VM unavailable; reopen the session'
    # Only the agent starts at the shared context when opening a member.
    local -a events=() extra=()
    case $mode in
        --agent)
            cwd=$(jq -r 'if .context != "" then .context else .selected end' <<<"$scope")
            if [[ $1 == pi ]]; then
                local channel
                channel=$(od -An -N12 -tx1 /dev/urandom | tr -d ' ')
                events=("$id" "$channel" "$cli")
            fi ;;
        --editor)
            cwd=$(pwd -P)
            set -- bash -c '"$1" . && exec zsh -i -o ignoreeof' editor "$1" ;;
        --shell)
            cwd=$(jq -r '.selected' <<<"$scope")
            set -- zsh -i -o ignoreeof ;;
        *) die 'Use Git inside the VM. Enable GitHub via Ctrl-E on the VM row in Zipline.' ;;
    esac
    if /usr/bin/python3 -ISB "$lib/status.py" --vm "${events[@]}"; then
        extra+=(--env ZIPLINE_TMUX_STATUS=1)
        if [[ -n ${channel:-} ]]; then extra+=(--env "ZIPLINE_VM_EVENTS=$channel"); fi
    fi
    client attach "$id" --cwd "$cwd" --env TERM="${TERM:-screen-256color}" --env PI_OFFLINE=1 \
        --env PATH=/run/zipline/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin --env HOME=/root \
        --env ZIPLINE_VM=1 --env "ZIPLINE_WORKTREES=$(jq -r '.worktrees[]' <<<"$scope")" "${extra[@]}" -- \
        bash -c 'if [[ -x /run/agent/bin/pi ]]; then export PATH=/run/agent/bin:$PATH
        elif [[ $1 == pi ]]; then set -- pi -e /run/agent/broker.ts "${@:2}"; fi
        if [[ -f /opt/workspace/version ]]; then
            export XDG_CONFIG_HOME=/opt/workspace ZDOTDIR=/opt/workspace PATH=/opt/workspace/tools/bin:$PATH
            if [[ -f /opt/workspace/toolchain-env ]]; then source /opt/workspace/toolchain-env; fi
        fi; exec "$@"' zipline "$@"
}

export_vm() {
    [[ -f /dev/stdout && -n $1 ]] || die 'usage: zipline vm-export SESSION > workspace.tar'
    local id scope
    id=$(tmux show-environment -t "=$1:" ZIPLINE_VM_ID)
    id=${id#ZIPLINE_VM_ID=}
    scope=$(tmux show-options -qv -t "=$1:" @zipline-sandbox)
    [[ $id =~ ^[0-9a-f-]{36}$ && $(jq -r .backend <<<"$scope") == vm ]] || die 'not a VM session'
    local -a paths
    mapfile -t paths < <(jq -r 'if .context == "" then .selected else .context,.worktrees[] end | ltrimstr("/")' <<<"$scope")
    client exec --sock "$id" -- tar -C / -cf - -- "${paths[@]}"
}

case $1 in
    ensure-profile) build_profile --auto ;;
    build-profile) build_profile ;;
    prepare-template) build_profile --reuse ;;
    install)
        bash "$lib/vm-install.sh"
        if [[ ! -e $base_image ]]; then
            (exec 8>"$runtime/build.lock"
             flock -n 8 || die 'VM image build already running'
             vm_task build "$runtime")
        fi
        build_profile --auto
        vm_image_check "$template" 34359738368 ;;
    supervise) shift; supervise "$@" ;;
    list) vm_list ;;
    notice) vm_notice ;;
    review) vm_review ;;
    close-review) source "$lib/tmux.sh"; shift; vm_close_review "$@" ;;
    backups) vm_backups ;;
    restore) vm_saved "$@" ;;
    recover) if [[ ${2-} == *.* ]]; then vm_saved "$@"; else vm_manage "$@"; fi ;;
    backup|reset|profile) vm_manage "$@" ;;
    seed) shift; seed "$@" ;;
    start) shift; start "$@" ;;
    attach) shift; attach "$@" ;;
    export) export_vm "${2:-}" ;;
    *) die 'unknown VM operation' ;;
esac
