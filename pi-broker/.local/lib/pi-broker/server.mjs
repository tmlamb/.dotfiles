import { once } from 'node:events';
import { createServer } from 'node:http';
import { catalog, frame, inference } from './broker.mjs';

const maxBytes = 32 * 1024 * 1024;

export function createBrokerServer(runtime) {
    const server = createServer({ requestTimeout: 30_000 }, async (req, res) => {
        const controller = new AbortController();
        const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(15 * 60_000)]);
        res.on('close', () => controller.abort());
        res.on('error', () => controller.abort());
        res.setHeader('Cache-Control', 'no-store');
        try {
            if (req.method === 'GET' && req.url === '/models') {
                res.writeHead(200, { 'Content-Type': 'application/json' });
                return res.end(JSON.stringify(catalog(runtime)));
            }
            if (req.method !== 'POST' || req.url !== '/stream') return res.writeHead(404).end();
            if (req.headers['content-type'] !== 'application/json') return res.writeHead(415).end();
            const chunks = [];
            let size = 0;
            for await (const chunk of req.iterator({ destroyOnReturn: false })) {
                size += chunk.length;
                if (size > maxBytes) return res.writeHead(413, { Connection: 'close' }).end();
                chunks.push(chunk);
            }
            let body;
            try { body = JSON.parse(Buffer.concat(chunks).toString()); }
            catch { return res.writeHead(400).end(); }
            if (res.destroyed) return;
            const events = inference(runtime, body, signal);
            if (!events) return res.writeHead(400).end();
            res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
            for await (const event of events) {
                signal.throwIfAborted();
                const line = JSON.stringify(frame(event)) + '\n';
                if (event.type === 'done' || event.type === 'error') return res.end(line);
                if (!res.write(line)) await once(res, 'drain', { signal });
            }
            res.end(); // client reports missing terminal event
        } catch {
            controller.abort();
            if (!res.headersSent) res.writeHead(502);
            res.end();
        }
    });
    server.maxConnections = 16;
    return server;
}
