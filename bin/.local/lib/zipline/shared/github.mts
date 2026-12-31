// Host policy shared by Gondolin's smart-HTTP proxy and the Lab's Git client.
// Callers supply a trusted grant, never a guest-selected URL or credential.
export interface GitHubGrant {
  readonly url: string;
  readonly ref: string;
  readonly id: string;
}

export function githubGrant(repo: string, branch: string | null): GitHubGrant {
  if (!/^[\w-]+\/[\w.-]+$/.test(repo) || /^\.+$/.test(repo.split('/')[1]) ||
      !branch || branch.startsWith('-') || branch.endsWith('.') || /[\s\x00-\x1f\x7f~^:?*\[\\]|\.\.|@\{/.test(branch) ||
      branch.split('/').some(part => !part || part.startsWith('.') || part.endsWith('.lock'))) {
    throw new Error('Invalid GitHub workspace grant');
  }
  return { url: `https://github.com/${repo}.git`, ref: `refs/heads/${branch}`, id: `git:${repo}:${branch}` };
}

// Creation uses a zero old OID. Deletion, tags and all other refs are denied.
// An exact old OID is a lease, not proof of ancestry. The Lab checks ancestry
// separately; normal workspaces rely on the upstream repository's rulesets.
export function allowsUpdate(grant: GitHubGrant, ref: string | Buffer, old: string, head: string) {
  const matches = typeof ref === 'string' ? ref === grant.ref : ref.equals(Buffer.from(grant.ref));
  return matches && /^[0-9a-f]{40}$/.test(old) && /^[0-9a-f]{40}$/.test(head) && !/^0+$/.test(head);
}

export function gitAuthorization(token: string) {
  if (!token || /[\s\x00-\x1f\x7f]/.test(token)) throw new Error('Invalid GitHub token');
  return `Basic ${Buffer.from(`x-access-token:${token}`).toString('base64')}`;
}
