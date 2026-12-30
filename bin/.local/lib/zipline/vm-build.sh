# shellcheck shell=bash
# Build once per software change, not per workspace. A separate bash keeps
# errexit active in the builder even when startup handles a failure below.
ensure_profile() {
    if ! /usr/bin/bash -p "$lib/vm.sh" ensure-profile >&2; then
        [[ -s $bundle && ( -s $template || -f $1 ) ]] || die 'cannot prepare initial workspace profile'
        printf 'Zipline: profile update failed. Using the previous bundle; will retry next boot.\n' >&2
    fi
}

cache_bundle_digest() {
    /usr/bin/env -i HOME="$HOME" PATH=/usr/bin "$node" "$lib/bundle.mts" "$bundle"
}

build_profile() (
    local mode=${1:-} stamp=$runtime/profile-v$generation.inputs digest tmp archive=$bundle
    exec 8>"$runtime/build.lock"
    if [[ $mode == --auto ]]; then
        flock -n 8 || { printf 'Zipline: waiting for workspace profile build...\n' >&2; flock 8; }
    else
        flock -n 8 || die 'VM build already running'
    fi
    if [[ $mode != --reuse ]]; then
        digest=$(bash "$lib/vm-profile.sh" --digest)
        [[ $digest =~ ^[0-9a-f]{64}$ ]] || die 'invalid profile fingerprint'
        if [[ $mode == --auto && -s $bundle && -f $stamp && $(<"$stamp") == "$digest" ]]; then
            if [[ -s $template ]]; then
                # Populate the sidecar once for already-installed generation 2 bundles.
                if [[ ! -s $bundle.digest || $bundle -nt $bundle.digest ]]; then cache_bundle_digest; fi
                exit 0
            fi
            mode=--reuse
        fi
    fi
    vm_image_check "$base_image" "$base_bytes"
    tmp=$(mktemp -d "$runtime/.profile.XXXXXXXX")
    trap 'rm -rf -- "$tmp"' EXIT
    if [[ $mode == --reuse ]]; then
        [[ -s $archive ]] || die 'offline bundle missing; run vm.sh build-profile first'
    else
        printf 'Zipline: building updated workspace tools in a disposable VM...\n' >&2
        bash "$lib/vm-profile.sh" "$tmp"
        vm_task profile "$tmp" --disk "$tmp/root.ext4"
        archive=$tmp/profile.tar.gz
    fi
    gzip -t "$archive"
    # Start from the pristine base, never from the online build VM or a workspace.
    printf 'Zipline: preparing offline workspace template...\n' >&2
    vm_task prepare "$tmp" --disk "$tmp/prepared.ext4" --archive "$archive"
    vm_image_check "$tmp/prepared.ext4" "$workspace_bytes"
    if [[ $mode != --reuse ]]; then
        [[ $(bash "$lib/vm-profile.sh" --digest) == "$digest" ]] || die 'profile inputs changed during build'
        printf '%s\n' "$digest" >"$tmp/inputs"
        # A crash between renames must not mark a partial publication current.
        rm -f "$stamp"
        mv -T "$archive" "$bundle"
    fi
    mv -T "$tmp/prepared.ext4" "$template"
    cache_bundle_digest
    if [[ $mode != --reuse ]]; then mv -T "$tmp/inputs" "$stamp"; fi
    printf 'Zipline: prepared offline workspace template. Existing disks update on next boot.\n'
)
