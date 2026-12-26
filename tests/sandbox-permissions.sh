#!/usr/bin/bash
# Shell and downloader rows; the real Pi and editor tests exercise the other rows.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
fixture=$(mktemp -d "$HOME/permissions.XXXXXXXX")
tree=$fixture/checkout
state=$HOME/.local/state/sandbox/projects/$(printf %s "$tree" | sha256sum | cut -d' ' -f1)
[[ ! -e $state && ! -L $state ]]
states=("$state")
trap 'rm -rf -- "$fixture" "${states[@]}"' EXIT
git init -q "$tree"
python3 -ISB tests/permission-matrix.py "$tree"
touch "$fixture/matrix-private"
exec 9<"$fixture/matrix-private" 42<"$fixture/matrix-private"
# Negative control: without the launcher the very first probe must notice
# inherited descriptors before checking the namespaces or mount table.
if python3 -ISB "$tree/matrix.py" shell 2>"$fixture/fd-error"; then exit 1; fi
grep -q 'unexpected descriptor' "$fixture/fd-error"
export MATRIX_SECRET=canary SSH_AUTH_SOCK=$fixture/matrix-private NPM_TOKEN=canary
export DBUS_SESSION_BUS_ADDRESS=canary OPENAI_API_KEY=canary AWS_SECRET_ACCESS_KEY=canary
launcher=bin/.local/scripts/sandbox
for role in shell networked; do
    mode=none
    if [[ $role == networked ]]; then mode=host; fi
    # First run the interpreter directly as the sandbox payload, then as
    # a child of a real shell. The shell cannot hide a launch-time leak.
    "$launcher" --repo "$tree" --workspace --network "$mode" python3 -ISB matrix.py "$role"
    "$launcher" --repo "$tree" --workspace --network "$mode" zsh -c 'python3 -ISB matrix.py "$1" || exit 1; :' zsh "$role"
    [[ -f $tree/matrix-$role && -f $state/workspace/home/matrix-$role && -f $state/workspace/cache/matrix-$role ]]
done
# A context exposes the two metadata files, not the context directory, and
# grants exactly the two members, not adjacent checkouts or their indexes.
ctx="$fixture/pair"
a="$fixture/first repo/topic"
b="$fixture/second/topic"
mkdir -p "$ctx" "$fixture/unselected"
touch "$ctx/AGENTS.md" "$ctx/private" "$fixture/unselected/private"
for member in "$a" "$b"; do
    root=${member%/*}
    git init -q --bare "$root/.bare"
    git -C "$root/.bare" worktree add -q --orphan -b topic "$member"
    git -C "$root/.bare" worktree add -q --orphan -b sibling "$root/sibling"
    touch "$root/matrix-private"
done
jq -n --arg a "$a" --arg b "$b" '{version:1,type:"context",name:"pair",branch:"topic",
    repos:([$a,$b]|map({repo_root:sub("/topic$";""),worktree_dir:.}))}' >"$ctx/.zipline.json"
python3 -ISB tests/permission-matrix.py "$a"
ctx_state=$HOME/.local/state/sandbox/projects/$(printf 'context\0%s\0%s\0%s\0' "$ctx" "$a" "$b" | sha256sum | cut -d' ' -f1)
[[ ! -e $ctx_state && ! -L $ctx_state ]]
states+=("$ctx_state")
"$launcher" --context "$ctx" --worktree "$b" --worktree "$a" --workspace python3 -ISB "$a/matrix.py" context "$ctx" "$b"
for path in "$a" "$b" "$ctx_state/workspace/home" "$ctx_state/workspace/cache"; do
    [[ -f $path/matrix-context ]]
done
# Append instrumentation to a private copy of the fixed downloader, never to
# the live helper. An empty lock exercises the real path without registry I/O.
printf '%s\n' '{"lockfileVersion":3,"packages":{}}' >"$tree/package-lock.json"
mkdir -p "$fixture/bin/"{scripts,lib/sandbox}
cp "$launcher" "$fixture/bin/scripts/"
cp bin/.local/lib/sandbox/{policy.py,toolchains.py,egress.py,npm-prefetch.mjs} "$fixture/bin/lib/sandbox/"
python3 -ISB - "$tree/matrix.py" >>"$fixture/bin/lib/sandbox/npm-prefetch.mjs" <<'PY'
import json, pathlib, sys
probe = json.dumps(pathlib.Path(sys.argv[1]).read_text())
print("\nimport { execFileSync } from 'node:child_process';")
print("execFileSync('/usr/bin/python3', ['-ISB', '-c', " + probe + ", 'prefetch'], {stdio: 'inherit'});")
PY
"$fixture/bin/scripts/sandbox" --repo "$tree" --prefetch-npm
[[ -f $state/workspace/cache/matrix-prefetch && ! -e $state/workspace/home/matrix-prefetch ]]
[[ ! -e $state/home && ! -e $state/agent && ! -e $tree/matrix-prefetch ]]

# Negative control: grant an empty fixture file under an otherwise unremarkable
# name in the disposable policy only. A failed launch is not a passing audit.
python3 -ISB - "$fixture/bin/scripts/sandbox" <<'PY'
from pathlib import Path
import sys
launcher = Path(sys.argv[1])
text = launcher.read_text()
anchor = '--ro-bind /usr /usr'
assert text.count(anchor) == 1
launcher.write_text(text.replace(anchor, anchor + ' --ro-bind "$MATRIX_FILE" /opt/unexpected'))
PY
if MATRIX_FILE=$fixture/matrix-private "$fixture/bin/scripts/sandbox" --repo "$tree" --prefetch-npm >"$fixture/log" 2>&1; then
    echo 'Permission audit accepted an unexpected file mount' >&2
    exit 1
fi
grep -Fq "AssertionError: ('prefetch', 'unexpected read-only mount', '/opt/unexpected')" "$fixture/log"
