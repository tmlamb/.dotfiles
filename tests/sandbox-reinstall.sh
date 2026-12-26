#!/usr/bin/bash
# Exercise the documented installation layout without using the live Stow tree.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
home=$fixture/second-user
mkdir -p "$home/.dotfiles"
# Only files known to Git, with current working-tree contents for local runs.
git ls-files -z -- install stowdirs bin nvim pi pi-broker tmux zsh personal |
    while IFS= read -r -d '' path; do
        if [[ -e $path || -L $path ]]; then printf '%s\0' "$path"; fi
    done | tar -cf - --null -T - | tar -xf - -C "$home/.dotfiles"
(
    cd "$home/.dotfiles"
    touch pi/.pi/agent/{auth,settings}.json
    mkdir -p pi/.pi/agent/{sessions,install,npm}
    touch pi/.pi/agent/{sessions,install,npm}/private
    touch pi/.pi/agent/extensions/mentor/.env pi/.pi/agent/extensions/mentor/.npmrc
    export HOME=$home
    unset DOTFILES STOW_FOLDERS
    # A user or checkout .stowrc must not turn a conflict into an adoption.
    printf '%s\n' --adopt >"$home/.stowrc"
    printf '%s\n' --adopt >.stowrc
    original=$(sha256sum zsh/.zshrc)
    cd "$fixture"
    installer=$home/.dotfiles/install
    "$installer" >preview 2>&1
    [[ ! -e $home/.local && ! -e $home/.pi && ! -e $home/.zshrc ]]
    grep -Fq 'Preview only' preview
    if STOW_FOLDERS=bin,../other "$installer" --apply >error 2>&1; then exit 1; fi
    if DBUS_SESSION_BUS_ADDRESS="unix:path=$fixture/no-bus" "$installer" --apply --enable-broker >error 2>&1; then exit 1; fi
    [[ ! -e $home/.local ]]
    # Partial installation, then a conflict late in the complete selection.
    STOW_FOLDERS=tmux "$home/.dotfiles/stowdirs" --apply
    before=$(stat -c '%i' "$home/.tmux.conf")
    printf 'private\n' >"$home/.zshrc"
    if "$installer" --apply >error 2>&1; then exit 1; fi
    grep -Fq 'resolve conflicts manually' error
    [[ $(<"$home/.zshrc") == private && ! -e $home/.local && ! -e $home/.pi ]]
    [[ $(cd "$home/.dotfiles" && sha256sum zsh/.zshrc) == "$original" ]]
    mv "$home/.zshrc" "$fixture/private-zshrc"
    for _ in 1 2; do
        "$installer" --apply
        [[ $(stat -c '%i' "$home/.tmux.conf") == "$before" ]]
        for file in .local/scripts/{sandbox,zipline} .config/systemd/user/pi-broker.{socket,service} \
            .local/lib/pi-broker/{main.mjs,extension.ts} .tmux.conf .zshrc .config/personal/alias \
            .config/nvim/lua/tom/init.lua .pi/agent/extensions/{zipline.ts,mentor/index.ts}; do
            [[ -L $home/$file && -f $home/$file ]]
        done
    done
    # Minimal shell works without a restored Oh My Zsh tree or personal prompt.
    # shellcheck disable=SC2016
    printf '%s\n' 'source ~/.zshrc' '[[ $commands[zipline] == $HOME/.local/scripts/zipline ]]' >minimal.zsh
    env -i HOME="$home" PATH=/usr/bin TERM=xterm-256color script -qec 'exec zsh -fi minimal.zsh 2>shell-errors' /dev/null </dev/null
    if [[ -s shell-errors ]]; then head shell-errors >&2; exit 1; fi
    [[ ! -e $home/package.json && ! -e $home/node_modules ]]
    [[ ! -e $home/.pi/agent/extensions/mentor/.env && ! -e $home/.pi/agent/extensions/mentor/.npmrc ]]
    for private in "$home/.pi/agent/"{auth.json,settings.json,sessions,install,npm}; do
        [[ ! -e $private && ! -L $private ]]
    done
)
# Exercise package planning without access to real pacman or sudo. The only
# executables in the private /usr/bin are the interpreter, two path tools and
# the fixture scripts. The applied command must match the reviewed manifest.
mkdir -p "$home/.dotfiles/arch"
cp arch/sandbox.packages "$home/.dotfiles/arch/"
cat >"$fixture/pacman" <<'PACMAN'
#!/usr/bin/bash
[[ $1 == -T && $2 == -- ]] || exit 2
printf 'bubblewrap\n'
exit 127
PACMAN
cat >"$fixture/sudo" <<'SUDO'
#!/usr/bin/bash
printf '%s\n' "$@" >"$HOME/transaction"
SUDO
chmod +x "$fixture/"{pacman,sudo}
plan=(bwrap --unshare-all --ro-bind / / --tmpfs /usr/bin --bind "$home" "$home" --setenv HOME "$home")
for tool in bash realpath dirname; do plan+=(--ro-bind "/usr/bin/$tool" "/usr/bin/$tool"); done
plan+=(--ro-bind "$fixture/pacman" /usr/bin/pacman --ro-bind "$fixture/sudo" /usr/bin/sudo -- "$home/.dotfiles/install" --packages)
"${plan[@]}" >"$fixture/preview"
grep -qx bubblewrap "$fixture/preview"
[[ ! -e $home/transaction ]]
"${plan[@]}" --apply
{
    printf '%s\n' /usr/bin/pacman -S --needed --
    grep -Ev '^(#|$)' arch/sandbox.packages | while read -r name; do
        if [[ $name == neovim && -x /usr/local/bin/nvim && -d /usr/local/share/nvim/runtime ]]; then continue; fi
        echo "$name"
    done
} | cmp - "$home/transaction"
# The Ansible interface must report exactly the same selection as pacman.
"$home/.dotfiles/install" --list-packages | cmp - <(tail -n +5 "$home/transaction")
rm "$home/transaction"
printf '%s\n' '--noconfirm' >>"$home/.dotfiles/arch/sandbox.packages"
if "${plan[@]}" --apply 2>"$fixture/error"; then exit 1; fi
grep -q 'invalid package' "$fixture/error"
[[ ! -e $home/transaction ]]
# Fake the managed runtimes, never install packages or read the user's Pi profile.
install=$home/.pi/agent/install
mkdir -p "$install/releases/test/node_modules/.bin" "$home/.local/"{bin,lib/node_modules/npm/bin,share/nvim/lazy/lazy.nvim}
printf 'test\n' >"$install/current-version"
node=$home/.local/bin/node
npm=$home/.local/lib/node_modules/npm
install -m 755 /usr/bin/true "$node"
mkdir "$npm/lib"
touch "$npm/lib/cli.js"
printf '%s\n' '{"name":"npm","version":"11.0.0"}' >"$npm/package.json"
for cli in npm npx; do
    install -m 755 /usr/bin/true "$home/.local/lib/node_modules/npm/bin/$cli-cli.js"
