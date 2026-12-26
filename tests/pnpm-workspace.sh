#!/usr/bin/bash
# Fed to Bash inside a disposable Restricted workspace by tests/sandbox.sh.
set -euo pipefail
version=$1
mkdir "pnpm-$version"
cd "pnpm-$version"
printf '{"name":"fixture","private":true,"packageManager":"pnpm@%s","dependencies":{"payload":"file:payload.tgz"},"scripts":{"postinstall":"node check.cjs"}}\n' "$version" >package.json
printf 'packages:\n  - packages/*\n' >pnpm-workspace.yaml
mkdir -p packages/{app,lib} package
printf '%s\n' '{"name":"@fixture/app","version":"1.0.0","dependencies":{"@fixture/lib":"workspace:*"}}' >packages/app/package.json
printf '%s\n' '{"name":"@fixture/lib","version":"1.0.0"}' >packages/lib/package.json
printf '%s\n' 'module.exports = "linked";' >packages/lib/index.js
printf '%s\n' '{"name":"payload","version":"1.0.0"}' >package/package.json
printf '%s\n' 'module.exports = "packed";' >package/index.js
tar -czf payload.tgz package
rm -r package
cat >check.cjs <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
assert.equal(process.env.HOME, '/home/agent');
assert.equal(process.env.ZIPLINE_SANDBOX_NETWORK, 'none');
assert.equal(process.env.SANDBOX_SECRET, undefined);
for (const path of ['../../private', '/run/agent/pi-broker.sock', '/run/user', '/opt/pi']) {
    assert.equal(fs.existsSync(path), false);
}
assert.notEqual(fs.readlinkSync('/proc/self/ns/net'), fs.readFileSync('../host-net', 'utf8').trim());
assert.equal(require('payload'), 'packed');
assert.equal(require('node:module').createRequire(process.cwd() + '/packages/app/package.json')('@fixture/lib'), 'linked');
fs.writeFileSync('lifecycle-ok', 'ok');
JS
[[ ! -w /opt/corepack/v1/pnpm/$version && $(pnpm --version) == "$version" ]]
store=$(pnpm store path)
case $store in /home/agent/*|/var/cache/agent/*) ;; *) exit 1 ;; esac
pnpm install --offline --lockfile-only --ignore-scripts
[[ ! -e lifecycle-ok ]]
cp pnpm-lock.yaml original.lock
pnpm install --offline --frozen-lockfile
[[ -f lifecycle-ok && -d $store ]]
touch "$store/fixture-$version"
printf '%s\n' "$store/fixture-$version" >store-marker
cmp original.lock pnpm-lock.yaml
# A dependency change must not silently regenerate the lock or run scripts.
rm lifecycle-ok
printf '%s\n' '{"name":"@fixture/app","version":"1.0.0","dependencies":{}}' >packages/app/package.json
if pnpm install --offline --frozen-lockfile >failed-install 2>&1; then exit 1; fi
grep -Fq 'ERR_PNPM_OUTDATED_LOCKFILE' failed-install
[[ ! -e lifecycle-ok ]]
cmp original.lock pnpm-lock.yaml
