import { parseArgs } from 'node:util';
import { isAbsolute, join, basename, dirname } from 'node:path';
import { parseScope, parseSources, workspaceKey, type Scope, type Source } from './shared/workspace.mts';
import { validPort } from './shared/config.mts';
import config from './runtime.json' with { type: 'json' };

export interface WorkspaceRequest {
  kind: 'workspace'; disk: string; socket: string; session: string;
  rawScope: string; scope: Scope; sources: Source[]; forward?: string;
}
export type Request = WorkspaceRequest | { kind: 'base' | 'profile' | 'recovery' | 'audit'; disk: string }
  | { kind: 'prepare'; disk: string; archive: string };

export const generation = config.image.generation;
export const runtime = join(process.env.HOME!, '.local/state/sandbox', `gondolin-${config.gondolin.version}`);
export const baseImage = `${runtime}/dev-v${generation}.ext4`;

export function parseRequest([kind, ...args]: string[]): Request {
  const options = ['disk'];
  if (kind === 'prepare') options.push('archive');
  if (kind === 'workspace') options.push('socket', 'session', 'scope', 'sources', 'forward');
  const { values } = parseArgs({ args, options: kind === 'base' ? {} :
    Object.fromEntries(options.map(name => [name, { type: 'string' as const }])) });
  if (kind === 'base') return { kind, disk: baseImage };
  const { disk, socket, session, scope: rawScope, sources, forward, archive } = values;
  if (typeof disk !== 'string' || !isAbsolute(disk)) throw new Error('Missing VM disk');
  if (kind === 'profile' || kind === 'recovery' || kind === 'audit') return { kind, disk };
  if (kind === 'prepare' && typeof archive === 'string' && isAbsolute(archive)) return { kind, disk, archive };
  if (kind !== 'workspace' || typeof socket !== 'string' || !isAbsolute(socket) ||
      typeof session !== 'string' || !/^\$\d+$/.test(session) || typeof rawScope !== 'string' ||
      typeof sources !== 'string' || (forward && typeof forward !== 'string')) throw new Error('Invalid VM request');
  if (forward && !validPort(forward)) {
    throw new Error('Invalid forwarded port');
  }
  const scope = parseScope(rawScope);
  if (basename(disk) !== 'root.ext4' || basename(dirname(disk)) !== workspaceKey(scope)) throw new Error('Workspace key mismatch');
  return { kind, disk, socket, session, rawScope, scope, sources: parseSources(sources, scope), forward: forward || undefined };
}