done
cat >"$install/releases/test/node_modules/.bin/pi" <<'PI'
#!/usr/bin/bash
set -eu
cd /opt/pi-profile/extensions
[[ -s zipline.ts && -s mentor/index.ts && ! -w mentor/index.ts && ! -e mentor/.env && ! -e mentor/unstowed ]]
PI
chmod +x "$install/releases/test/node_modules/.bin/pi"
git init -q "$home/project"
touch "$home/.dotfiles/pi/.pi/agent/extensions/mentor/unstowed" "$home/.pi/agent/extensions/mentor/.env"
# Use a different home basename and hide the real home in the outer namespace.
# The inner launcher still creates its own systemd scope, seccomp and mounts.
export HOME=/home/second-user
outer=(bwrap --unshare-user --ro-bind / / --dev /dev --proc /proc --tmpfs /home
       --bind "$home" "$HOME" --chdir "$HOME/project")
# No TUN in the synthetic host: fail before executing anything, never fall
# back to sharing the host namespace or silently start an offline workload.
if "${outer[@]}" -- "$HOME/.local/scripts/sandbox" --network host touch ran >"$fixture/no-tun" 2>&1; then exit 1; fi
grep -q 'cannot set up isolated internet access' "$fixture/no-tun"
[[ ! -e $home/project/ran ]]
# Only the outer synthetic host gets TUN. The inner matrix checks it is hidden.
run=("${outer[@]}" --dev-bind /dev/net/tun /dev/net/tun -- "$HOME/.local/scripts/sandbox")
"${run[@]}" --workspace bash -ec 'cd /opt/workspace/nvim; [[ -s lua/tom/init.lua && ! -w lua/tom/init.lua && -s lsp/ts_ls.lua ]]'
"${run[@]}" pi
# A missing Pi installation blocks agent launches, not unrelated shell work.
mv "$install/current-version" "$install/selector.saved"
"${run[@]}" --workspace bash -ec '[[ ! -e /opt/pi ]]'
if "${run[@]}" pi >"$fixture/error" 2>&1; then exit 1; fi
grep -q 'managed Pi installation required' "$fixture/error"
mv "$install/selector.saved" "$install/current-version"

