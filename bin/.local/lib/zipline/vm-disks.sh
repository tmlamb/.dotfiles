# shellcheck shell=bash
# Host-only disk metadata. Never inspect the contents of a guest filesystem.
# Shared with the controller, doctor, installer and offline management commands.
manifest=${BASH_SOURCE[0]%/*}/runtime.json
IFS=$'\t' read -r generation gondolin_version base_bytes workspace_bytes memory_gib cpu_count tasks_max shutdown_seconds < <(
    jq -er '[.image.generation, .gondolin.version, (.image.baseGiB * 1073741824), (.image.workspaceGiB * 1073741824),
        .service.memoryGiB, .guest.cpus, .service.tasksMax, .service.shutdownSeconds] | @tsv' "$manifest"
) || die 'cannot read VM runtime configuration'

vm_key() { zipline_query key; }

vm_label() { zipline_query label "$1"; }

vm_state() {
    local loaded
    loaded=$(systemctl --user show -p LoadState --value "zipline-vm-$1.service") || return 1
    if [[ $loaded == not-found ]]; then printf 'stopped\n'; else printf 'busy\n'; fi
}

# Serialize the preflight, prompts and destructive operations. Once start returns,
# the transient unit owns the disk until it unloads, including during shutdown.
vm_reserve() {
    local dir=$1
    [[ $(realpath "$dir") == "$dir" && -O $dir && ! -L $dir/root.ext4 && ! -L $dir/root.ext4.origin.json ]] || die 'unsafe VM state path'
    exec 9<"$dir"
    flock -n 9 || die 'another VM operation is in progress'
}

vm_lock() {
    local dir=$1
    vm_reserve "$dir"
    [[ $(vm_state "${dir##*/}") == stopped ]] || die 'VM busy or state unknown. Close the session and wait for shutdown.'
}

# Reject obvious truncation and wrong image types without interpreting an
# untrusted filesystem on the host. This is not a filesystem integrity check.
vm_image_check() {
    local image=$1 size=$2
    [[ -f $image && ! -L $image && -O $image && $(stat -c %s "$image") == "$size" &&
        $(od -An -tx1 -j1080 -N2 -- "$image" | tr -d ' ') == 53ef ]] ||
        die "missing, truncated or invalid VM image: $image. Check vm-backups; no disk replaced."
}

# A scope with different membership must never inherit another scope's
# grants or files. Don't let a fresh import look like existing work vanished.
vm_confirm_fork() {
    local related answer
    related=$(zipline_query related "$root/vms" "$2" <<<"$1") || die 'cannot check related disks'
    [[ -n $related ]] || return 0
    printf '%s\n' "$related" >&2
    printf '%s\n' 'Different membership or scope creates an independent disk from host files.' \
        'Existing VM changes and grants will NOT transfer. See vm-list and vm-recover.' >&2
    [[ -t 0 && -t 2 ]] || die 'interactive confirmation required for a related workspace'
    read -rp 'Create independent VM disk? [y/N] ' answer || die 'cancelled'
    [[ $answer == [yY] ]] || die 'cancelled; existing disks unchanged'
}

vm_list() { zipline_query list "$root/vms"; }

# Hash only fixed filenames. Never use a manifest to choose files to read.
vm_digest() (
    cd "$1" || exit 1
    local -a files=(root.ext4)
    if [[ -f root.ext4.origin.json ]]; then files+=(root.ext4.origin.json); fi
    exec sha256sum -- "${files[@]}"
)

vm_backups() { zipline_query backups "$root/vm-backups"; }

