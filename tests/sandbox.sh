#!/usr/bin/bash
set -euo pipefail
launcher=$(realpath "$(dirname "$0")/../bin/.local/scripts/sandbox")
fixture=$(mktemp -d "$HOME/sandbox-test.XXXXXXXX")
checkout="$fixture/repo a"
sibling="$fixture/repo b"

state_for() {
    local hash
    hash=$(printf %s "$1" | sha256sum)
    printf '%s/.local/state/sandbox/projects/%s' "$HOME" "${hash%% *}"
}

state=$(state_for "$checkout")
sibling_state=$(state_for "$sibling")
[[ ! -e $state && ! -e $sibling_state ]] || exit 1
trap 'rm -rf -- "$fixture" "$state" "$sibling_state"' EXIT

git init -q "$checkout"
git init -q "$sibling"
mkdir "$checkout/sub"
touch "$fixture/private" "$sibling/secret"
ln -s "$fixture/private" "$checkout/escape"
printf '%s\n' '{"scripts":{"test":"node -e \"process.exit(0)\""}}' > "$checkout/package.json"
run=("$launcher" --repo "$checkout")

# Deliberately offer host secrets through the environment, an open file (fd 9),
# and a checkout symlink. None should survive the sandbox boundary.
export SANDBOX_SECRET=canary SSH_AUTH_SOCK="$fixture/private"
"${run[@]}" bash -seu -- "$checkout" "$sibling" "$HOME" '--literal *' '' 9<"$fixture/private" <<'INSIDE'
    checkout=$1 sibling=$2 host_home=$3
    private=${checkout%/*}/private
    [[ $PWD == "$checkout" && $4 == "--literal *" && -z $5 ]]
    [[ $(git rev-parse --show-toplevel) == "$checkout" ]]
    [[ ! -v SANDBOX_SECRET && ! -v SSH_AUTH_SOCK && ! -e /proc/self/fd/9 ]]
    [[ ! -e escape && ! -e ../private && ! -e "$private" && ! -e /proc/1/root"$private" ]]
    [[ ! -e "$sibling" && ! -e "$host_home/.pi/agent" && ! -e /run/user ]]
    [[ ! -e /run/agent/pi-broker.sock && ! -e /opt/pi-profile ]]
    for mount in / /usr /usr/local /opt/pi/release /opt/node/bin/node /opt/node/lib/node_modules/npm; do
        [[ $(findmnt -nr -o VFS-OPTIONS -M "$mount") == ro,* ]]
    done
    touch edited /tmp/transient "$HOME/marker" "$PI_CODING_AGENT_DIR/marker" "$XDG_CACHE_HOME/marker"
    git status --short
    pi --version
    node --version
    npm --version
    npx --version
    rg --version >/dev/null
    npm test --offline
INSIDE

# Reopening from a subdirectory keeps the same private state but gets a fresh /tmp.
[[ -f $checkout/edited && -f $state/agent/marker ]]
(
    cd "$checkout/sub"
    "$launcher" bash -seu -- "$checkout" <<'INSIDE'
        [[ $PWD == "$1/sub" && ! -e /tmp/transient ]]
        [[ -f ~/marker && -f $PI_CODING_AGENT_DIR/marker && -f $XDG_CACHE_HOME/marker ]]
        rm ../edited
INSIDE
)
[[ ! -e $checkout/edited ]]
"$launcher" --repo "$sibling" bash -seu <<'INSIDE'
    [[ ! -e ~/marker && ! -e $PI_CODING_AGENT_DIR/marker && ! -e $XDG_CACHE_HOME/marker ]]
INSIDE

# A Pi launch refreshes host preferences, even for existing scopes. Local
# non-UI settings survive; no credentials or model defaults come from the host.
settings=$state/agent/settings.json
printf '%s\n' '{"tuiMode":"stale","theme":"stale","defaultModel":"local-only"}' > "$settings"
"${run[@]}" pi --version
profile=$HOME/.pi/agent/settings.json
if [[ ! -f $profile ]]; then profile=/dev/null; fi
jq -e --slurpfile host "$profile" '
    .tuiMode == $host[0].tuiMode and .theme == $host[0].theme and
    .defaultModel == "local-only" and (has("defaultProvider") | not)
' "$settings" >/dev/null
if compgen -G "$HOME/.pi/agent/extensions/*" >/dev/null; then
    [[ $(readlink "$state/agent/extensions") == /opt/pi-profile/extensions ]]
fi
# A sandbox-controlled link must not redirect a settings merge on the host.
mv "$settings" "$settings.saved"
ln -s "$fixture/private" "$settings"
if "${run[@]}" pi --version; then exit 1; fi
[[ ! -s $fixture/private ]]
mv -T "$settings.saved" "$settings"

status=0
"${run[@]}" bash -c 'exit 37' || status=$?
[[ $status == 37 ]]

# The lock is held by the descendant, not its parent. It must disappear when
# the foreground process exits, even when the child ignores terminal hangup.
"${run[@]}" bash -ec '
    (trap "" HUP; exec 9>orphan.lock; flock 9; touch ready; exec sleep 60) &
    for i in {1..100}; do [[ ! -e ready ]] || exit 0; sleep .02; done
    exit 1
'
flock -w 3 "$checkout/orphan.lock" true

# Keep the listener in the host namespace; no external network requests.
python3 - "$launcher" "$checkout" <<'PY'
import socket, subprocess, sys
launcher, repo = sys.argv[1:]
with socket.socket() as server:
    server.bind(('127.0.0.1', 0))
    server.listen()
    port = str(server.getsockname()[1])
    for mode in ('none', 'host'):
        check = '''import socket, sys
s = socket.socket()
s.settimeout(2)
connected = s.connect_ex(('127.0.0.1', int(sys.argv[1]))) == 0
assert connected == (sys.argv[2] == 'host')
'''
        subprocess.run([launcher, '--repo', repo, '--network', mode, 'python3', '-c', check, port, mode], check=True)
PY

# Invalid grants must fail before running the command, not just return nonzero.
expect_rejection() {
    if "$launcher" "$@" touch ran; then
        echo "unexpected success: $*" >&2
        exit 1
    fi
    [[ ! -e $checkout/ran && ! -e $sibling/ran ]]
}
expect_rejection --repo "$HOME"
expect_rejection --repo "$checkout" --network invalid
expect_rejection --repo "$checkout" --unknown
expect_rejection --repo "$checkout" --broker
expect_rejection --worktree "$checkout"
expect_rejection --repo "$checkout" --repo "$sibling"

# Inject failures in an outer mount/user namespace. Never rename a real runtime
# or disable namespaces on the host. Require evidence of the intended failure.
expect_isolation_failure() {
    local reason=$1
    shift
    if bwrap --unshare-user --ro-bind / / --bind "$fixture" "$fixture" \
        "$@" -- "${run[@]}" touch "$checkout/ran" 2>"$fixture/error"; then
        echo "unexpected launch: $reason" >&2
        exit 1
    fi
    [[ ! -e $checkout/ran ]]
    grep -Fq "$reason" "$fixture/error" || { head "$fixture/error" >&2; exit 1; }
}
expect_isolation_failure 'unexpected nested mount' --tmpfs "$checkout/sub"
expect_isolation_failure 'cannot resolve' --tmpfs "$HOME/.local/bin"
expect_isolation_failure 'Creating new namespace failed' --disable-userns

mv "$state/cache" "$state/old-cache"
ln -s "$fixture" "$state/cache"
expect_rejection --repo "$checkout"

mv "$sibling/.git" "$sibling/metadata"
printf 'gitdir: metadata\n' > "$sibling/.git"
expect_rejection --repo "$sibling"
echo 'Sandbox checks passed.'
