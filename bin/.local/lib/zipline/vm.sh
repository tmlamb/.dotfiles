#!/usr/bin/bash -p
# Trusted host entry points. The VM never gets a tmux socket or a host mount.
set -euo pipefail
umask 077
export PATH=/usr/bin
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
source "$lib/core.sh"
root=$HOME/.local/state/sandbox
cache=/run/user/$UID/zipline-vm
node=$HOME/.local/bin/node
# shellcheck source=bin/.local/lib/zipline/vm-disks.sh
source "$lib/vm-disks.sh"
runtime=$root/gondolin-$gondolin_version
cli=$runtime/node_modules/.bin/gondolin
# shellcheck source=bin/.local/lib/zipline/vm-owner.sh
source "$lib/vm-owner.sh"
template=$runtime/ready-v$generation.ext4
base_image=$runtime/dev-v$generation.ext4
bundle=$runtime/profile-v$generation.tar.gz
source "$lib/vm-build.sh"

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
    local server=$1 session=$2 scope=$3 port=$4 key unit dir selected='' agent
    [[ -r /dev/kvm && -w /dev/kvm ]] || die 'KVM unavailable'
    key=$(zipline_query preflight <<<"$scope") || exit 1
    if jq -e '.kind == "directory"' <<<"$scope" >/dev/null; then
        selected=$(jq -er .selected <<<"$scope")
        agent=$(jq -er .policy.agent <<<"$scope")
    fi
    unit=zipline-vm-$key
    dir=$root/vms/$key
    mkdir -p "$dir" "$cache"
    vm_lock "$dir"
    local state sources plan image=$template bytes=$workspace_bytes profile
    profile=$(jq -r '.profile // "sandbox"' <<<"$scope")
    if [[ $profile == lab ]]; then
        image=$root/lab/template/root.ext4
        bytes=$((96 * 1024**3))
        [[ -s $root/lab/template/kernel && -s $root/lab/template/initrd && -s $root/lab/template/manifest.json ]] ||
            die 'Lab template missing. Run zl lab install first.'
    fi
    plan=$(zipline_query launch-plan "$dir" <<<"$scope") || exit 1
    IFS=$'\t' read -r state sources <<<"$plan"
    [[ -n $sources && $state =~ ^(new|resume|current|rebuild)$ ]] || die 'invalid launch plan'
    if [[ $state == resume ]]; then
        vm_image_check "$dir/root.ext4.initializing" "$bytes"
        mv -T -- "$dir/root.ext4.initializing" "$dir/root.ext4"
        printf 'Zipline: finished interrupted VM import for %s.\n' "${key:0:12}" >&2
    fi
    if [[ $state == current ]]; then vm_image_check "$dir/root.ext4" "$bytes"; fi
    if [[ $state == rebuild ]]; then
        printf 'Zipline: incompatible workspace VM (%s). A rebuild is required before launch.\n' "${key:0:12}" >&2
    fi
    if [[ $state == new || $state == rebuild ]]; then
        if [[ $state == new ]]; then vm_confirm_fork "$scope" "$key"; fi
        if [[ -n $selected ]]; then confirm_vm_import "$selected" "$agent"; fi
    fi
    if [[ $profile != lab ]]; then ensure_profile "$dir/root.ext4"; fi
    if [[ $state == new || $state == rebuild ]]; then
        vm_image_check "$image" "$bytes"
    fi
    if [[ -f $dir/root.ext4.refresh && ! -s $bundle ]]; then die 'offline profile unavailable'; fi
    if [[ $state == rebuild ]]; then vm_reset "$dir"; fi
    if [[ ! -e $dir/root.ext4 ]]; then
        # A reset interrupted between unlinks must not transfer old grants.
        rm -f -- "$dir/root.ext4.network.json" "$dir/root.ext4.refresh"
    fi
    local nonce
    nonce=$(< /proc/sys/kernel/random/uuid)
    mark_owner
    printf 'Zipline: starting workspace VM (%s). Files stay on its private disk.\n' "${key:0:12}" >&2
    local trace=0
    if [[ ${ZIPLINE_TRACE:-0} == 1 ]]; then trace=1; fi
    systemd-run --user --quiet --collect --unit="$unit" --service-type=notify --expand-environment=no --setenv="ZIPLINE_TRACE=$trace" \
        -p "ExecStopPost=/usr/bin/rm -f -- $cache/$nonce.sock $dir/root.ext4.importing" \
        -p NotifyAccess=all -p TimeoutStartSec=10min "${service_options[@]}" -p "ReadWritePaths=$dir $cache" \
        /usr/bin/bash -p "$lib/vm.sh" supervise "$server" "$session" "$key" "$nonce" \
        "$scope" --disk "$dir/root.ext4" --forward "$port" --sources "$sources" ||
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
    vm_task recovery "$tmp" --disk "$tmp/root.ext4"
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
        --agent|--lab)
            cwd=$(jq -r 'if .context != "" then .context else .selected end' <<<"$scope")
            if [[ $1 == pi ]] && jq -e '.policy.agent != "off"' <<<"$scope" >/dev/null; then
                local channel
                channel=$(od -An -N12 -tx1 /dev/urandom | tr -d ' ')
                events=("$id" "$channel" "$cli")
                if [[ $mode == --agent && ${2:-} == orchestrator ]]; then
                    jq -e '.kind == "directory" and .profile == null and .selected == (.workspaces + "/zipline-orchestrator")' \
                        <<<"$scope" >/dev/null || die 'invalid orchestration scope'
                    local tasks=$HOME/.local/state/zipline/tasks workspaces
                    workspaces=$(jq -er .workspaces <<<"$scope")
                    mkdir -p "$tasks"
                    /usr/bin/python3 -ISB "$lib/tasks.py" serve "$workspaces" "$id" "$cli" </dev/null >>"$tasks/broker.log" 2>&1 &
                    # shellcheck disable=SC2016 # Install and run the client inside the guest only.
                    set -- bash -ec 'mkdir -p /run/tasks; printf "%s\n" "$1" >/run/tasks/task; chmod 700 /run/tasks/task; exec pi -c --append-system-prompt "$2"' \
                        orchestrator "$(<"$lib/guest/task.cjs")" "$(<"$lib/orchestrator.md")"
                elif [[ $mode == --agent && ${2:-} =~ ^[0-9a-f]{16}$ ]]; then
                    [[ $cwd == */agent-"$2" ]] || die 'unexpected task workspace'
                    local prompt=$HOME/.local/state/zipline/tasks/$2.prompt
                    [[ -s $prompt ]] || die 'missing task instructions'
                    set -- pi "$(<"$prompt")"
                    rm -- "$prompt"
                fi
            fi
            if [[ $mode == --lab ]]; then
                jq -e '.profile == "lab"' <<<"$scope" >/dev/null || die 'not a Lab workspace'
                local name
                name=$(tmux display-message -pt "$TMUX_PANE" '#{session_name}') || die 'cannot identify Lab session'
                set -- /usr/bin/bash -ec "$(<"$lib/lab/workspace-tmux")" lab "$@" "${name#lab-}"
            fi ;;
        --editor)
            cwd=$(pwd -P)
            # shellcheck disable=SC2016 # The guest shell expands the editor argument.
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
    if [[ $(jq -r '.profile // ""' <<<"$scope") == lab ]]; then
        client attach "$id" --cwd "$cwd" --env TERM="${TERM:-screen-256color}" --env PI_OFFLINE=1 \
            --env ZIPLINE_VM=1 --env ZIPLINE_LAB=1 --env LANG=C.UTF-8 --env EDITOR=nvim \
            --env NODE_EXTRA_CA_CERTS=/run/gondolin/ca-certificates.crt \
            --env "ZIPLINE_WORKTREES=$(jq -r '.worktrees[]' <<<"$scope")" "${extra[@]}" -- \
            /usr/bin/setpriv --reuid=tom --regid=tom --init-groups /usr/bin/env HOME=/home/tom USER=tom LOGNAME=tom \
            SHELL=/usr/bin/zsh XDG_RUNTIME_DIR=/run/user/1000 \
            PATH=/run/zipline/bin:/home/tom/.local/bin:/home/tom/.local/scripts:/usr/local/bin:/usr/bin "$@"
        return
    fi
    # shellcheck disable=SC2016 # Expand PATH and positional arguments inside the VM.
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
    audit)
        # Private entry point. The reaper holds the disk flock. Boot trusted
        # tools, never the worker image; journal replay touches only a copy.
        [[ $2 =~ ^[0-9a-f]{64}$ ]] || die 'invalid task disk'
        src=$root/vms/$2
        [[ $(vm_state "$2") == stopped ]] || die 'task VM busy'
        tmp=$(mktemp -d "$root/.audit.XXXXXXXX")
        trap 'rm -rf -- "$tmp"' EXIT
        cp --reflink=auto --sparse=always -- "$src/root.ext4" "$tmp/worker.ext4"
        cp -- "$src/root.ext4.origin.json" "$tmp/origin.json"
        cp --reflink=auto --sparse=always -- "$template" "$tmp/root.ext4"
        cp -- "$lib/audit-qemu" "$tmp/qemu"
        chmod 700 "$tmp/qemu"
        vm_task audit "$tmp" --disk "$tmp/root.ext4" ;;
    ensure-profile) build_profile --auto ;;
    build-profile) build_profile ;;
    prepare-template) build_profile --reuse ;;
    install)
        bash "$lib/vm-install.sh"
        if [[ ! -e $base_image ]]; then
            (exec 8>"$runtime/build.lock"
             flock -n 8 || die 'VM image build already running'
             vm_task base "$runtime")
        fi
        build_profile --auto
        vm_image_check "$template" "$workspace_bytes" ;;
    supervise) shift; supervise "$@" ;;
    list) vm_list ;;
    notice) vm_notice ;;
    review) vm_review ;;
    close-review) source "$lib/tmux.sh"; shift; vm_close_review "$@" ;;
    backups) vm_backups ;;
    restore) vm_saved "$@" ;;
    recover) if [[ ${2-} == *.* ]]; then vm_saved "$@"; else vm_manage "$@"; fi ;;
    backup|reset|profile) vm_manage "$@" ;;
    start) shift; start "$@" ;;
    attach) shift; attach "$@" ;;
    export) export_vm "${2:-}" ;;
    *) die 'unknown VM operation' ;;
esac
