#!/usr/bin/bash
# Exercise the documented installation layout without using the live Stow tree.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
home=$fixture/second-user
mkdir -p "$home/.dotfiles"
# Include newly added VM modules in local rehearsals, but not private profiles.
git ls-files -z --cached --others --exclude-standard -- bin/.local/lib/zipline >"$fixture/modules"
git ls-files -z -- install stowdirs arch/sandbox.packages bin nvim pi pi-broker tmux zsh personal |
    sort -zu - "$fixture/modules" |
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
    "$installer" --list-packages >packages
    grep -Fxq qemu-system-x86 packages
    printf '%s\n' '--noconfirm' >>"$home/.dotfiles/arch/sandbox.packages"
    if "$installer" --list-packages 2>error; then exit 1; fi
    grep -q 'invalid package' error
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
            .local/lib/zipline/{vm.sh,vm.mts,storage/inventory.mts,shared/process.mts,host/check-checkout.sh,vm-paths.sh,vm-usage.mts,guest/install-software,runtime.json} \
            .local/lib/pi-broker/{main.mjs,extension.ts} .tmux.conf .zshrc .p10k.zsh .config/personal/alias \
            .config/nvim/lua/tom/init.lua .pi/agent/extensions/{zipline.ts,mentor/index.ts}; do
            [[ -L $home/$file && -f $home/$file ]]
        done
    done
    [[ $home/.p10k.zsh -ef $home/.dotfiles/zsh/.p10k.zsh ]]
    # Minimal shell works without a restored Oh My Zsh tree or prompt engine.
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
