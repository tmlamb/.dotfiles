import { networkInterfaces } from 'node:os';
import { BlockList } from 'node:net';

// Only offer directly connected private IPv4 subnets. No wildcard binds,
// routed clients, public addresses, or caller-supplied subnet masks.
function networks() {
  const choices = [];
  for (const [name, addresses] of Object.entries(networkInterfaces())) {
    for (const { family, internal, address, cidr } of addresses) {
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

// Gondolin 0.15 caches VM.enableIngress() even after close, and the guest
// can edit /etc/gondolin/listeners. Use its exported gateway per port with
// a fixed host-owned route. Keep both version-specific server handles here.
export function workspaceIngress(vm, IngressGateway) {
  const active = new Map();
  const pending = new Set();
  let stopped = false;

  async function change(value, action) {
    const port = Number(value);
    if (stopped || !Number.isInteger(port) || port < 1024 || port > 65535 || String(port) !== value || pending.has(port)) {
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
      if (typeof vm.server?.openIngressStream !== 'function') throw new Error('Unsupported Gondolin ingress API');
      const address = lan?.address ?? '127.0.0.1';
      const clients = new BlockList();
      clients.addSubnet(address, lan?.prefix ?? 8);
      const current = () => !lan || networks().some(item => item.action === action);
      const route = { prefix: '/', port, stripPrefix: false };
      const gateway = new IngressGateway(vm.server, { getRoutes: () => [route] });
      const hosts = new Set([`${address}:${port}`]);
      if (!lan) hosts.add(`localhost:${port}`);
      const access = await gateway.listen({
        listenHost: address, listenPort: port, allowWebSockets: true,
        // Cold Metro bundles can take much longer than the two-second default.
        upstreamHeaderTimeoutMs: 60_000,
        hooks: { isAllowed({ headers, clientIp }) {
          // Preserve the validated Host: Expo derives bundle and HMR URLs from it.
          return clients.check(clientIp) && hosts.has(headers.host) && headers['sec-fetch-site'] !== 'cross-site' &&
            (headers.origin === undefined || headers.origin === `http://${headers.host}`);
        } },
      });
      if (stopped || !gateway.server?.on || !current()) {
        await access.close();
        throw new Error('VM ingress unavailable');
      }
      // server.close() alone leaves upgraded WebSockets and streams alive.
      const sockets = new Set();
      gateway.server.on('connection', socket => {
        if (!clients.check(socket.remoteAddress) || !current()) return socket.destroy();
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
        clearInterval(monitor);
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
