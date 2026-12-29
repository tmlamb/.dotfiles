# GIT_ALLOW_PROTOCOL takes precedence over protocol.*.allow. Intersect the
# caller's effective policy rather than accidentally enabling denied protocols.
zipline_transport_policy() {
    local dir=$1 protocol policy key value settings allowed=''
    local -A rules=()
    if [[ ! -v GIT_ALLOW_PROTOCOL ]]; then
        settings=$(command git --no-pager -C "$dir" config --get-regexp \
            '^protocol\.(allow|(file|ssh|https)\.allow)$') || [[ $? == 1 ]] || return 1
        while read -r key value; do
            [[ -n $key ]] || continue
            case $key in protocol.allow|protocol.ssh.allow|protocol.https.allow|protocol.file.allow) ;; *) return 1 ;; esac
            case $value in always|never|user) rules[$key]=$value ;; *) return 1 ;; esac
        done <<<"$settings"
    fi
    for protocol in ssh https file; do
        if [[ -v GIT_ALLOW_PROTOCOL ]]; then
            [[ :$GIT_ALLOW_PROTOCOL: == *":$protocol:"* ]] || continue
        else
            policy=always
            if [[ $protocol == file ]]; then policy=user; fi
            policy=${rules[protocol.$protocol.allow]:-${rules[protocol.allow]:-$policy}}
            [[ $policy == always || ( $policy == user && ${GIT_PROTOCOL_FROM_USER-1} == 1 ) ]] || continue
        fi
        allowed+=${allowed:+:}$protocol
    done
    export GIT_ALLOW_PROTOCOL=$allowed GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/usr/bin/false
}

# Don't let live attributes select configured programs. Keep unrelated trees
# usable even with a global Git LFS installation. A selected driver must fail,
# not silently pass through its input. Read names only, including conditional
# config, and require the final empty record proving successful enumeration.
zipline_filter_options() {
    local dir=$1 key driver
    local -n overrides=$2
    local -A seen=()
    while IFS= read -r -d '' key; do
        [[ -n $key ]] || return 0
        case $key in filter.*.clean|filter.*.smudge|filter.*.process|filter.*.required) ;; *) continue ;; esac
        driver=${key%.*}
        [[ $driver =~ ^filter\.[a-zA-Z0-9_.-]+$ ]] || return 1
        [[ ! -v seen[$driver] ]] || continue
        seen[$driver]=1
        overrides+=(-c "$driver.process=" -c "$driver.clean=/usr/bin/false"
            -c "$driver.smudge=/usr/bin/false" -c "$driver.required=true")
    done < <(command git --no-pager -C "$dir" config --null --name-only --list && printf '\0')
    return 1
}

# Inspect incoming attributes before checkout, including LFS on machines
# without a driver. Never recurse into submodules during dirty checks. All
# pipelines consume complete NUL records and propagate Git read failures.
zipline_checkout_check() {
    local mode=$1 target=$2
    shift 2
    local -a git_cmd=(git "$@")
    local LC_ALL=C
    export LC_ALL
    set -o pipefail
    if [[ $mode == index ]]; then
        # A lowercase tag (assume-unchanged) or S (skip-worktree) can
        # hide edits from both status and worktree remove. Require ordinary
        # tracked entries, not gitlinks, sparse or unmerged index entries.
        "${git_cmd[@]}" ls-files --stage -v -z |
            awk -v RS='\0' '!/^H (100644|100755|120000) / {bad=1} END {exit bad}'
    else
        target=$("${git_cmd[@]}" rev-parse --verify --end-of-options "$target^{commit}") || return 1
        "${git_cmd[@]}" ls-tree -rz --full-tree --format='%(objectmode) %(path)' "$target" |
            awk -v RS='\0' -v ORS='\0' '/^160000 / {bad=1} {print substr($0,8)} END {exit bad}' |
            "${git_cmd[@]}" check-attr --source="$target" --stdin -z filter |
            awk -v RS='\0' 'NR%3==0 && $0!="unspecified" && $0!="unset" {bad=1} END {exit bad || NR%3}'
    fi
}

