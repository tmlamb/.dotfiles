import { validPort } from './shared/config.mts';
import { networkInterfaces } from 'node:os';
import { BlockList, type Socket } from 'node:net';
import { listenIngress, type Guest, type Gateway } from './vm-gondolin.mts';

// Only offer directly connected private IPv4 subnets. No wildcard binds,
// routed clients, public addresses, or caller-supplied subnet masks.
function networks() {
  const choices = [];
  for (const [name, addresses] of Object.entries(networkInterfaces())) {
    for (const { family, internal, address, cidr } of addresses ?? []) {
      if (internal || family !== 'IPv4' || !cidr) continue;
      const prefix = Number(cidr.split('/')[1]);
      const minimum = /^10\./.test(address) ? 8 : /^172\.(1[6-9]|2\d|3[01])\./.test(address) ? 12 :
        /^192\.168\./.test(address) ? 16 : 33;
      if (prefix < minimum || prefix > 30) continue;
      choices.push({ name, address, prefix, action: `lan:${name}:${cidr}` });
    }
  }
  return choices;
}

export function workspaceIngress(vm: Guest, IngressGateway: Gateway) {
  const active = new Map<number, { action: string; address: string; close(): Promise<void> }>();
  const pending = new Set<number>();
  let stopped = false;

  async function change(value: string, action: string) {
    const port = Number(value);
    if (stopped || !validPort(value) || pending.has(port)) {
      throw new Error('Invalid or busy VM port');
    }
    pending.add(port);
    try {
      const previous = active.get(port);
      if (action === 'revoke' && previous) {
        active.delete(port);
        await previous.close();
        return;
      }
      const lan = action === 'session' ? null : networks().find(item => item.action === action);
      if (lan === undefined || previous?.action === action) throw new Error('Invalid port action');
      const address = lan?.address ?? '127.0.0.1';
      const clients = new BlockList();
      clients.addSubnet(address, lan?.prefix ?? 8);
      const current = () => !lan || networks().some(item => item.action === action);
      const hosts = new Set([`${address}:${port}`]);
      if (!lan) hosts.add(`localhost:${port}`);
      const access = await listenIngress(vm, IngressGateway, {
        listenHost: address, listenPort: port, allowWebSockets: true,
        // Cold Metro bundles can take much longer than the two-second default.
        upstreamHeaderTimeoutMs: 60_000,
        hooks: { isAllowed({ headers, clientIp }) {
          // Preserve the validated Host: Expo derives bundle and HMR URLs from it.
          return clients.check(clientIp) && hosts.has(headers.host ?? '') && headers['sec-fetch-site'] !== 'cross-site' &&
            (headers.origin === undefined || headers.origin === `http://${headers.host}`);
        } },
      });
      if (stopped || !current()) {
        await access.close();
        throw new Error('VM ingress unavailable');
      }
      // server.close() alone leaves upgraded WebSockets and streams alive.
      const sockets = new Set<Socket>();
      access.server.on('connection', socket => {
        if (!socket.remoteAddress || !clients.check(socket.remoteAddress) || !current()) return socket.destroy();
        sockets.add(socket);
        socket.once('close', () => sockets.delete(socket));
      });
      const monitor = lan && setInterval(() => {
        if (!current()) {
          active.delete(port);
          void close();
        }
      }, 2000).unref();
      function close() {
        if (monitor) clearInterval(monitor);
        const closing = access.close();
        for (const socket of sockets) socket.destroy();
        return closing;
      }
      // Bind first: a busy address must not break the existing listener.
      active.set(port, { action, address, close });
      await previous?.close();
    } finally {
      pending.delete(port);
    }
  }
  return {
    change, networks,
    list: () => [...active].map(([port, { address }]) => ({ key: `port:${port}`, grant: 'session', address })),
    async close() {
      stopped = true;
      await Promise.all([...active.values()].map(item => item.close()));
      active.clear();
    },
  };
}
