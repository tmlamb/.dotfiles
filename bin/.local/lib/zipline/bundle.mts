import { createHash } from 'node:crypto';
import { createReadStream, readFileSync, renameSync, statSync, writeFileSync } from 'node:fs';

function identity(file: string) {
  const s = statSync(file, { bigint: true });
  return `${s.dev}:${s.ino}:${s.size}:${s.mtimeNs}:${s.ctimeNs}`;
}

// This cache only decides whether to skip installation. Before installing,
// hash the actual bundle again. Old runtimes without the sidecar still work.
export async function bundleDigest(file: string, cached = false): Promise<string> {
  const before = identity(file);
  if (cached) {
    try {
      const entry = JSON.parse(readFileSync(`${file}.digest`, 'utf8'));
      if (entry.identity === before && /^[0-9a-f]{64}$/.test(entry.digest)) return entry.digest;
    } catch { /* Cache miss. */ }
  }
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(file)) hash.update(chunk);
  if (identity(file) !== before) throw new Error('Profile changed during verification');
  return hash.digest('hex');
}

// Only the builder holding build.lock may publish the cache.
if (import.meta.main) {
  const file = process.argv[2];
  const entry = { identity: identity(file), digest: await bundleDigest(file) };
  writeFileSync(`${file}.digest.tmp`, JSON.stringify(entry), { mode: 0o600 });
  renameSync(`${file}.digest.tmp`, `${file}.digest`);
}