# A subshell keeps the caller's repository and transport settings intact.
# Only Zipline's fixed call sites use this wrapper, not interactive Git.
zipline_git() (
    local event operation=${1:-} dir=. check='' target=''
    if [[ $operation == -C ]]; then dir=$2; operation=${3:-}; fi
    # A parent Git process can export its own repository, index and object
    # store. They must not override Zipline's -C target or redirect writes.
    unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_INDEX_FILE \
        GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SHALLOW_FILE \
        GIT_GRAFT_FILE GIT_REPLACE_REF_BASE GIT_PREFIX GIT_CONFIG GIT_NAMESPACE || return 1
    local -a options=(--no-lazy-fetch --no-replace-objects --no-optional-locks --no-pager
        -c core.hooksPath=/dev/null -c core.fsmonitor=false -c submodule.recurse=false
        -c maintenance.auto=false -c credential.helper= -c credential.interactive=false
        -c transfer.credentialsInUrl=die)
    case $operation in
        clone|fetch)
            zipline_transport_policy "$dir" || { printf 'Zipline: cannot verify Git transport policy.\n' >&2; return 1; } ;;
        branch|bundle|check-ref-format|config|for-each-ref|merge|merge-base|rev-parse|show-ref|status|symbolic-ref|worktree)
            export GIT_ALLOW_PROTOCOL='' || return 1 ;;
        *) printf 'Zipline: unsupported Git management operation.\n' >&2; return 1 ;;
    esac
    # hooksPath covers file hooks; newer Git also supports configured event hooks.
    for event in post-checkout post-merge post-index-change reference-transaction \
        pre-auto-gc pre-merge-commit prepare-commit-msg commit-msg post-commit; do
        options+=(-c "hook.$event.enabled=false")
    done
    # Our add/merge call sites always pass the source ref last, remove the
    # checkout path last. An orphan has no incoming tree to materialize.
    case $operation in
        status) check=index ;;
        merge) check=tree; target=${!#} ;;
        worktree)
            case ${4:-} in
                add) if [[ ${5:-} != --orphan ]]; then check=tree; target=${!#}; fi ;;
                remove) check=index; dir=${!#} ;;
            esac ;;
    esac
    if [[ -n $check ]]; then
        if ! zipline_filter_options "$dir" options ||
            ! zipline_checkout_check "$check" "$target" "${options[@]}" -C "$dir"; then
            printf 'Zipline: cannot verify checkout (filter, submodule, special index entry or Git read failure); review with trusted host Git.\n' >&2
            return 1
        fi
    fi
    exec git "${options[@]}" "$@"
)

