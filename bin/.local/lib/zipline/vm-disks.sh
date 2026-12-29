# shellcheck shell=bash
# Host-only disk metadata. Never inspect the contents of a guest filesystem.
# Bump this for incompatible guest changes, then run vm.sh install.
generation=2

vm_key() {
    local hash
    hash=$(jq -ceS '{root:(if .context == "" then .selected else .context end),worktrees,policy}' | sha256sum) || return 1
    printf '%s\n' "${hash%% *}"
}

# Keep host checkout identities separate from the stable disk key. Replacing
# a directory or switching branches must not silently open unrelated work.
vm_sources() {
    local scope=$1 tree identity ref url repo
    jq -er 'if .kind == "directory" then .selected else (.context | select(length > 0)), .worktrees[] end' <<<"$scope" |
    while IFS= read -r tree; do
        identity=$(stat -c '%i:%w' -- "$tree") || return 1
        ref=''
        if [[ -e $tree/.git ]]; then
            ref=$(zipline_git -C "$tree" symbolic-ref HEAD) || return 1
        fi
        # Only registered host worktrees can authorize GitHub access. Never
        # use the guest's origin, URL rewrites, includes, or embedded secrets.
        repo=''
        if [[ $ref == refs/heads/* ]] && jq -e --arg tree "$tree" '.kind != "directory" and (.worktrees | index($tree) != null)' <<<"$scope" >/dev/null; then
            url=$(zipline_git -C "$tree" config --local --no-includes --get-all remote.origin.url) || url=''
            if [[ $url =~ ^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+)$ ]]; then
                repo=${BASH_REMATCH[2]%.git}
            fi
        fi
        jq -cn --arg path "$tree" --arg identity "$identity" --arg branch "${ref#refs/heads/}" --arg repo "$repo" \
            '{path:$path, identity:$identity, branch:($branch | if . == "" then null else . end), repo:$repo}'
    done | jq -cs .
}

vm_generation() {
    jq -ers 'if length == 1 then .[0].generation else null end
        | select(type == "number" and . > 0 and . == floor)' "$1/root.ext4.origin.json" 2>/dev/null || printf 'unknown\n'
}

vm_label() {
    jq -ers '.[0] | (if .context == "" then .selected else .context end)
        | select(type == "string") | @json' "$1/root.ext4.origin.json" 2>/dev/null || printf 'unknown\n'
}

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
    local scope=$1 key=$2 meta other answer found=false
    for meta in "$root"/vms/*/root.ext4.origin.json; do
        [[ -f $meta ]] || continue
        other=${meta%/*}; other=${other##*/}
        [[ $other != "$key" && $other =~ ^[0-9a-f]{64}$ ]] || continue
        if jq -e --argjson new "$scope" '
            def paths: [.selected, .context, .worktrees[]?] | map(select(type == "string" and length > 0));
            paths as $old | any(($new | paths)[]; . as $path | $old | index($path) != null)' "$meta" >/dev/null; then
            printf 'Zipline: related disk %s: %s\n' "${other:0:12}" "$(vm_label "${meta%/*}")" >&2
            found=true
        fi
    done
    [[ $found == true ]] || return 0
    printf '%s\n' 'Different membership or scope creates an independent disk from host files.' \
        'Existing VM changes and grants will NOT transfer. See vm-list and vm-recover.' >&2
    [[ -t 0 && -t 2 ]] || die 'interactive confirmation required for a related workspace'
    read -rp 'Create independent VM disk? [y/N] ' answer || die 'cancelled'
    [[ $answer == [yY] ]] || die 'cancelled; existing disks unchanged'
}

vm_list() {
    local dir key version state status info
    printf '%-12s  %-8s  %-10s  %-12s  %-16s  %7s  %s\n' ID STATE GENERATION "REQUIRED=$generation" DISK-MODIFIED SIZE 'WORKSPACE / IMPORTED BRANCHES'
    for dir in "$root"/vms/*; do
        key=${dir##*/}
        [[ $key =~ ^[0-9a-f]{64}$ && ! -L $dir ]] || continue
        if [[ ! -f $dir/root.ext4 ]]; then
            if [[ -f $dir/root.ext4.origin.json ]]; then
                printf '%-12s  missing   Metadata retained: %s. Check vm-backups.\n' "${key:0:12}" "$(vm_label "$dir")"
            fi
            continue
        fi
        version=$(vm_generation "$dir")
        state=$(vm_state "$key" || printf unknown)
        status=rebuild
        if [[ $version == "$generation" ]]; then status=current; fi
        info=$(jq -er '[.sources[]?.branch // empty] | unique | join(", ") | @json' "$dir/root.ext4.origin.json" 2>/dev/null || printf 'unknown')
        printf '%-12s  %-8s  %-10s  %-12s  %-16s  %7s  %s  %s\n' "${key:0:12}" "$state" "$version" "$status" \
            "$(date -r "$dir/root.ext4" '+%F %R')" "$(du -h "$dir/root.ext4" | cut -f1)" \
            "$(vm_label "$dir")" "$info"
    done
}

# Hash only fixed filenames. Never use a manifest to choose files to read.
vm_digest() (
    cd "$1"
    sha256sum root.ext4
    if [[ -f root.ext4.origin.json ]]; then sha256sum root.ext4.origin.json; fi
)

vm_backup() (
    local dir=$1 base=$root/vm-backups tmp
    mkdir -p "$base"
    [[ $(realpath "$base") == "$base" && -O $base ]] || die 'unsafe backup path'
    tmp=$(mktemp -d "$base/${dir##*/}.XXXXXXXX.partial")
    trap 'rm -rf -- "$tmp"' EXIT
    # Use a private, unique directory. A failed copy must never authorize reset.
    cp --reflink=auto --sparse=always -- "$dir/root.ext4" "$tmp/"
    if [[ -f $dir/root.ext4.origin.json ]]; then cp -- "$dir/root.ext4.origin.json" "$tmp/"; fi
    vm_digest "$dir" >"$tmp/SHA256SUMS"
    vm_digest "$tmp" | cmp - "$tmp/SHA256SUMS" || die 'backup verification failed; original disk unchanged'
    mv -T -- "$tmp" "${tmp%.partial}"
    trap - EXIT
    sync -f "$base"
    printf 'Zipline: backup saved to %s\n' "${tmp%.partial}" >&2
)

vm_backups() {
    local dir name key
    printf '%-21s  %-16s  %-10s  %-10s  %s\n' BACKUP-ID CREATED GENERATION INTEGRITY WORKSPACE
    for dir in "$root"/vm-backups/*; do
        name=${dir##*/}
        [[ $name =~ ^[0-9a-f]{64}\.[A-Za-z0-9]{8}$ && -f $dir/root.ext4 && ! -L $dir ]] || continue
        key=${name%%.*}
        local integrity=unsealed
        if [[ -f $dir/SHA256SUMS ]]; then integrity=checksum; fi
        printf '%-21s  %-16s  %-10s  %-10s  %s\n' "${key:0:12}.${name#*.}" "$(date -r "$dir" '+%F %R')" \
            "$(vm_generation "$dir")" "$integrity" "$(vm_label "$dir")"
    done
}

vm_saved() {
    local action=$1 id=${2-} selection dir key
    if [[ -z $id ]]; then
        selection=$(vm_backups | fzf --header-lines=1 --prompt='Restore backup > ') || exit 1
        id=${selection%% *}
    fi
    [[ $id =~ ^[0-9a-f]{12,64}\.[A-Za-z0-9]{8}$ ]] || die 'use a backup ID from zipline vm-backups'
    local -a matches=("$root/vm-backups/${id%%.*}"*."${id#*.}")
    [[ ${#matches[@]} == 1 && -d ${matches[0]} ]] || die 'unknown or ambiguous backup ID'
    dir=${matches[0]}
    key=${dir##*/}; key=${key%%.*}
    [[ $key =~ ^[0-9a-f]{64}$ && $(realpath "$dir") == "$dir" && -O $dir && -f $dir/root.ext4 &&
        -f $dir/root.ext4.origin.json && ! -L $dir/root.ext4 && ! -L $dir/root.ext4.origin.json && ! -L $dir/SHA256SUMS ]] || die 'unsafe or incomplete backup'
    [[ $(vm_key <"$dir/root.ext4.origin.json") == "$key" ]] || die 'backup workspace identity mismatch'
    if [[ $action == recover ]]; then
        vm_recover "$dir"
    else
        vm_restore "$dir" "$root/vms/$key"
    fi
}

vm_restore() (
    local src=$1 dest=$2 tmp
    [[ -f $src/SHA256SUMS ]] || die 'backup has no checksum; use vm-recover instead'
    [[ $(vm_generation "$src") == "$generation" ]] || die 'incompatible generation; use vm-recover instead'
    mkdir -p "$dest"
    vm_lock "$dest"
    [[ ! -e $dest/root.ext4 && ! -e $dest/root.ext4.origin.json ]] || die 'restore never replaces an existing disk or metadata; back up and reset first'
    tmp=$(mktemp -d "$dest/.restore.XXXXXXXX")
    trap 'rm -rf -- "$tmp"' EXIT
    cp --reflink=auto --sparse=always -- "$src/root.ext4" "$src/root.ext4.origin.json" "$tmp/"
    vm_digest "$tmp" | cmp - "$src/SHA256SUMS" || die 'backup verification failed; nothing restored'
    sync -f "$tmp"
    # Use the same recoverable publish sequence as initial VM import. Never
    # let permissions from a missing/replaced disk attach to a restored one.
    rm -f -- "$dest/root.ext4.network.json" "$dest/root.ext4.refresh"
    mv -T -- "$tmp/root.ext4" "$dest/root.ext4.initializing"
    sync -f "$dest"
    mv -T -- "$tmp/root.ext4.origin.json" "$dest/root.ext4.origin.json"
    mv -T -- "$dest/root.ext4.initializing" "$dest/root.ext4"
    sync -f "$dest"
    printf 'Zipline: restored %s. Backup retained.\n' "$(vm_label "$dest")" >&2
)

vm_inventory() {
    /usr/bin/python3 -ISB "$lib/vm-inventory.py" "$@"
}

# Only consider stopped disks. Recompute eligibility and compare inode/ctime
# after obtaining the lock: the review may have been open for hours.
vm_candidates() {
    local row key
    while IFS= read -r row; do
        key=${row%%$'\t'*}
        if [[ $(vm_state "$key") == stopped ]]; then printf '%s\n' "$row"; fi
    done < <(vm_inventory "$root/vms")
}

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
    for ((attempt=0; attempt<200; attempt++)); do
        if [[ $(vm_state "$key") == stopped ]]; then vm_reset "$dir"; return; fi
        sleep .2
    done
    die 'shutdown not confirmed; disk retained'
}

vm_reset() {
    local dir=$1 key=${1##*/} choice answer row
    row=$(vm_inventory "$dir" single)
    printf 'Last snapshot: %s\n' "$(cut -f4- <<<"$row")" >&2
    printf 'Guest-reported Git status vs cached remote refs only. Ignored files and other data not checked.\n' >&2
    printf 'Workspace: %s (%s)\nDisk generation: %s; required: %s\n' "$(vm_label "$dir")" "${key:0:12}" "$(vm_generation "$dir")" "$generation" >&2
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
    if [[ $choice == [Bb] ]]; then vm_backup "$dir"; fi
    rm -- "$dir/root.ext4"
    rm -f -- "$dir/root.ext4.origin.json" "$dir/root.ext4.network.json" "$dir/root.ext4.refresh"
    rm -f -- "$root/vms/.review-notice"
    printf 'Zipline: disk deleted. The next launch will create generation %s.\n' "$generation" >&2
}

vm_manage() {
    local action=$1 id=${2-} selection
    if [[ -z $id ]]; then
        selection=$(vm_list | fzf --header-lines=1 --prompt="VM $action > ") || exit 1
        id=${selection%% *}
    fi
    [[ $id =~ ^[0-9a-f]{12,64}$ ]] || die 'use a disk ID from zipline vm-list'
    local -a disks=("$root/vms/$id"*/root.ext4)
    [[ ${#disks[@]} == 1 && -f ${disks[0]} ]] || die 'unknown or ambiguous VM disk ID'
    local dir=${disks[0]%/*}
    [[ ${dir##*/} =~ ^[0-9a-f]{64}$ ]] || die 'invalid disk path'
    vm_lock "$dir"
    [[ -f $dir/root.ext4 ]] || die 'disk no longer exists'
    case $action in
        profile)
            if [[ -f $dir/root.ext4.refresh ]]; then
                rm -- "$dir/root.ext4.refresh"
                printf 'Zipline: pending profile refresh cancelled.\n'
                return 0
            fi
            [[ $(vm_generation "$dir") == "$generation" ]] || die 'profile requires a compatible disk'
            [[ -s $runtime/profile-v$generation.tar.gz ]] || die 'run vm.sh build-profile first'
            touch "$dir/root.ext4.refresh"
            printf 'Zipline: will refresh the managed guest profile offline at next launch.\n' ;;
        backup) vm_backup "$dir" ;;
        recover) vm_recover "$dir" ;;
        reset) vm_reset "$dir" ;;
    esac
}
