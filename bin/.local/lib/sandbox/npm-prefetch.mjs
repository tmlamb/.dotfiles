// Executed by a separate, fixed-command sandbox. No npm configs, package
// scripts, checkout mount, redirects, credentials or arbitrary registry URLs.
import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { pipeline } from 'node:stream/promises';
import { pathToFileURL } from 'node:url';

export async function prefetch(lock, cache, dir, request = fetch) {
    if (![2, 3].includes(lock.lockfileVersion) || !lock.packages) {
        throw new Error('expected npm package-lock.json v2 or v3');
    }
    const downloads = new Map();
    for (const [name, entry] of Object.entries(lock.packages)) {
        if (!name || entry.link || entry.inBundle || !name.includes('node_modules/')) continue;
        if (typeof entry.resolved !== 'string' ||
            !/^https:\/\/registry\.npmjs\.org\/(?:@[\w.-]+\/)?[\w.-]+\/-\/[\w.+-]+\.tgz$/.test(entry.resolved) ||
            typeof entry.integrity !== 'string' || !/^sha512-[a-zA-Z0-9+/]{86}==$/.test(entry.integrity)) {
            throw new Error('only public registry.npmjs.org tarballs with SHA-512 integrity are supported');
        }
        downloads.set(entry.integrity, entry.resolved);
    }
    const entries = downloads.entries();
    async function worker() {
        for (const [integrity, url] of entries) {
            if (await cache.get.hasContent(dir, integrity)) continue;
            const response = await request(url, { redirect: 'error', signal: AbortSignal.timeout(60000) });
            if (!response.ok) throw new Error(`npm registry returned HTTP ${response.status}`);
            await pipeline(response.body, cache.put.stream(dir, url, { integrity }));
        }
    }
    await Promise.all(Array.from({ length: 4 }, worker));
    return downloads.size;
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
    try {
        const cache = createRequire('/opt/node/lib/node_modules/npm/package.json')('cacache');
        const lock = JSON.parse(await readFile('/opt/package-lock.json', 'utf8'));
        const count = await prefetch(lock, cache, '/var/cache/agent/npm/_cacache');
        console.log(`Cached ${count} packages. Run npm ci --offline in the workspace.`);
    } catch (error) {
        console.error('npm prefetch:', error.message);
        process.exitCode = 1;
    }
}
