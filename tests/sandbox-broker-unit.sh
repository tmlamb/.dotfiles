#!/usr/bin/bash
# Run the real unit pair with a synthetic home, fake account and private socket.
set -euo pipefail
# Always exercise the shipped unit before the proposed narrower layout.
if (( $# == 0 )); then
    bash "$0" standard
    bash "$0" private-auth
    exit 0
fi
layout=$1
[[ $layout == standard || $layout == private-auth ]]
umask 077
cd "$(dirname "$0")/.."
units=$XDG_RUNTIME_DIR/systemd/user
mkdir -p "$units"
fixture=$(mktemp -d "$HOME/broker-unit.XXXXXXXX")
name=${fixture##*/}
socket=$XDG_RUNTIME_DIR/$name.sock
cleanup() {
    systemctl --user stop "$name.socket" "$name.service" >/dev/null 2>&1 || true
    systemctl --user reset-failed "$name.service" "$name.socket" >/dev/null 2>&1 || true
    rm -f -- "$units/$name.socket" "$units/$name.service" "$socket"
    rm -rf -- "$fixture"
}
trap cleanup EXIT
agent=$fixture/.pi/agent
sdk=$agent/install/releases/test/node_modules/@earendil-works/pi-coding-agent/dist
mkdir -p "$sdk" "$agent/"{sessions,extensions,npm,skills} "$fixture/.local/"{bin,lib/pi-broker}
ln -s "$HOME/.local/bin/node" "$fixture/.local/bin/node"
for file in main.mjs server.mjs broker.mjs; do
    ln -s "$PWD/pi-broker/.local/lib/pi-broker/$file" "$fixture/.local/lib/pi-broker/$file"
done
printf 'test\n' >"$agent/install/current-version"
account=$agent
if [[ $layout == private-auth ]]; then
    account=$fixture/.local/state/pi-credentials
    mkdir -p "$account"
    ln -s "$account/auth.json" "$agent/auth.json"
fi
printf '{}\n' >"$account/auth.json"
printf '{}\n' >"$agent/settings.json"
touch "$fixture/private" "$agent/sessions/private"
cat >"$sdk/index.js" <<'JS'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import { once } from 'node:events';
const sdk = `${process.env.HOME}/test-pi/node_modules/@earendil-works/pi-coding-agent/dist`;
const { ModelRuntime: RealRuntime } = await import(`${sdk}/index.js`);
const { FileAuthStorageBackend } = await import(`${sdk}/core/auth-storage.js`);
export class ModelRuntime {
    static async create(options) {
        const agent = process.env.PI_CODING_AGENT_DIR;
        assert.equal(process.env.BROKER_TEST_SECRET, undefined);
        assert.equal(process.pid, 1);
        assert.equal(fs.existsSync(`/run/user/${process.getuid()}`), false);
        assert.match(fs.readFileSync('/proc/self/status', 'utf8'), /^CapEff:\s+0+$/m);
        assert.match(fs.readFileSync('/proc/self/status', 'utf8'), /^Seccomp:\s+2$/m);
        assert.match(fs.readFileSync('/proc/self/status', 'utf8'), /^NoNewPrivs:\s+1$/m);
        for (const path of ['private', '.pi/agent/sessions/private', '.pi/agent/extensions', '.pi/agent/npm', '.pi/agent/skills']) {
            assert.throws(() => fs.accessSync(`${process.env.HOME}/${path}`, fs.constants.R_OK));
        }
        for (const path of [process.execPath, process.argv[1], `${agent}/install/current-version`]) {
            fs.accessSync(path, fs.constants.R_OK);
            assert.throws(() => fs.accessSync(path, fs.constants.W_OK));
        }
        const local = net.createServer();
        local.listen('/tmp/forbidden.sock');
        await assert.rejects(once(local, 'listening'), { code: 'EAFNOSUPPORT' });
        // Load the actual managed SDK with no provider secrets or network discovery.
        const runtime = await RealRuntime.create(options);
        await runtime.settleCredentialWrites();
        const auth = `${agent}/auth.json`;
        const resolved = fs.realpathSync(auth);
        if (resolved !== auth) {
            assert.throws(() => fs.writeFileSync(`${agent}/settings.json`, '{}'), { code: 'EROFS' });
            assert.throws(() => fs.mkdirSync(`${agent}/unexpected`), { code: 'EROFS' });
            assert.throws(() => fs.unlinkSync(auth), { code: 'EROFS' });
        }
        const storage = new FileAuthStorageBackend(auth);
        storage.withLock(() => {
            assert.ok(fs.statSync(`${resolved}.lock`).isDirectory());
            return { next: '{}\n' };
        });
        let pending;
        return {
            getAvailableSnapshot: () => [{ provider: 'fixture', id: 'test' }],
            async *streamSimple(_model, _context, { signal }) {
                // Hold the actual SDK lock across the host's contention check.
                const ready = Promise.withResolvers();
                pending = storage.withLockAsync(async () => {
                    ready.resolve();
                    await once(signal, 'abort');
                    return { next: '{ }\n' };
                });
                await Promise.race([ready.promise, pending]);
                yield { type: 'start' };
                await pending;
            },
            async settleCredentialWrites() {
                await pending;
                fs.writeFileSync(`${resolved}.settled`, 'ok');
            },
        };
    }
}
JS
read -r version <"$HOME/.pi/agent/install/current-version"
[[ $version =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]]
source_units=pi-broker/.config/systemd/user
for type in socket service; do
    text=$(<"$source_units/pi-broker.$type")
    if [[ $layout == private-auth && $type == service ]]; then
        # Only the disposable unit changes. Keep all other service restrictions.
        text=${text/BindPaths=%h\/.pi\/agent/BindReadOnlyPaths=%h\/.pi\/agent}
        text+=$'\nBindPaths=%h/.local/state/pi-credentials'
    fi
    text=${text//pi-broker.socket/$name.socket}
    text=${text//pi-broker.sock/$name.sock}
    printf '%s\n' "${text//%h/$fixture}" >"$units/$name.$type"
done
printf '\n[Service]\nEnvironment=BROKER_TEST_SECRET=canary\nBindReadOnlyPaths=%%h/.pi/agent/install/releases/%s:%s/test-pi\n' "$version" "$fixture" >>"$units/$name.service"
systemctl --user start "$name.socket"
[[ -S $socket && -O $socket && $(stat -c %a "$socket") == 600 ]]
client=(curl --disable -fsS --noproxy '*' --max-time 12 --unix-socket "$socket")
for attempt in 1 2; do
    if ! "${client[@]}" http://localhost/models | jq -e '. == [{provider:"fixture",id:"test"}]'; then
        journalctl --user -u "$name.service" -n 16 --no-pager >&2
        exit 1
    fi
    broker_pid=$(systemctl --user show "$name.service" -p MainPID --value)
    IFS= read -r -d '' title <"/proc/$broker_pid/cmdline"
    [[ $title == pi-broker:test ]]
    rm -f "$account/auth.json.settled"
    if [[ $attempt == 1 ]]; then
        "${client[@]}" --no-buffer -H 'Content-Type: application/json' \
            -d '{"provider":"fixture","id":"test","messages":[{"role":"user"}]}' \
            http://localhost/stream >"$fixture/stream" 2>"$fixture/client-error" &
        stream=$!
        for _ in {1..100}; do [[ ! -s $fixture/stream ]] || break; sleep .05; done
        grep -Fxq '{"type":"start"}' "$fixture/stream"
        [[ -d $account/auth.json.lock ]]
        env -i HOME="$fixture" PATH=/usr/bin PI_CODING_AGENT_DIR="$agent" "$HOME/.local/bin/node" --input-type=module - \
            "$HOME/.pi/agent/install/releases/$version/node_modules/@earendil-works/pi-coding-agent/dist/core/auth-storage.js" <<'JS'
import assert from 'node:assert/strict';
const { FileAuthStorageBackend } = await import(process.argv[2]);
const host = new FileAuthStorageBackend(`${process.env.PI_CODING_AGENT_DIR}/auth.json`);
assert.throws(() => host.withLock(() => ({})), { code: 'ELOCKED' });
JS
    fi
    systemctl --user --quiet stop "$name.service"
    [[ -f $account/auth.json.settled && ! -e $account/auth.json.lock && ! -e $agent/auth.json.lock ]]
    if [[ $attempt == 1 ]]; then
        # The interrupted fake turn wrote through the same file seen by the host.
        [[ $(<"$account/auth.json") == '{ }' && $agent/auth.json -ef $account/auth.json ]]
        # Socket closes mid-response; the next request must reactivate the unit.
        if wait "$stream"; then exit 1; else [[ $? == 18 || $? == 56 ]]; fi
    fi
done
systemctl --user stop "$name.socket"
[[ ! -e $socket ]]
