import { createServer } from 'node:http';
import { once } from 'node:events';
import type { liveNetwork } from './vm-gondolin.mts';
import type { workspaceIngress } from './vm-ingress.mts';

// A new random socket name per launch prevents stale menus from granting a
// replacement VM access. Only the owning host user can traverse its directory.
export async function listenNetwork(policy: ReturnType<typeof liveNetwork>, path: string,
  ingress: ReturnType<typeof workspaceIngress>, refreshConfig: () => Promise<void>) {
  const server = createServer(async (req, res) => {
    res.setHeader('Content-Type', 'application/json');
    try {
      const url = new URL(req.url ?? '', 'http://localhost');
      if (req.method === 'GET' && url.pathname === '/lan') {
        return res.end(JSON.stringify(ingress.networks()));
      }
      if (req.method === 'POST' && url.pathname === '/profile') {
        try {
          await refreshConfig();
          return res.writeHead(204).end();
        } catch (error) {
          console.warn('Zipline: live configuration refresh failed', error);
          return res.writeHead(500).end();
        }
      }
      if (url.pathname !== '/') return res.writeHead(404).end();
      if (req.method === 'POST') {
        const key = url.searchParams.get('key');
        const action = url.searchParams.get('action');
        if (!key || !action) throw new Error('Missing permission or action');
        if (key.startsWith('port:')) await ingress.change(key.slice(5), action);
        else await policy.change(key, action);
      } else if (req.method !== 'GET') return res.writeHead(405).end();
      res.end(JSON.stringify([...policy.list(), ...ingress.list()]));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'EADDRINUSE') return res.writeHead(409).end('Host port already in use');
      res.writeHead(400).end('Invalid network grant or could not save policy');
    }
  });
  server.listen(path);
  await once(server, 'listening');
  return server;
}
