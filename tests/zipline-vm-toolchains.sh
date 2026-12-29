#!/bin/bash
# Invoked from the real Zipline shell inside a disposable offline guest.
set -euo pipefail
run_pair() (
    local dir=$1 version=$2 manager=$3
    mkdir -p "$dir/packages/app"
    cd "$dir"
    if [[ $dir == pitcher ]]; then printf '%s' "$version" >.nvmrc
    else printf 'v%s\r\n' "$version" >.node-version; fi
    printf '{"name":"fixture","private":true,"packageManager":"pnpm@%s","scripts":{"postinstall":"node check.cjs"}}\n' "$manager" >package.json
    printf 'packages:\n  - packages/*\n' >pnpm-workspace.yaml
    echo '{"name":"app","version":"1.0.0","dependencies":{"sibling":"workspace:*"}}' >packages/app/package.json
    mkdir packages/sibling
    echo '{"name":"sibling","version":"1.0.0"}' >packages/sibling/package.json
    echo 'module.exports = 42' >packages/sibling/index.js
    echo 'require("fs").writeFileSync("installed",process.versions.node)' >check.cjs
    cd packages/app
    node -v; npm -v; pnpm -v
    [[ $(node -v) == "v$version" && $(pnpm -v) == "$manager" ]]
    [[ $(npx -v) == "$(npm -v)" ]]
    [[ $(npm -v) == "$(/opt/workspace/node/"$version"/bin/npm -v)" ]]
    cd ../..
    pnpm install --offline --lockfile-only --ignore-scripts
    pnpm install --offline --frozen-lockfile
    [[ $(<installed) == "$version" ]]
    cd packages/app
    node -e 'require("assert").equal(require("sibling"), 42)'
    [[ $(pnpm exec node -v) == "v$version" ]]
)
[[ $(node -v) == "$(/opt/workspace/node/system/node -v)" ]]
[[ $(pnpm --version) == 12.14.0 && ! -e package.json ]]
run_pair pitcher 22.21.1 10.20.0
run_pair modern 24.22.0 12.14.0
cd pitcher/packages/app
printf '24\n' >.node-version
[[ $(node -v) == v24.22.0 ]]
# shellcheck disable=SC2016 # Version files must be interpreted as data.
echo '$(touch unexpected)' >.nvmrc
if node -v 2>pin-error; then exit 1; fi
grep -q 'unsupported Node pin' pin-error
[[ ! -e unexpected ]]
rm .nvmrc .node-version
[[ $(node -v) == v22.21.1 ]]
echo toolchains-ok