vm_saved() {
    local action=$1 id=${2-} rows selection dir key
    if [[ -z $id ]]; then
        rows=$(vm_backups) || exit 1
        selection=$(fzf --header-lines=1 --prompt='Restore backup > ' <<<"$rows") || exit 1
        id=${selection%% *}
    fi
    dir=$(zipline_query resolve-disk "$root/vm-backups" "$id" backup) || return 1
    key=${dir##*/}; key=${key%%.*}
    if [[ $action == recover ]]; then
        vm_recover "$dir"
    else
        vm_restore "$dir" "$root/vms/$key"
    fi
}

vm_restore() (
    local src=$1 dest=$2 answer=''
    mkdir -p "$dest"
    vm_lock "$dest"
    if [[ ! -e $dest/root.ext4 && ! -e $dest/root.ext4.initializing && -e $dest/root.ext4.origin.json ]]; then
        local key=${dest##*/}
        [[ -f $dest/root.ext4.origin.json && -t 0 && -t 2 ]] || die 'metadata retained; interactive restore required'
        printf 'Disk missing for %s. Archive retained metadata and restore %s?\n' "$(vm_label "$dest")" "${key:0:12}" >&2
        read -rp "Type RESTORE ${key:0:12} to confirm: " answer || die 'cancelled'
        [[ $answer == "RESTORE ${key:0:12}" ]] || die 'cancelled; metadata retained'
    fi
    zipline_query restore "$dest" "$src" "$answer" || exit 1
    printf 'Zipline: restored %s. Backup retained.\n' "$(vm_label "$dest")" >&2
)

# Eligibility and inode/ctime are checked again under the lock in vm_review.
vm_candidates() { zipline_query review "$root/vms"; }

vm_notice() (
    [[ -d $root/vms ]] || exit 0
    local file=$root/vms/.review-notice tmp
    if [[ ! -f $file || $(stat -c %Y "$file") -le $((EPOCHSECONDS - 86400)) ]]; then
        tmp=$(mktemp "$file.XXXXXXXX")
        trap 'rm -f -- "$tmp"' EXIT
        vm_candidates | awk -F '\t' '{bytes+=$3} END {if (NR) printf "%d inactive VM(s), %.1f GiB | Ctrl-R: review\n", NR, bytes/1073741824}' >"$tmp"
        mv -T "$tmp" "$file"
    fi
    if [[ -f $file && ! -L $file ]]; then head -n1 "$file"; fi
)

vm_review() {
    local rows row key
    rows=$(vm_candidates)
    if [[ -z $rows ]]; then printf 'No eligible inactive VMs.\n'; return; fi
    row=$(fzf --no-multi --delimiter=$'\t' --with-nth=4.. --prompt='Review disk > ' \
        --header='Older than 30 days, excluding 15 most recent. Enter: inspect before deletion' <<<"$rows") || return 0
    key=${row%%$'\t'*}
    [[ $key =~ ^[a-f0-9]{64}$ ]] || die 'invalid disk selection'
    vm_lock "$root/vms/$key"
    vm_candidates | cut -f1,2 | grep -Fx -- "$(cut -f1,2 <<<"$row")" >/dev/null || die 'disk changed; review again'
    vm_reset "$root/vms/$key"
}

# Hold the directory lock across session shutdown so no other opener can
# replace or restart this disk before the final deletion prompt.
vm_close_review() {
    local session=$1 key=$2 nonce=$3 answer attempt
    [[ $session =~ ^\$[0-9]+$ && $key =~ ^[0-9a-f]{64}$ && $nonce =~ ^[0-9a-f-]{36}$ ]] || die 'not a workspace VM'
    local dir=$root/vms/$key
    [[ -f $dir/root.ext4 && -t 0 && -t 2 ]] || die 'running workspace and terminal required'
    printf 'Close %s (%s) to review deletion? Unsaved buffers will be lost.\n' "$(vm_label "$dir")" "${key:0:12}" >&2
    read -rp 'Close session now? [y/N] ' answer || return 1
    [[ $answer == [yY] ]] || return 0
    vm_reserve "$dir"
    [[ $(tmux display-message -pt "$session:" '#{session_id}:#{@zipline-vm}:#{@zipline-vm-owner}') == "$session:$key:$nonce" ]] || die 'VM owner changed'
    close_tmux_session "$session" || die 'cannot close session'
    printf 'Waiting for shutdown and Git snapshot...\n' >&2
    for ((attempt=0; attempt<(shutdown_seconds+5)*5; attempt++)); do
        if [[ $(vm_state "$key") == stopped ]]; then vm_reset "$dir"; return; fi
        sleep .2
    done
    die 'shutdown not confirmed; disk retained'
}

vm_reset() {
    local dir=$1 key=${1##*/} choice answer row token version label summary
    row=$(zipline_query summary "$dir") || die 'cannot inspect disk'
    IFS=$'\t' read -r token version label summary <<<"$row"
    printf 'Last snapshot: %s\n' "$summary" >&2
    printf 'Guest-reported Git status vs cached remote refs only. Ignored files and other data not checked.\n' >&2
    printf 'Workspace: %s (%s)\nDisk generation: %s; required: %s\n' "$label" "${key:0:12}" "$version" "$generation" >&2
    printf '%s\n' 'Deletion removes ALL guest-only commits, edits, untracked files, Pi history and Docker volumes.' \
        'The next launch imports the host checkout. Nothing is written back to the host.' >&2
    [[ -t 0 && -t 2 ]] || die "interactive confirmation required; run zipline vm-reset ${key:0:12} in a terminal"
    printf 'Local backups: %s/vm-backups/ (list with zipline vm-backups)\n' "$root" >&2
    printf '[B] Back up and delete  [D] Delete without backup  [Esc/Enter] Cancel: ' >&2
    IFS= read -rsn1 choice || die 'cancelled'
    printf '\n' >&2
    case $choice in [BbDd]) ;; *) die 'cancelled; disk unchanged' ;; esac
    printf 'Type DELETE %s to confirm: ' "${key:0:12}" >&2
    IFS= read -r answer || die 'cancelled'
    [[ $answer == "DELETE ${key:0:12}" ]] || die 'cancelled; disk unchanged'
    zipline_query reset "$dir" "${choice,,}" "$token" || die 'cannot complete disk reset'
    printf 'Zipline: disk deleted. The next launch will create generation %s.\n' "$generation" >&2
}

vm_manage() {
    local action=$1 id=${2-} rows selection
    if [[ -z $id ]]; then
        rows=$(vm_list) || exit 1
        selection=$(fzf --header-lines=1 --prompt="VM $action > " <<<"$rows") || exit 1
        id=${selection%% *}
    fi
    local dir
    dir=$(zipline_query resolve-disk "$root/vms" "$id") || return 1
    vm_lock "$dir"
    [[ -f $dir/root.ext4 ]] || die 'disk no longer exists'
    case $action in
        profile) zipline_query profile "$dir" "$runtime/profile-v$generation.tar.gz" ;;
        backup) zipline_query backup "$dir" ;;
        recover) vm_recover "$dir" ;;
        reset) vm_reset "$dir" ;;
    esac
}
