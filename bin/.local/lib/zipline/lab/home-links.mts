import { readFileSync } from 'node:fs';
import { record, type Source } from '../shared/workspace.mts';

// Only the trusted launcher supplies this policy. Never look for configuration
// in an imported checkout or infer its identity from a local directory name.
export function homeLinks(sources: Source[], config: unknown = JSON.parse(
  readFileSync(new URL('./home-links.json', import.meta.url), 'utf8'),
)) {
  if (!record(config)) throw Error('Invalid Lab home links');
  const mapping = new Map<string, string>();
  for (const [repo, name] of Object.entries(config)) {
    const key = repo.toLowerCase();
    if (!/^[\w-]+\/[\w.-]+$/.test(key) || mapping.has(key) ||
        (name !== '.dotfiles' && name !== 'ansible')) throw Error(`Invalid Lab home link: ${repo}`);
    mapping.set(key, name);
  }
  const links = new Map<string, string>();
  for (const { repo, path } of sources) {
    const name = mapping.get(repo.toLowerCase());
    if (!name) continue;
    if (links.has(name)) throw Error(`Multiple Lab worktrees map to ~/${name}`);
    links.set(name, path);
  }
  return links;
}
