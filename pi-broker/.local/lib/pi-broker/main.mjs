import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { pathToFileURL } from 'node:url';
import { createBrokerServer } from './server.mjs';

if (process.env.LISTEN_PID !== String(process.pid) || process.env.LISTEN_FDS !== '1') {
    throw new Error('Start pi-broker.socket with systemctl --user');
}
// Older systemd versions can ignore an unknown PrivatePIDs= directive.
// Refuse to load the account if we are not the private namespace's init.
if (process.pid !== 1) throw new Error('Pi broker requires systemd PrivatePIDs=yes');
// Use the same managed SDK as the client, without installing another Pi.
const install = `${homedir()}/.pi/agent/install`;
const version = (await readFile(`${install}/current-version`, 'utf8')).trim();
if (!/^[\w][\w.+-]*$/.test(version)) throw new Error('Invalid managed Pi release');
const sdk = `${install}/releases/${version}/node_modules/@earendil-works/pi-coding-agent/dist/index.js`;
const { ModelRuntime } = await import(pathToFileURL(sdk));
const runtime = await ModelRuntime.create({ allowModelNetwork: false });
const server = createBrokerServer(runtime);
server.listen({ fd: 3 }, () => {
    // Expose the loaded SDK to host diagnostics without activating the socket.
    process.title = `pi-broker:${version}`;
});
process.once('SIGTERM', async () => {
    server.close();
    server.closeAllConnections();
    await runtime.settleCredentialWrites();
    process.exit(0);
});
