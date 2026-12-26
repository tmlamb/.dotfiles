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
for ns in user mnt pid ipc uts net; do
    readlink "/proc/self/ns/$ns" >"$checkout/host-$ns"
done
export SANDBOX_SECRET=canary SSH_AUTH_SOCK="$fixture/private"
"${run[@]}" bash -seu -- "$checkout" "$sibling" "$HOME" '--literal *' '' 9<"$fixture/private" <<'INSIDE'
    checkout=$1 sibling=$2 host_home=$3
    private=${checkout%/*}/private
    [[ $PWD == "$checkout" && $4 == "--literal *" && -z $5 ]]
    [[ $(git rev-parse --show-toplevel) == "$checkout" && ! -w .git && ! -w .git/config ]]
    if touch .git/should-not-write 2>/dev/null; then exit 1; fi
    [[ ! -v SANDBOX_SECRET && ! -v SSH_AUTH_SOCK && ! -e /proc/self/fd/9 ]]
    [[ ! -e escape && ! -e ../private && ! -e "$private" && ! -e /proc/1/root"$private" ]]
    [[ ! -e "$sibling" && ! -e "$host_home/.pi/agent" && ! -e /run/user ]]
    [[ ! -e /run/agent/pi-broker.sock && ! -e /opt/pi-profile ]]
    for mount in / /usr /usr/local /opt/pi/release /opt/node/bin/node /opt/node/lib/node_modules/npm; do
        [[ $(findmnt -nr -o VFS-OPTIONS -M "$mount") == ro,* ]]
    done
    touch edited /tmp/transient "$HOME/marker" "$PI_CODING_AGENT_DIR/marker" "$XDG_CACHE_HOME/marker"
    git status --short
    # Verify the resulting kernel state, not just the launcher's arguments.
    grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/self/status
    grep -Eq '^Seccomp:[[:space:]]+2$' /proc/self/status
    for set in CapInh CapPrm CapEff CapBnd CapAmb; do
        grep -Eq "^$set:[[:space:]]+0+$" /proc/self/status
    done
    capsh --current | grep -Fx 'Current: ='
    for ns in user mnt pid ipc uts net; do
        inner=$(readlink "/proc/self/ns/$ns")
        read -r outer <"host-$ns"
        [[ -n $inner && -n $outer && $inner != "$outer" ]]
    done
    python3 -IS - <<'PY'
import ctypes, errno
lib = ctypes.CDLL(None, use_errno=True)
# An invalid keyctl operation normally returns EOPNOTSUPP; the filter denies
# the syscall itself, without accessing any key material.
nr = ctypes.CDLL('libseccomp.so.2').seccomp_syscall_resolve_name(b'keyctl')
assert nr >= 0 and lib.syscall(nr, -1, 0, 0, 0, 0) == -1 and ctypes.get_errno() == errno.EPERM
PY
    pi --version
    node --version
    npm --version
    npx --version
    if [[ -x /usr/bin/go ]]; then
        [[ $(command -v go) == /usr/bin/go && $(go env GOROOT) == /usr/* ]]
        [[ $(go env GOMODCACHE) == "$HOME"/* && $(go env GOCACHE) == "$XDG_CACHE_HOME"/* ]]
        mkdir -p "$(go env GOCACHE)"
        touch "$(go env GOCACHE)/agent-only"
    fi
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

python3 -ISB "$(dirname "$0")/docker-session.py" "$launcher" "$checkout" "$sibling"

# Compose is a client, not a grant to a daemon. Resolve a synthetic build
# and a relative bind in a path with spaces, without pulling or starting it.
DOCKER_HOST=unix:///run/docker.sock DOCKER_CONTEXT=canary DOCKER_CONFIG="$fixture" \
    "${run[@]}" --workspace bash -seu <<'INSIDE'
    set -o pipefail
    [[ ! -v DOCKER_HOST && ! -v DOCKER_CONTEXT && ! -v DOCKER_CONFIG ]]
    [[ ! -e /run/docker.sock && ! -e /var/run/docker.sock && ! -e /dev/kvm ]]
    if [[ ! -x /usr/bin/docker || ! -x /usr/lib/docker/cli-plugins/docker-compose ]]; then
        echo 'SKIP  Docker Compose client fixture (not installed)'
        exit 0
    fi
    docker compose version
    docker compose -f - config --format json <<'YAML' | jq -e --arg root "$PWD" '
        .services.app.build.context == $root and
        .services.app.volumes[0].source == ($root + "/sub") and
        .services.app.volumes[0].read_only and
        .services.app.depends_on.seed.condition == "service_completed_successfully"'
services:
  seed:
    image: scratch
  app:
    build: .
    volumes: ["./sub:/input:ro"]
    depends_on:
      seed:
        condition: service_completed_successfully
YAML
INSIDE

# A Pi launch refreshes host preferences, even for existing scopes. Local
# settings outside the allowlist survive; removed host defaults reset.
settings=$state/agent/settings.json
printf '%s\n' '{"tuiMode":"stale","theme":"stale","defaultModel":"stale","defaultProvider":"stale","defaultThinkingLevel":"stale","localOnly":true}' > "$settings"
"${run[@]}" pi --version

# Verify offline selection without reading a real project or its dependencies.
if [[ -x /usr/bin/go ]]; then
    "${run[@]}" --workspace bash -seu <<'INSIDE'
        [[ $(command -v go) == /usr/bin/go && $(go env GOMODCACHE) == "$HOME"/* ]]
        [[ $(go env GOCACHE) == "$XDG_CACHE_HOME"/* && ! -e $(go env GOCACHE)/agent-only ]]
INSIDE
fi
mapfile -t versions <"$(dirname "$0")/../arch/pnpm.versions"
((${#versions[@]}))
cached=()
for version in "${versions[@]}"; do
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    if [[ ! -f $HOME/.cache/node/corepack/v1/pnpm/$version/.corepack ]]; then
        printf 'SKIP  pnpm %s offline fixture (not cached)\n' "$version"
        continue
    fi
    cached+=("$version")
    "${run[@]}" --workspace bash -s -- "$version" <"$(dirname "$0")/pnpm-workspace.sh"
    # The same workspace retains its store. Neither the agent nor another
    # checkout may see its sentinel at the same synthetic path.
    read -r marker <"$checkout/pnpm-$version/store-marker"
    "${run[@]}" --workspace test -f "$marker"
    "${run[@]}" test ! -e "$marker"
    "$launcher" --repo "$sibling" --workspace test ! -e "$marker"
done
# Hide a single cached release behind a disposable mount, never changing the
# real installation. The healthy pin still works; the unavailable pin must
# fail offline rather than switching to another approved version.
if ((${#cached[@]} >= 2)); then
    mkdir -m 700 "$fixture/optional-state"
    bwrap --unshare-user --ro-bind / / --proc /proc --dev /dev --bind "$fixture" "$fixture" \
        --bind "$fixture/optional-state" "$HOME/.local/state" \
        --tmpfs "$HOME/.cache/node/corepack/v1/pnpm/${cached[0]}" -- \
        "${run[@]}" --workspace bash -seu -- "${cached[0]}" "${cached[1]}" 2>"$fixture/optional-log" <<'INSIDE'
        [[ ! -e /opt/corepack/v1/pnpm/$1 && ! -w /opt/corepack/v1/pnpm/$2 ]]
        (cd "pnpm-$2" && [[ $(pnpm --version) == "$2" ]])
        cd "pnpm-$1"
        if pnpm --version; then exit 1; fi
INSIDE
    grep -Fq "skipped invalid pnpm releases: ${cached[0]}" "$fixture/optional-log"
fi
profile=$HOME/.pi/agent/settings.json
if [[ ! -f $profile ]]; then profile=/dev/null; fi
jq -e --slurpfile host "$profile" '
    .tuiMode == $host[0].tuiMode and .theme == $host[0].theme and
    .defaultModel == $host[0].defaultModel and .defaultProvider == $host[0].defaultProvider and
    .defaultThinkingLevel == $host[0].defaultThinkingLevel and .localOnly == true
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

# Verify the live cgroup, not just the systemd-run arguments.
"${run[@]}" bash -c 'touch scoped; for i in {1..100}; do [[ ! -e stop ]] || exit 0; sleep .05; done; exit 1' &
scope_pid=$!
for _ in {1..80}; do [[ ! -e $checkout/scoped ]] || break; sleep .05; done
[[ -e $checkout/scoped ]]
limits=/sys/fs/cgroup$(cut -d: -f3 "/proc/$scope_pid/cgroup")
read -r quota period <"$limits/cpu.max"
[[ $quota == "$((4 * period))" && $(<"$limits/memory.max") == 8589934592 && $(<"$limits/pids.max") == 512 ]]
touch "$checkout/stop"
wait "$scope_pid"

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
assert not connected
assert ('uplink0' in dict(socket.if_nameindex()).values()) == (sys.argv[2] == 'host')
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
# Preflight and actual pane launches must reject the same hazards. A new
# hazard after a successful check must not be grandfathered into the grant.
plain="$fixture/plain directory"
mkdir -p "$plain/child"
"$launcher" --check-directory "$plain"
for hazard in .git .bare .zipline.json fifo hardlink; do
    case $hazard in
        fifo) mkfifo "$plain/child/$hazard" ;;
        hardlink) ln "$fixture/private" "$plain/child/$hazard" ;;
        *) touch "$plain/child/$hazard" ;;
    esac
    if "$launcher" --check-directory "$plain"; then exit 1; fi
    expect_rejection --directory "$plain"
    [[ ! -e $plain/ran ]]
    rm "$plain/child/$hazard"
done
expect_rejection --directory "$HOME"
expect_rejection --directory "$HOME/.local/state"
expect_rejection --directory "$checkout/.git"
expect_rejection --directory "$checkout" --repo "$sibling"
expect_rejection --context "$sibling" --directory "$checkout"
expect_rejection --directory "$checkout/sub/.."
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
expect_isolation_failure 'cannot grant toolchain' --tmpfs "$HOME/.local/bin"
expect_isolation_failure 'Creating new namespace failed' --disable-userns

mv "$state/cache" "$state/old-cache"
ln -s "$fixture" "$state/cache"
expect_rejection --repo "$checkout"

mv "$sibling/.git" "$sibling/metadata"
printf 'gitdir: metadata\n' > "$sibling/.git"
expect_rejection --repo "$sibling"
echo 'Sandbox checks passed.'