# An atomic host upgrade at the approved locations needs no launcher edit.
# Check host lookup before exec, not just an eventual failure of the CLI.
reject_tool() {
    if "$@" --workspace touch ran >"$fixture/error" 2>&1; then exit 1; fi
    grep -Eq 'cannot grant toolchain|unexpected nested mount' "$fixture/error" || { head "$fixture/error"; exit 1; }
    [[ ! -e $home/project/ran ]]
}
for version in 24.0.0 25.0.0; do
    printf '#!/usr/bin/bash\necho v%s\n' "$version" >"$node.new"
    chmod 755 "$node.new"
    mv "$node.new" "$node"
    printf '{"name":"npm","version":"%s"}\n' "$version" >"$npm/package.json"
    # shellcheck disable=SC2016
    "${run[@]}" --workspace bash -ec '
        [[ $(node --version) == v"$1" && ! -w /opt/node/bin/node ]]
        [[ $(jq -r .version /opt/node/lib/node_modules/npm/package.json) == "$1" ]]
        [[ ! -w /opt/node/lib/node_modules/npm/package.json ]]' test "$version"
done
for path in "$node" "$npm" "$npm/bin/npx-cli.js" "$npm/lib/cli.js"; do
    mv "$path" "$path.real"
    reject_tool "${run[@]}"
    ln -s "${path##*/}.real" "$path"
    reject_tool "${run[@]}"
    rm "$path"
    mv "$path.real" "$path"
done
reject_tool "${outer[@]}" --ro-bind /usr/bin/true "$HOME/.local/bin/node" -- "$HOME/.local/scripts/sandbox"
reject_tool "${outer[@]}" --tmpfs "$HOME/.local/lib/node_modules/npm/hidden" -- "$HOME/.local/scripts/sandbox"
# Host resources stay protected even when selected explicitly. Use only the
# synthetic profile; a rejection must occur before the command can run.
mkdir -p "$home/.agents/skills" "$home/.ssh" "$home/.gnupg" "$home/bin" "$home/.config/zipline"
touch "$home/.agents/skills/example"
reject_directory() {
    local reason=$1
    shift
    if "${run[@]}" --directory "$@" true 2>"$fixture/error"; then exit 1; fi
    grep -Fq "$reason" "$fixture/error" || { head "$fixture/error" >&2; exit 1; }
}
mkdir -p "$home/.cache/node/corepack/v1/pnpm" "$home/.local/lib/node_modules/corepack"
for path in .local/bin .pi/agent bin .dotfiles/bin/.local/lib/sandbox .cache/node .cache/node/corepack/v1/pnpm .local/lib/node_modules/corepack; do
    reject_directory 'overlaps' "$HOME/$path" --approve-sensitive
done
rmdir "$home/.local/lib/node_modules/corepack"
reject_directory 'overlaps' "$HOME/.dotfiles" --access read-write --approve-sensitive
for path in .ssh .gnupg; do
    reject_directory 'approve-sensitive' "$HOME/$path"
    reject_directory 'require Restricted' "$HOME/$path" --approve-sensitive --network host
    reject_directory 'require Restricted' "$HOME/$path" --approve-sensitive --agent on
    reject_directory 'require Restricted' "$HOME/$path" --approve-sensitive --access read-write
    reject_directory 'broker disabled' "$HOME/$path" --approve-sensitive --broker
    reject_directory 'no forwarding' "$HOME/$path" --workspace --approve-sensitive --forward 3100
    "${run[@]}" --directory "$HOME/$path" --approve-sensitive bash -ec '
        [[ ! -w . && ! -e /opt/pi && ! -e /run/agent/pi-broker.sock && $ZIPLINE_SANDBOX_NETWORK == none ]]'
done
for path in .config .dotfiles .agents; do
    "${run[@]}" --check-directory "$HOME/$path" | jq -e '.access == "read-only" and .agent == "off" and (.approval | not)' >/dev/null
    reject_directory 'approve-sensitive' "$HOME/$path" --network host
    reject_directory 'approve-sensitive' "$HOME/$path" --agent on
done
reject_directory 'approve-sensitive' "$HOME/.config/zipline" --access read-write
"${run[@]}" --directory "$HOME/.config/zipline" --approve-sensitive --access read-write bash -ec 'touch approved; [[ ! -e /opt/pi ]]'
[[ -f $home/.config/zipline/approved ]]
"${run[@]}" --directory "$HOME/.config/zipline" --network host --approve-sensitive bash -ec '
    [[ ! -w . && ! -e /opt/pi && $ZIPLINE_SANDBOX_NETWORK == host ]]'
mkdir -p "$home/private/keys"
ln -s private/keys "$home/.aws"
for path in private private/keys; do
    if "${run[@]}" --check-directory "$HOME/$path" 2>"$fixture/error"; then exit 1; fi
    grep -Fq 'linked host profile' "$fixture/error"
done
for path in .agents .agents/skills; do
    "${run[@]}" --check-directory "$HOME/$path"
    "${run[@]}" --directory "$HOME/$path" bash -ec '[[ ! -w . && -r $1 && ! -w $1 ]]' test "$HOME/.agents/skills/example"
