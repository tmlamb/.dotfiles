# shellcheck shell=bash disable=SC2154
# Sourced by zipline-vm.sh. Only dependency installation needs egress.
registry=https://registry.npmjs.org
grant "$registry"
tmux send-keys -t lab:3 'npm install --no-audit --no-fund --ignore-scripts --fetch-retries=1 >install.log 2>&1 && echo install-""ready || tail install.log' Enter
wait_screen lab:3 install-ready 1800 || { guest 'tail install.log'; exit 1; }
grant "$registry" revoke
port=$(node -e 'const s=require("node:net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
tmux send-keys -t lab:3 "EXPO_OFFLINE=1 EXPO_NO_TELEMETRY=1 ./node_modules/.bin/expo start --go --localhost --port $port" Enter
wait_screen lab:3 'Metro waiting on' 300
# This is the validated Host and forwarding metadata supplied by the LAN
# gateway, with a synthetic IP. Never expose the test app on the real LAN.
lan=192.168.71.1:$port
guest "curl -fsS -H 'Host: $lan' -H 'X-Forwarded-Host: $lan' -H 'X-Forwarded-Proto: http' -H 'Accept: application/expo+json' -H 'expo-platform: android' http://127.0.0.1:$port/" |
    jq -e --arg lan "$lan" '(.launchAsset.url | startswith("http://" + $lan + "/")) and .extra.expoClient.hostUri == $lan'
grant "port:$port"
node tests/vm-metro.mjs "$port" "$fixture/ready" >"$fixture/client.log" 2>&1 &
client=$!
for _ in {1..900}; do
    if [[ -e $fixture/ready ]] || ! kill -0 "$client" 2>/dev/null; then break; fi
    sleep .1
done
if [[ -e $fixture/ready ]]; then
    tmux send-keys -t lab:1 ':edit index.js' Enter ':%s/zipline-before/zipline-after/' Enter ':write' Enter
fi
if ! wait "$client"; then
    tail -20 "$fixture/client.log"
    tmux capture-pane -pt lab:3
    exit 1
fi
grep -q zipline-before "$tree/index.js"
vm_network_request "$nonce" | jq -e 'all(.[]; (.key | startswith("port:")) or (.denied == null and .grant == ""))'
grant "port:$port" revoke
if curl -qfsS --noproxy '*' --max-time 2 "http://127.0.0.1:$port/status" 2>/dev/null; then exit 1; fi
echo 'Offline Expo Android manifest, Metro bundle and WebSocket edit update passed (protocol client, not a device).'
