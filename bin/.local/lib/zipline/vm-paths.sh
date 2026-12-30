#!/usr/bin/bash -p
set -euo pipefail
export PATH=/usr/bin
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
exec env -i HOME="$HOME" PATH=/usr/bin LC_ALL=C "$HOME/.local/bin/node" "$lib/bridge.mts" validate "$@"