done
# A checkout marker alone must not enable writes or model access.
"${run[@]}" --check-directory "$HOME/project" | jq -e '.class == "unknown" and .access == "read-only" and .agent == "off"' >/dev/null
reject_directory 'approve-sensitive' "$HOME/project" --access read-write
reject_directory 'approve-sensitive' "$HOME/project" --agent on
reject_directory 'approve-sensitive' "$HOME/project" --network host
"${run[@]}" --workspace --directory "$HOME/project" --access read-write --approve-sensitive bash -ec '[[ -w . && ! -w .git && ! -w .git/config ]]'
mkdir -p "$home"/{Downloads,workspaces/example,go/src/example,go/pkg/mod,.config/gh,.config/google-chrome,.pulumi,.expo,.zen}
"${run[@]}" --check-directory "$HOME/Downloads" | jq -e '.class == "personal" and .agent == "off"' >/dev/null
for path in workspaces/example go/src/example; do
    "${run[@]}" --check-directory "$HOME/$path" | jq -e '.class == "development" and .access == "read-write" and .agent == "on"' >/dev/null
done
for path in .config/gh .config/google-chrome .pulumi .expo .zen; do
    reject_directory 'require Restricted' "$HOME/$path" --approve-sensitive --network host
done
# Credential masks apply to both read-only and writable parent mounts.
touch "$home/.config/gh/private" "$home/.config/google-chrome/private"
for access in read-only read-write; do
    "${run[@]}" --directory "$HOME/.config" --access "$access" --network host --approve-sensitive bash -ec '
        [[ -d gh && ! -w gh && ! -e gh/private && ! -e google-chrome/private && -d zipline ]]'
done
"${run[@]}" --directory "$HOME/go" bash -ec '[[ -d pkg/mod && ! -e bin && ! -w . && ! -e /opt/pi ]]'
mkdir "$home/go/bin"
touch "$home/go/bin/tool"
"${run[@]}" --directory "$HOME/go" bash -ec '[[ -d bin && ! -e bin/tool && ! -w bin && ! -w pkg/mod ]]'
reject_directory 'overlaps' "$HOME/go/bin"
reject_directory 'read-only' "$HOME/go" --access read-write --approve-sensitive
reject_directory 'read-only' "$HOME/go/pkg/mod" --access read-write --approve-sensitive
# Run the same mount/namespace/descriptor audit against each directory class.
# The generated probe lives in the fake home, not the corresponding real path.
mkdir "$home/inbox"
touch "$home/matrix-private"
for path in inbox Downloads .ssh .config go workspaces/example; do
    python3 -ISB tests/permission-matrix.py "$home/$path"
    masks=()
    opts=()
    role=directory-ro
    case $path in
        .ssh) opts=(--approve-sensitive) ;;
        .config) masks=(gh google-chrome) ;;
        go) masks=(bin) ;;
        workspaces/example) role=directory-rw ;;
    esac
    "${run[@]}" --directory "$HOME/$path" --workspace "${opts[@]}" python3 -ISB matrix.py "$role" "$HOME/$path" "${masks[@]}"
done
"${run[@]}" --directory "$HOME/.config" --workspace --approve-sensitive --network host \
    python3 -ISB matrix.py directory-networked "$HOME/.config" gh google-chrome

# One directory, one changed permission at a time. A marker and a dangling
# cache link must survive reopening the same policy but never cross policies.
inbox=("${run[@]}" --directory "$HOME/inbox" --workspace)
"${inbox[@]}" bash -ec '
    touch ~/prior "$XDG_CACHE_HOME/prior"
    ln -s "$1/matrix-private" "$XDG_CACHE_HOME/outside"
' test "$HOME"
for flag in '--network host' '--access read-write' '--agent on'; do
    read -r option value <<<"$flag"
    "${inbox[@]}" --approve-sensitive "$option" "$value" bash -ec '
        [[ ! -e ~/prior && ! -e $XDG_CACHE_HOME/prior && ! -L $XDG_CACHE_HOME/outside && ! -e ~/other ]] || exit 1
        touch ~/other
    '
done
"${inbox[@]}" bash -ec '
    [[ -f ~/prior && -f $XDG_CACHE_HOME/prior && ! -e ~/other && -L $XDG_CACHE_HOME/outside && ! -e $XDG_CACHE_HOME/outside ]]'
# An unrelated link must abort before the requested command executes.
ln -s /usr/bin/true "$home/.config/nvim/lua/unexpected"
if "${run[@]}" --workspace touch ran 2>"$fixture/error"; then exit 1; fi
[[ ! -e $home/project/ran ]]
grep -Fq 'unexpected Stow profile entry' "$fixture/error"
