parse_fzf_output() {
    local output="$1"
    shift
    local first="${output%%$'\n'*}"

    fzf_key=""
    fzf_value="$output"

    local expected
    for expected in "$@"; do
        if [[ "$first" == "$expected" ]]; then
            fzf_key="$first"
            if [[ "$output" == *$'\n'* ]]; then
                fzf_value="${output#*$'\n'}"
            else
                fzf_value=""
            fi
            return 0
        fi
    done

    if [[ -z "$first" && "$output" == *$'\n'* ]]; then
        fzf_value="${output#*$'\n'}"
    fi
}

launch_fzf() {
    local -a options=()
    if [[ ${launch_picker:-} == picker ]]; then
        # shellcheck disable=SC2016
        options=(--ansi --with-shell='bash -c' --footer="$(workspace_footer dir)"
            --bind='btab:transform-footer:source "$ZIPLINE_SCRIPT"; workspace_footer dir cycle')
    fi
    fzf "${options[@]}" "$@"
}

# Keep Shift-Tab available even when the next step is free-form text, not a list.
prompt_line() {
    local value
    if [[ ${launch_picker:-} == picker ]]; then
        launch_fzf --prompt="$1: " --info=hidden --bind=enter:accept-or-print-query </dev/null
    else
        printf '%s: ' "$1" >&2
        read -r value </dev/tty || return 1
        printf '%s\n' "$value"
    fi
}

prompt_with_default() {
    local prompt="$1"
    local default="$2"
    local value

    value=$(prompt_line "$prompt [$default]") || return 1
    printf '%s\n' "${value:-$default}"
}

prompt_required() {
    local prompt="$1"
    local value

    while true; do
        value=$(prompt_line "$prompt") || return 1
        [[ -n "$value" ]] && {
            printf '%s\n' "$value"
            return 0
        }
        printf 'Value cannot be empty.\n' >&2
    done
}

is_plain_dir_name() {
    local name="$1"
    [[ -n "$name" && "$name" != "." && "$name" != ".." && "$name" != */* && $name != *[[:cntrl:]]* ]]
}

prompt_unique_child_dir() {
    local parent="$1"
    local default="$2"
    local prompt="$3"
    local name path

    while true; do
        name=$(prompt_with_default "$prompt" "$default") || return 1
        is_plain_dir_name "$name" || {
            printf 'Use a plain directory name without slashes.\n' >&2
            continue
        }

        path="$parent/$name"
        if [[ -e "$path" ]]; then
            printf '%s already exists. Choose a different name.\n' "$path" >&2
            continue
        fi

        printf '%s\n' "$name"
        return 0
    done
}

prompt_unique_child_dir_required() {
    local parent="$1"
    local prompt="$2"
    local name path

    while true; do
        name=$(prompt_required "$prompt") || return 1
        is_plain_dir_name "$name" || {
            printf 'Use a plain directory name without slashes.\n' >&2
            continue
        }

        path="$parent/$name"
        if [[ -e "$path" ]]; then
            printf '%s already exists. Choose a different name.\n' "$path" >&2
            continue
        fi

        printf '%s\n' "$name"
        return 0
    done
}
