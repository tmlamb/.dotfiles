#!/usr/bin/bash
# Optional Arch feasibility comparison. Only synthetic inputs, never a user
# checkout or host container store. This is not a production sandbox profile.
set -euo pipefail
umask 077
engine=${1:-}
prefix=${2:-/usr}
[[ $engine == podman || $engine == docker ]] || { echo 'usage: native-containers.sh docker|podman [trusted usr prefix]' >&2; exit 2; }
[[ $prefix == /* && -x $prefix/bin/busybox && $EUID != 0 ]]
fixture=$(realpath "$(dirname "$0")/docker-guest-compose.yml")
work=$(mktemp -d /tmp/native-containers.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/mocks/wiremock" "$work/kit"
printf 'native\n' >"$work/mocks/test-data.sql"
printf 'original\n' >"$work/mocks/wiremock/input"
printf 'outside\n' >"$work/private"
ln -s "$work/private" "$work/mocks/wiremock/outside"
printf 'root:x:0:0:root:/root:/bin/sh\n' >"$work/passwd"
printf 'root:x:0:\n' >"$work/group"
# UID 0 here is mapped to the ordinary caller. The subordinate range lets
# images use multiple owners. Never add these capabilities to editor/agent panes.
if [[ $engine == docker ]]; then
    namespace=("$prefix/bin/rootlesskit" --state-dir "$work/kit" --net=none --port-driver=none --)
    # runc hung at INIT for a mapped non-root UID without namespace-local
    # ptrace. Only grant it to this synthetic engine in its private PID/user NS.
    tools=(--cap-add CAP_SYS_PTRACE --ro-bind "$work/kit/api.sock" /run/rootlesskit/api.sock
           --setenv ROOTLESSKIT_STATE_DIR /run/rootlesskit)
else
    namespace=(unshare --map-root-user --map-auto)
    printf '%s\n' '[engine]' 'cgroup_manager="cgroupfs"' 'events_logger="file"' \
        'runtime="crun"' 'helper_binaries_dir=["/opt/tools/lib/podman"]' \
        '[containers]' 'cgroups="disabled"' 'log_driver="k8s-file"' >"$work/containers.conf"
    tools=(--ro-bind "$prefix/share/containers" /usr/share/containers
           --ro-bind "$work/containers.conf" /etc/containers/containers.conf
           --setenv LD_LIBRARY_PATH /opt/tools/lib --setenv STORAGE_DRIVER vfs)
fi
systemd-run --user --scope --quiet --expand-environment=no -p CPUQuota=200% -p MemoryMax=2G -p TasksMax=256 -- \
    timeout 65 "${namespace[@]}" bwrap --unshare-pid --unshare-ipc --unshare-uts --unshare-net \
    --unshare-cgroup --die-with-parent --new-session --clearenv --cap-drop ALL \
    --cap-add CAP_SYS_ADMIN --cap-add CAP_SYS_CHROOT --cap-add CAP_NET_ADMIN --cap-add CAP_NET_RAW \
    --cap-add CAP_SETPCAP --cap-add CAP_CHOWN --cap-add CAP_DAC_OVERRIDE --cap-add CAP_FOWNER \
    --cap-add CAP_FSETID --cap-add CAP_SETGID --cap-add CAP_SETUID --cap-add CAP_KILL \
    --cap-add CAP_MKNOD --cap-add CAP_SETFCAP --cap-add CAP_AUDIT_WRITE --cap-add CAP_NET_BIND_SERVICE \
    --ro-bind /usr/bin /usr/bin --ro-bind /usr/lib /usr/lib --symlink usr/bin /bin \
    --symlink usr/bin /sbin --symlink usr/lib /lib --symlink usr/lib /lib64 \
    --ro-bind "$prefix" /opt/tools --ro-bind /etc/protocols /etc/protocols --ro-bind /etc/services /etc/services \
    --ro-bind "$work/passwd" /etc/passwd --ro-bind "$work/group" /etc/group \
    --tmpfs /tmp --tmpfs /run --tmpfs /var --dir /var/tmp --tmpfs /root --proc /proc --dev /dev \
    --ro-bind /sys /sys --ro-bind "$work/mocks" /project/mocks --ro-bind "$fixture" /project/compose.yml \
    --setenv XDG_RUNTIME_DIR /run --setenv HOME /root --setenv PATH /opt/tools/bin:/usr/bin \
    "${tools[@]}" --chdir /project -- /bin/bash -seuo pipefail -- "$engine" <<'INNER'
[[ $EUID == 0 && ! -e /var/run/docker.sock && ! -e /dev/kvm ]]
awk '$1 == 0 && $2 != 0 && $3 == 1 {mapped=1} $1 == 1 && $3 >= 65536 {range=1} END {exit !(mapped && range)}' /proc/self/uid_map
ip link set lo up
[[ -z $(ip route show default) ]]
: >/etc/resolv.conf
echo '127.0.0.1 localhost' >/etc/hosts
install -m 755 /opt/tools/bin/busybox ./busybox
printf 'FROM scratch\nCOPY busybox /busybox\n' >Dockerfile
printf 'mocks\n' >.dockerignore
export MARK=native DOCKER_HOST=unix:///run/engine.sock
if [[ $1 == docker ]]; then
    printf '{"features":{"containerd-snapshotter":false}}\n' >/etc/daemon.json
    dockerd --rootless --config-file=/etc/daemon.json --host="$DOCKER_HOST" --storage-driver=vfs \
        </dev/null >/tmp/engine.log 2>&1 &
else
    ldconfig -X /opt/tools/lib
    podman system service --time=0 "$DOCKER_HOST" </dev/null >/tmp/engine.log 2>&1 &
fi
pid=$!
trap 'tail -6 /tmp/engine.log >&2' ERR
for i in {1..60}; do
    kill -0 "$pid"
    if docker info </dev/null >/dev/null 2>&1; then break; fi
    sleep .1
done
docker version --format 'Engine {{.Server.Version}}' </dev/null
if [[ $1 == docker ]]; then
    docker info --format '{{json .SecurityOptions}}' </dev/null | jq -e 'any(contains("rootless"))'
    docker compose build db </dev/null
else
    # Distinguish a missing BuildKit image from an inability to build locally.
    if ! docker compose build db </dev/null; then
        echo 'Compose build unavailable; checking native podman build instead.' >&2
        podman build --network none --pull=never -t local/probe:offline . </dev/null
    fi
fi
timeout -k 2 10 docker run --rm --pull never --network none --user 1001:1001 local/probe:offline /busybox id -u </dev/null | grep -x 1001
if ! docker compose up -d --no-build --pull never --wait --wait-timeout 15 app </dev/null; then
    if [[ $1 == podman ]]; then
        podman inspect sandbox-test-db-1 </dev/null | jq '.[0].State.Health'
        echo 'Diagnostic only: running the database health check once.' >&2
        podman healthcheck run sandbox-test-db-1 </dev/null
        podman inspect sandbox-test-db-1 </dev/null | jq '.[0].State.Health'
    fi
    exit 1
fi
docker compose run --rm --no-deps -T integration </dev/null
status=0
docker compose run --rm --no-deps -T -e MARK=wrong integration </dev/null || status=$?
[[ $status == 37 ]]
docker compose exec -T --interactive=false mock /busybox sh -ec '
    test "$(/busybox cat /input/input)" = original
    test ! -e /input/outside
    if (echo changed >/input/input) 2>/dev/null; then exit 1; fi
    if (echo changed >/input/created) 2>/dev/null; then exit 1; fi
' </dev/null
docker run --rm --pull never --network host local/probe:offline /busybox sh -ec '
    test ! -e /dev/kvm
    test ! -e /var/run/docker.sock
    if /busybox ip route get 192.0.2.1; then exit 1; fi
    /busybox nc -zw 2 127.0.0.1 3000
' </dev/null
docker compose down --volumes --timeout 1 </dev/null
containers=$(docker ps -aq </dev/null)
[[ -z $containers ]]
INNER
[[ $(<"$work/mocks/wiremock/input") == original && ! -e $work/mocks/wiremock/created ]]
printf '%s native Compose fixture passed.\n' "$engine"
