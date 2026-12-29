# shellcheck shell=bash disable=SC2154,SC2034
# Sourced from zipline-vm.sh, on a private tmux server with a fake provider.
port=$(node -e 'const s=require("node:net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
url=http://127.0.0.1:$port
request() { curl -q --noproxy '*' -s --max-time 3 "$@" "$url/"; }
if request; then exit 1; fi
# A busy host port must not take down the controller or install a grant.
node -e 'const s=require("node:net").createServer();s.listen(0,"127.0.0.1",()=>console.log(s.address().port));setTimeout(()=>s.close(),5000)' >"$fixture/busy" &
busy_pid=$!
for _ in {1..50}; do [[ ! -s $fixture/busy ]] || break; sleep .05; done
busy=$(<"$fixture/busy")
[[ $busy =~ ^[0-9]+$ ]]
if grant "port:$busy" 2>"$fixture/busy-error"; then exit 1; fi
grep -q 409 "$fixture/busy-error"
kill "$busy_pid"; wait "$busy_pid" || :
vm_network_request "$nonce" | jq -e 'all(.[]; .key | startswith("port:") | not)' >/dev/null
tmux send-keys -t lab:3 "node dev.mjs $port" Enter
wait_screen lab:3 dev-server-ready
# An unread host session must not displace the current VM. A closer search
# match must, and clearing the query should select the current VM again.
tmux new-session -ds lb /usr/bin/sleep infinity
tmux set-option -p -t lb: @zipline-unread 1
tmux new-window -dt lab:6 -c "$fixture" "$PWD/$zl"
wait_screen lab:6 'lab (current)'
wait_screen lab:6 'ctrl-e: edit access configuration'
# The default fzf layout puts the first match immediately above the prompt.
[[ $(tmux capture-pane -pt lab:6) == *'● lb'*'lab (current)'*'workspace ['* ]]
tmux send-keys -t lab:6 lb
wait_screen lab:6 '🔴 Host'
[[ $(tmux capture-pane -pt lab:6) == *'lab (current)'*'● lb'*'workspace ['* ]]
tmux send-keys -t lab:6 C-u
wait_screen lab:6 'ctrl-e: edit access configuration'
tmux send-keys -t lab:6 C-e
wait_screen lab:6 'Forward dev server'
tmux send-keys -t lab:6 'host loopback'
wait_screen lab:6 '1/'
tmux send-keys -t lab:6 Enter
wait_screen lab:6 'HTTP port'
tmux send-keys -t lab:6 "$port" Enter
wait_screen lab:6 'Forward HTTP and WebSockets'
tmux send-keys -t lab:6 Enter
wait_screen lab:6 "$url"
# Copy exactly the picker URL with the user's vi bindings. This isolated
# server has no attached clients and cannot touch the desktop clipboard.
[[ $(tmux show-options -sv set-clipboard) == external ]]
tmux copy-mode -t lab:6
tmux send-keys -t lab:6 -X search-backward "$url"
tmux send-keys -t lab:6 v
tmux send-keys -t lab:6 -X -N "$((${#url} - 1))" cursor-right
tmux send-keys -t lab:6 y
copied=$(tmux show-buffer)
[[ $copied == "$url" ]]
# Guest OSC 52 must not replace the user's copy. Paste it explicitly into
# guest Neovim, then verify the file via a separate guest process.
tmux send-keys -t lab:2 'printf "\\033]52;c;YmFk\\007"; echo osc-""done' Enter
wait_screen lab:2 osc-done
[[ $(tmux show-buffer) == "$copied" ]]
tmux send-keys -t lab:1 Escape ':enew!' Enter i
tmux paste-buffer -p -t lab:1
# Neovim schedules bracketed paste separately from typed keys.
wait_screen lab:1 "$copied"
tmux send-keys -t lab:1 Escape ':write pasted-url' Enter
wait_screen lab:1 'written'
[[ $(guest 'cat pasted-url') == "$url" && ! -e $tree/pasted-url ]]
request -f | grep -q 'new WebSocket'
[[ $(request -H 'Host: untrusted.invalid' -o /dev/null -w '%{http_code}') == 403 ]]
[[ $(request -H 'Origin: https://untrusted.invalid' -o /dev/null -w '%{http_code}') == 403 ]]
[[ $(ss -Hln4t "sport = :$port" | awk '{print $4}') == "127.0.0.1:$port" ]]
if grant port:80 2>/dev/null || grant "port:$port" always 2>/dev/null; then exit 1; fi
mkdir -p "$fixture/browser/profile"
printf '%s\n' 'user_pref("network.proxy.type", 1);' 'user_pref("network.proxy.http", "127.0.0.1");' \
    'user_pref("network.proxy.http_port", 1);' 'user_pref("network.proxy.ssl", "127.0.0.1");' \
    'user_pref("network.proxy.ssl_port", 1);' 'user_pref("network.proxy.no_proxies_on", "localhost, 127.0.0.1");' \
    'user_pref("browser.shell.checkDefaultBrowser", false);' >"$fixture/browser/profile/user.js"
HOME=$fixture/browser firefox --no-remote --headless --profile "$fixture/browser/profile" "$copied" >"$fixture/firefox.log" 2>&1 &
browser_pid=$!
guest 'timeout 20 sh -c "until grep -qs ready browser-ack; do sleep .1; done"' || { tail "$fixture/firefox.log"; exit 1; }
tmux new-window -dt lab:4 -c "$tree" /usr/bin/bash -p "$lib/sandbox-agent.sh" --pi-window
wait_screen lab:4 fixture
tmux send-keys -t lab:4 'first prompt' Enter
wait_screen lab:4 fixture-reply
guest 'timeout 8 sh -c "until grep -qs from-pi browser-ack; do sleep .1; done"'
[[ ! -e $tree/pi-tool-result ]]
tmux send-keys -t lab:6 "$port"
wait_screen lab:6 '1/'
tmux send-keys -t lab:6 Enter
wait_screen lab:6 'Stop forwarding'
tmux send-keys -t lab:6 Enter
wait_screen lab:6 'Forward dev server'
if request; then exit 1; fi
guest 'timeout 5 sh -c "until grep -qs closed browser-closed; do sleep .1; done"'
grant "port:$port"
request -f | grep -q 'new WebSocket'
vm_network_request "$nonce" | jq -e 'all(.[]; (.key | startswith("port:")) or .grant == "")'
tmux kill-server
stopped "$vmkey"
if request; then exit 1; fi
echo 'Loopback HTTP, Firefox WebSocket reload from Pi, live revoke, reopen and shutdown passed.'
