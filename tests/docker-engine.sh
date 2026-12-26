#!/usr/bin/env bash
# Optional rootless Docker acceptance with disposable linked checkouts.
set -euo pipefail
umask 077
launcher=$(realpath "$(dirname "$0")/../bin/.local/scripts/sandbox")
# Optional unpacked Arch packages for a test without a system-wide installation.
networked=false
if [[ ${1:-} == --networked ]]; then
    networked=true
    shift
fi
prefix=${1:-/usr}
[[ $# -le 1 ]] || exit 2
if $networked; then
    [[ -x $prefix/bin/slirp4netns ]] || { echo 'Networked native test requires slirp4netns' >&2; exit 1; }
    python3 -ISB - <<'PY'
import os, sys
from pathlib import Path
try:
    os.close(os.open('/dev/net/tun', os.O_RDWR | os.O_CLOEXEC))
except OSError as exc:
    kernel = os.uname().release
    hint = '' if (Path('/usr/lib/modules') / kernel).is_dir() else ' No matching module tree; check for a pending kernel reboot.'
    sys.exit(f'Networked native test requires working /dev/net/tun: {exc.strerror} ({kernel}).{hint}')
PY
    echo 'Opt-in Networked engine: public Docker Hub and npm probes.' >&2
fi
[[ $EUID != 0 && $prefix == /* && -x $prefix/bin/rootlesskit ]]
busybox=$prefix/bin/busybox
[[ -x $busybox && $(file -L "$busybox") == *'statically linked'* ]]
compose=$(realpath "$(dirname "$0")/docker-compose.yml")
engine=$(realpath "$(dirname "$0")/native_engine.py")
work=$(mktemp -d /tmp/docker.XXXXXXXX)
checkouts=$(mktemp -d "$HOME/docker.XXXXXXXX")
declare -A pids=() networks=() sessions=()
states=()
cleanup() {
    for session in "${sessions[@]}"; do
        systemctl --user stop "sandbox-docker.$session.service" 2>/dev/null || :
    done
    for pid in "${pids[@]}"; do
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    done
    rm -rf -- "$checkouts" "${states[@]}" "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
# Both engines serve linked worktrees of a single disposable repository.
fixture_git() {
    env -i PATH=/usr/bin HOME="$work" GIT_CONFIG_NOSYSTEM=1 git -c core.hooksPath=/dev/null \
        -c user.name=Fixture -c user.email=fixture@example.invalid --git-dir="$checkouts/.bare" "$@"
}
fixture_git init -q --bare
commit=$(fixture_git commit-tree "$(fixture_git mktree </dev/null)" -m fixture)
fixture_git update-ref HEAD "$commit"
cd "$work"
if $networked; then
    # Assemble a test client from installed binaries and public trust anchors.
    mkdir -p client/{bin,etc/ssl/certs}
    cp /usr/bin/curl client/bin/
    ldd /usr/bin/curl | awk '/=> \//{print $3} $1 ~ /^\//{print $1}' >client-libs
    while read -r lib; do cp -L --parents "$lib" client/; done <client-libs
    cp -L /etc/ssl/certs/ca-certificates.crt client/etc/ssl/certs/
fi

start_engine() {
    local mark=$1 checkout=$checkouts/$1 state network=$2 session owner=$$
    [[ $network == none || ( $network == host && $networked == true ) ]] || exit 2
    networks[$mark]=$network
    state=$HOME/.local/state/sandbox/projects/$(printf %s "$checkout" | sha256sum | cut -d' ' -f1)
    [[ ! -e $state && ! -L $state ]]
    states+=("$state")
    fixture_git worktree add -q --detach "$checkout" HEAD
    mkdir -p "$checkout/mocks/wiremock"
    printf '%s\n' "$mark" >"$checkout/mocks/test-data.sql"
    printf '%s\n' "$mark" >"$checkout/mocks/wiremock/current"
    printf 'private\n' >"$checkout/outside"
    ln -s current "$checkout/mocks/wiremock/alias"
    ln -s "$checkout/outside" "$checkout/mocks/wiremock/escape"
    ln -s ../../.git "$checkout/mocks/wiremock/git-head"
    # A disposable owner lets us test abrupt exit independently of the harness.
    if [[ $mark == alpha ]]; then
        sleep 240 &
        owner=$!
        pids[owner]=$owner
    fi
    session=$(python3 -ISB -c 'import secrets; print(secrets.token_hex(16))')
    sessions[$mark]=$session
    local started=$EPOCHREALTIME
    if ! python3 -ISB "$engine" "$session" "$owner" "$checkout" "$network" "$prefix"; then
        if [[ -f $mark-slirp.log ]]; then tail -n 6 "$mark-slirp.log" >&2; fi
        head -n 8 "$mark.log" | cut -c1-300 >&2
        exit 1
    fi
    LC_ALL=C awk -v mark="$mark" -v start="$started" -v end="$EPOCHREALTIME" \
        'BEGIN {printf "%s engine ready in %.2fs\n", mark, end-start}'
    # Check the service cgroup before attaching clients. The engine's
    # memory-backed Docker storage is charged to this service, not the pane.
    local scope quota period cpus memory tasks
    read -r cpus memory tasks < <(python3 -ISB -c '
import runpy, sys
limits = runpy.run_path(sys.argv[1])
print(limits["ENGINE_CPUS"], limits["ENGINE_MEMORY_GIB"] << 30, limits["ENGINE_TASKS"])
' "${engine%/*}/../bin/.local/lib/sandbox/docker_session.py")
    scope=$(<"$mark.scope")
    read -r quota period <"$scope/cpu.max"
    [[ $quota =~ ^[0-9]+$ && $quota -eq $((cpus * period)) ]]
    [[ $(<"$scope/memory.max") == "$memory" && $(<"$scope/pids.max") == "$tasks" ]]
    "$launcher" --repo "$checkout" test ! -e /run/agent/docker.sock
    "$launcher" --repo "$checkout" --workspace test ! -e /run/agent/docker.sock
    cp "$busybox" "$checkout/"
    cp "$compose" "$checkout/compose.yaml"
    printf 'FROM scratch\nCOPY busybox /busybox\n' >"$checkout/Dockerfile"
}

workspace() {
    "$launcher" --repo "$checkouts/$1" --network "${networks[$1]}" --workspace \
        --docker-session "${sessions[$1]}" timeout 75 env MARK="$1" bash -seuo pipefail -- "${@:2}"
}

# Compare socket inodes rather than connecting to any pre-existing services.
published_listeners() {
    awk '$4 == "0A" && $2 ~ /:(0BB8|0BC3)$/ {print $10}' /proc/net/tcp /proc/net/tcp6 | sort -u
}
published_listeners >before
for mark in alpha beta; do
    start_engine "$mark" none
    workspace "$mark" <<'TEST'
[[ $ZIPLINE_SANDBOX_NETWORK == none && -S /run/agent/docker.sock && ! -e /var/run/docker.sock ]]
docker version --format 'Sandbox Docker {{.Server.Version}}'
docker info --format '{{json .SecurityOptions}}' | jq -e 'any(contains("rootless"))'
# The reserved .invalid registry must fail in the engine, not hang or fall back.
status=0
timeout 15 docker pull registry.invalid/fixture:cold >pull.log 2>&1 || status=$?
[[ $status == 1 ]] && grep -Eq 'network is unreachable|no such host|connection refused|network unreachable' pull.log || {
    cat pull.log >&2
    exit 1
}
rm pull.log
printf '.git\nmocks\noutside\n' >.dockerignore
docker compose build db
timeout -k 2 10 docker run --rm --pull never --network none --user 1001:1001 local/probe:offline /busybox id -u </dev/null | grep -x 1001
docker compose up -d --pull never --wait --wait-timeout 25 app
docker compose logs --no-color app | grep serving
docker compose exec -T --interactive=false mock /busybox sh -ec '
    test "$(/busybox cat /input/alias)" = "$MARK"
    test -L /input/escape && test ! -e /input/escape || exit 1
    test -L /input/git-head && test ! -e /input/git-head || exit 1
    if (echo changed >/input/current) 2>/dev/null; then exit 1; fi
    if (echo changed >/input/added) 2>/dev/null; then exit 1; fi
    if /busybox rm /input/alias 2>/dev/null; then exit 1; fi
    echo read-only
' </dev/null | grep -x read-only
# Even the strongest container grant in this disposable rootless engine
# must not upgrade the host's read-only input. Never use the workstation API.
[[ $DOCKER_HOST == unix:///run/agent/docker.sock && ! -e /var/run/docker.sock ]]
status=0
docker run --privileged --rm --pull never --network none local/probe:offline /busybox true \
    </dev/null >privileged.log 2>&1 || status=$?
[[ $status == 125 ]] && grep -q 'error mounting "sysfs".*operation not permitted' privileged.log || {
    echo "Unexpected privileged startup result ($status)" >&2
    tail -n 4 privileged.log >&2
    exit 1
}
echo 'Privileged startup refused: writable sysfs unavailable.'
docker run --cap-add SYS_ADMIN --rm --pull never --network none \
    --mount "type=bind,src=$PWD/mocks,dst=/input" -e MARK local/probe:offline /busybox sh -ec '
    caps=$(/busybox grep ^CapEff: /proc/self/status | /busybox cut -f2)
    test "$((0x$caps & 0x200000))" -ne 0
    test "$(/busybox cat /input/wiremock/current)" = "$MARK"
    if (echo changed >/input/wiremock/current) 2>/dev/null; then exit 1; fi
    if (echo changed >/input/wiremock/added) 2>/dev/null; then exit 1; fi
    if /busybox rm /input/wiremock/alias 2>/dev/null; then exit 1; fi
    echo admin-input-read-only
' </dev/null | grep -x admin-input-read-only
# Bind sources are resolved by the engine daemon. Even a request for the
# checkout parent must see only the synthetic engine tree, not host metadata.
docker run --rm --pull never --network none --mount "type=bind,src=$PWD,dst=/tree" \
    -e MARK local/probe:offline /busybox sh -ec '
    test "$(/busybox cat /tree/mocks/test-data.sql)" = "$MARK"
    test ! -e /tree/.git
    test ! -e /tree/outside
    test ! -e /tree/compose.yaml
    test ! -e /tree/mocks/wiremock/git-head
' </dev/null
TEST
    input=$checkouts/$mark/mocks/wiremock
    [[ $(<"$input/current") == "$mark" && ! -e $input/added && -L $input/alias ]]
    # An editor-style atomic save replaces the inode in an already bound directory.
    printf '%s-edited\n' "$mark" >"$input/new"
    mv "$input/new" "$input/current"
done

published_listeners >after
comm -13 before after >unexpected
[[ ! -s unexpected ]] || { echo 'Unexpected host listener on 3000 or 3011' >&2; exit 1; }
# A real host listener with a positive control. A connection after the
# self-check is unexpected, even if a client reports failure afterwards.
python3 -ISB - <<'PY' >port &
import socket
with socket.socket() as listener:
    listener.bind(('127.0.0.1', 0))
    listener.listen()
    listener.settimeout(120)
    with socket.create_connection(listener.getsockname(), timeout=2):
        listener.accept()[0].close()
    print(listener.getsockname()[1], flush=True)
    listener.accept()[0].close()
    raise SystemExit('unexpected connection to host canary')
PY
pids[canary]=$!
for ((i=0; i<50; i++)); do [[ -s port ]] && break; sleep .1; done
read -r canary_port <port

# Both stacks must be live while checking service discovery and isolation.
for mark in alpha beta; do
    other=alpha
    if [[ $mark == alpha ]]; then other=beta; fi
    if "$launcher" --repo "$checkouts/$other" --workspace --docker-session "${sessions[$mark]}" true 2>wrong.log; then exit 1; fi
    grep -q 'Docker session unavailable' wrong.log
    workspace "$mark" "$other" "$canary_port" <<'TEST'
docker compose exec -T --interactive=false mock /busybox cat /input/alias </dev/null | grep -x "$MARK-edited"
# The other checkout exists on the host but not inside this engine.
if docker run --rm --pull never --network none \
    --mount "type=bind,src=${PWD%/*}/$1/mocks,dst=/other" local/probe:offline /busybox true \
    </dev/null >bind.log 2>&1; then exit 1; fi
grep -q 'bind source path does not exist' bind.log
docker compose run --rm --no-deps -T integration </dev/null
status=0
docker compose run --rm --no-deps -T -e MARK="$1" integration </dev/null || status=$?
echo "Wrong marker exit: $status"
[[ $status == 37 ]]
docker compose exec -T --interactive=false -e OTHER="$1" -e PORT="$2" app /busybox sh -ec '
    test ! -e /var/run/docker.sock
    test ! -e /dev/kvm
    test "$(/busybox wget -qO- http://app-$MARK:8080/)" = "$MARK"
    /busybox nc -zw 2 db 8080
    if /busybox nc -zw 2 "app-$OTHER" 8080; then exit 1; fi
    if /busybox nc -zw 2 10.0.2.15 2375; then exit 1; fi
    if /busybox nc -zw 2 10.0.2.2 "$PORT"; then exit 1; fi
    if /busybox nc -zw 2 192.0.2.1 80; then exit 1; fi
    echo isolated
' </dev/null | grep -x isolated
# Even host networking refers to the isolated engine, not the workstation.
docker run --rm --pull never --network host -e PORT="$2" local/probe:offline /busybox sh -ec '
    test ! -e /sys/class/net/eth0
    /busybox nc -zw 2 127.0.0.1 3000
    /busybox nc -zw 2 127.0.0.1 3011
    if /busybox nc -zw 2 127.0.0.1 "$PORT"; then exit 1; fi
    if /busybox nc -zw 2 10.0.2.2 "$PORT"; then exit 1; fi
    for address in 10.0.2.15 10.0.2.2 192.0.2.1; do
        if /busybox ip route get "$address"; then exit 1; fi
    done
    echo unroutable
' </dev/null | grep -x unroutable
touch checked
TEST
    [[ -f $checkouts/$mark/checked ]]
    kill -0 "${pids[canary]}"
done
assert_revoked() {
    local mark=$1 scope i
    scope=$(<"$mark.scope")
    for ((i=0; i<80; i++)); do [[ ! -d $scope ]] && break; sleep .1; done
    [[ ! -d $scope && ! -e /run/user/$EUID/sandbox-docker.${sessions[$mark]} ]] || {
        echo "$mark service or endpoint survived teardown" >&2
        exit 1
    }
    if workspace "$mark" </dev/null 2>stale.log; then exit 1; fi
    grep -q 'Docker session unavailable' stale.log
    unset 'sessions[$mark]'
}
for mark in alpha beta; do
    workspace "$mark" <<'TEST'
docker compose down --timeout 1 --volumes
containers=$(docker ps -aq)
[[ -z $containers ]]
touch teardown-passed
TEST
    [[ -f $checkouts/$mark/teardown-passed ]]
    scope=$(<"$mark.scope")
    printf '%s service peak: %s MiB, %s tasks\n' "$mark" "$(( $(<"$scope/memory.peak") >> 20 ))" "$(<"$scope/pids.peak")"
    if [[ $mark == alpha ]]; then
        kill -KILL "${pids[owner]}"
        wait "${pids[owner]}" 2>/dev/null || :
        unset 'pids[owner]'
    else
        systemctl --user stop "sandbox-docker.${sessions[$mark]}.service"
    fi
    assert_revoked "$mark"
done
if $networked; then
    start_engine online host
    cp -R client "$checkouts/online/client"
    workspace online "$canary_port" <<'TEST'
[[ $ZIPLINE_SANDBOX_NETWORK == host && -S /run/agent/docker.sock && ! -e /var/run/docker.sock ]]
# Pull only: do not execute code from the downloaded image.
docker pull docker.io/library/hello-world:latest
cd client
cat >Dockerfile <<'BUILD'
FROM scratch
COPY . /
RUN ["/bin/curl", "-qfsS", "--max-time", "12", "--cacert", "/etc/ssl/certs/ca-certificates.crt", "-o", "/metadata", "https://registry.npmjs.org/is-number/7.0.0"]
BUILD
docker build --no-cache --progress plain -t local/egress:test .
docker run --rm --pull never local/egress:test /bin/curl -qfsS --max-time 12 \
    --cacert /etc/ssl/certs/ca-certificates.crt https://registry.npmjs.org/is-number/7.0.0 \
    </dev/null | jq -e '.name == "is-number" and .version == "7.0.0"'
# Check the live host canary from the engine workload namespace.
tar cf - -C .. busybox | docker import - local/check:test
docker run --rm --pull never --network host -e PORT="$1" local/check:test /busybox sh -ec '
    test ! -e /sys/class/net/eth0
    for addr in 127.0.0.1 10.0.2.2 10.0.3.2; do
        if /busybox nc -zw 2 "$addr" "$PORT"; then exit 1; fi
    done
    if /busybox nc -zw 2 10.0.2.15 2375; then exit 1; fi
' </dev/null
touch passed
TEST
    [[ -f $checkouts/online/client/passed ]]
    kill -0 "${pids[canary]}"
    echo 'Networked engine pull, BuildKit RUN and container HTTPS passed.'
    # Target only the exact binary inside this disposable service. The
    # pidfd pins its identity even if the helper exits during the test.
    python3 -ISB - "$(<online.scope)" "${sessions[online]}" "$prefix/bin/slirp4netns" "${engine%/*}" <<'PY'
import signal, sys
from pathlib import Path
sys.path.insert(0, sys.argv[4])
from native_engine import service_process
scope = Path(sys.argv[1])
assert scope.name == f'sandbox-docker.{sys.argv[2]}.service'
signal.pidfd_send_signal(service_process(scope, sys.argv[3]), signal.SIGKILL)
PY
    expired=${sessions[online]}
    assert_revoked online
    echo 'Network helper failure revoked the native session.'
    # Reuse the checkout, never the service ID, after a crash. Use a new
    # worker directory for this launch's logs and cgroup record.
    mkdir recovery
    sessions[online]=$(python3 -ISB -c 'import secrets; print(secrets.token_hex(16))')
    (cd recovery && python3 -ISB "$engine" "${sessions[online]}" "$$" \
        "$checkouts/online" host "$prefix")
    if "$launcher" --repo "$checkouts/online" --workspace --network host \
        --docker-session "$expired" true 2>expired.log; then exit 1; fi
    grep -q 'Docker session unavailable' expired.log
    workspace online <<'TEST'
docker info --format '{{json .SecurityOptions}}' | jq -e 'any(contains("rootless"))'
if docker image inspect local/egress:test >/dev/null 2>&1; then exit 1; fi
docker pull docker.io/library/hello-world:latest
TEST
    systemctl --user stop "sandbox-docker.${sessions[online]}.service"
    (cd recovery && assert_revoked online)
    unset 'sessions[online]'
    echo 'Fresh Networked session passed; expired access stayed revoked.'
fi
echo 'Disposable rootless Docker checks passed.'
