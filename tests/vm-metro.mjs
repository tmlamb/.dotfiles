// Exercise the Android client protocol without evaluating any guest JS on the host.
import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';

const [, , port, ready] = process.argv;
const origin = `http://127.0.0.1:${port}`;
const timeout = setTimeout(() => { throw new Error('Metro update timed out'); }, 90000);
const manifest = await fetch(origin, {
  redirect: 'error', headers: { Accept: 'application/expo+json', 'expo-platform': 'android' },
});
assert.equal(manifest.status, 200);
const { launchAsset, extra } = await manifest.json();
const bundle = new URL(launchAsset.url);
assert.ok([origin, `http://localhost:${port}`].includes(bundle.origin), bundle.origin);
assert.equal(bundle.searchParams.get('platform'), 'android');
assert.equal(extra.expoClient.slug, 'zipline');
// Pin the destination even if the manifest advertises localhost (IPv6 on some hosts).
const response = await fetch(origin + bundle.pathname + bundle.search, { redirect: 'error' });
assert.equal(response.status, 200);
assert.ok((await response.text()).includes('zipline-before'));
console.log('Android bundle loaded');
const socket = new WebSocket(`ws://127.0.0.1:${port}/hot`);
socket.onopen = () => socket.send(JSON.stringify({ type: 'register-entrypoints', entryPoints: [bundle.href] }));
let registered = false;
socket.onmessage = ({ data }) => {
  const message = JSON.parse(data);
  console.log(message.type);
  if (message.type === 'error') throw new Error(data.slice(0, 500));
  if (message.type === 'bundle-registered' && !registered) {
    registered = true;
    writeFileSync(ready, 'ready');
  }
  if (registered && message.type === 'update' && data.includes('zipline-after')) {
    clearTimeout(timeout);
    socket.close();
  }
};
socket.onerror = () => { throw new Error('Metro WebSocket failed'); };