safe_remove_new_repo_dir() {
    local repo_dir="$1"

    case "$repo_dir" in
        "$WORKSPACES"/*)
            rm -rf "$repo_dir"
            ;;
        *)
            printf 'Refusing to clean up unexpected path: %s\n' "$repo_dir" >&2
            ;;
    esac
}

get_default_branch() {
    local project_root="$1"
    local bare_dir="$project_root/.bare"
    local branch

    branch=$(zipline_git -C "$bare_dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    branch="${branch#refs/heads/}"
    if [[ -n "$branch" ]]; then
        printf '%s\n' "$branch"
        return 0
    fi

    branch=$(zipline_git -C "$project_root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
    branch="${branch#origin/}"
    if [[ -n "$branch" ]]; then
        printf '%s\n' "$branch"
        return 0
    fi

    branch=$(zipline_git -C "$project_root" branch -r --format='%(refname:short)' 2>/dev/null | sed 's#^origin/##' | sed '/^HEAD$/d' | sort -u | launch_fzf --prompt='default branch> ' || true)
    [[ -n "$branch" ]] || return 1
    printf '%s\n' "$branch"
}

resolve_branch_ref() {
    local project_root="$1"
    local branch="$2"

    if zipline_git -C "$project_root" show-ref --verify --quiet "refs/heads/$branch"; then
        printf '%s\n' "$branch"
    elif zipline_git -C "$project_root" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        printf '%s\n' "origin/$branch"
    else
        printf '%s\n' "$branch"
    fi
}

new_branch_base() {
    local root="$1" branch="$2" local_ref="refs/heads/$2" remote_ref="refs/remotes/origin/$2"
    if zipline_git -C "$root" show-ref --verify --quiet "$local_ref" && zipline_git -C "$root" show-ref --verify --quiet "$remote_ref"; then
        if zipline_git -C "$root" merge-base --is-ancestor "$local_ref" "$remote_ref"; then
            printf '%s\n' "$remote_ref"
            return
        elif ! zipline_git -C "$root" merge-base --is-ancestor "$remote_ref" "$local_ref"; then
            printf 'Warning: %s and origin/%s diverged; branching from local %s.\n' "$branch" "$branch" "$branch" >&2
        fi
    fi
    resolve_branch_ref "$root" "$branch"
}

branch_ref_exists() {
    local project_root="$1"
    local branch="$2"

    zipline_git -C "$project_root" show-ref --verify --quiet "refs/heads/$branch" || \
        zipline_git -C "$project_root" show-ref --verify --quiet "refs/remotes/origin/$branch"
}

setup_bare_repo() {
    local repo_url="$1"
    local repo_dir="$2"
    local bare_dir="$repo_dir/.bare"
    local default_branch branch_ref checkout

    mkdir -p "$WORKSPACES" || die "cannot create $WORKSPACES"
    mkdir "$repo_dir" || die "failed to create repo directory: $repo_dir"

    printf 'Cloning into %s...\n' "$repo_dir" >&2
    if ! zipline_git clone --bare --no-recurse-submodules -- "$repo_url" "$bare_dir" >&2; then
        safe_remove_new_repo_dir "$repo_dir"
        die "bare clone failed"
    fi

    if ! printf 'gitdir: ./.bare\n' >"$repo_dir/.git"; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to write $repo_dir/.git"
    fi

    if ! zipline_git -C "$bare_dir" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*' >&2; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to configure remote fetch refspec"
    fi

    if ! fetch_origin "$repo_dir"; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to fetch origin"
    fi

    default_branch=$(get_default_branch "$repo_dir") || {
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to determine default branch"
    }

    # Keep branch names intact in Git, but every checkout must be a
    # direct child, including an origin whose default is releases/main.
    checkout=$repo_dir/${default_branch//\//-}
    if branch_ref_exists "$repo_dir" "$default_branch"; then
        branch_ref=$(resolve_branch_ref "$repo_dir" "$default_branch")
        if ! zipline_git -C "$repo_dir" worktree add -- "$checkout" "$branch_ref" >&2; then
            safe_remove_new_repo_dir "$repo_dir"
            die "failed to add default branch worktree: $default_branch"
        fi
        # A bare clone does not set up upstream tracking for local branches.
        zipline_git -C "$checkout" branch --set-upstream-to="origin/$default_branch" >&2 || die 'cannot configure upstream'
    elif ! zipline_git -C "$repo_dir" worktree add --orphan -b "$default_branch" -- "$checkout" >&2; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to add empty repository worktree: $default_branch"
    fi

    printf '%s\n' "$checkout"
}

list_branches() {
    local project_root="$1"

    zipline_git -C "$project_root" for-each-ref --format='%(refname:short)' refs/heads refs/remotes/origin 2>/dev/null \
        | sed 's#^origin/##' \
        | sed '/^HEAD$/d' \
        | sort -u
}

repo_alias() {
    basename "$1"
}

branch_for_worktree() {
    local worktree_dir="$1"
    local branch

    branch=$(zipline_git -C "$worktree_dir" branch --show-current 2>/dev/null || true)
    if [[ -n "$branch" ]]; then
        printf '%s\n' "$branch"
        return 0
    fi

    branch=$(zipline_git -C "$worktree_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    [[ "$branch" == "HEAD" ]] && branch=""
    printf '%s\n' "$branch"
}

list_worktrees() {
    local repo_root="$1"
    local bare_dir="$repo_root/.bare"

    zipline_git -C "$bare_dir" worktree list --porcelain -z | {
        local line path branch

        while IFS= read -r -d '' line; do
            case "$line" in
                worktree\ *)
                    path="${line#worktree }"
                    branch=""
                    ;;
                branch\ *)
                    branch="${line#branch }"
                    branch="${branch#refs/heads/}"
                    ;;
                "")
                    if [[ -n "${path:-}" && "$path" != "$bare_dir" && $path != *[[:cntrl:]]* ]]; then
                        printf '%s\t%s\t%s\n' "${path##*/}" "$path" "${branch:-}"
                    fi
                    path=""
                    branch=""
                    ;;
            esac
        done
    } | sort -u
}
