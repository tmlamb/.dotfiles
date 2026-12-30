import { randomBytes } from 'node:crypto';
import { createServer, connect } from 'node:net';
import { once } from 'node:events';
import { brokerSocket } from './vm-pi.mts';

export async function listenBroker() {
  // An authenticated, per-boot TCP mapping to exactly one Unix endpoint. The
  // secret grants inference only; provider credentials never enter the VM.
  const token = randomBytes(32);
  const broker = createServer(client => {
    client.on('error', () => client.destroy());
    client.setTimeout(5000, () => client.destroy());
    function authenticate() {
      const key = client.read(token.length);
      if (!key) return;
      client.off('readable', authenticate);
      if (!key.equals(token)) return client.destroy();
      client.setTimeout(0);
      const upstream = connect(brokerSocket);
      upstream.on('error', () => client.destroy());
      client.on('close', () => upstream.destroy());
      client.pipe(upstream).pipe(client);
    }
    client.on('readable', authenticate);
  });
  broker.maxConnections = 32;
  broker.listen(0, '127.0.0.1');
  await once(broker, 'listening');
  const address = broker.address();
  if (!address || typeof address === 'string') throw new Error('Broker listener unavailable');
  return { port: address.port, token, close: () => broker.close() };
}
