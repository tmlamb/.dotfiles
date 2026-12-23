import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { pathToFileURL } from 'node:url';
import { createBrokerServer } from './server.mjs';

if (process.env.LISTEN_PID !== String(process.pid) || process.env.LISTEN_FDS !== '1') {
    throw new Error('Start pi-broker.socket with systemctl --user');
}
// Use the same managed SDK as the client, without installing another Pi.
const install = `${homedir()}/.pi/agent/install`;
const version = (await readFile(`${install}/current-version`, 'utf8')).trim();
if (!/^[\w][\w.+-]*$/.test(version)) throw new Error('Invalid managed Pi release');
const sdk = `${install}/releases/${version}/node_modules/@earendil-works/pi-coding-agent/dist/index.js`;
const { ModelRuntime } = await import(pathToFileURL(sdk));
const runtime = await ModelRuntime.create({ allowModelNetwork: false });
const server = createBrokerServer(runtime);
server.listen({ fd: 3 });
process.once('SIGTERM', async () => {
    server.close();
    server.closeAllConnections();
    await runtime.settleCredentialWrites();
    process.exit(0);
});
