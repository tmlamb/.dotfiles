import { lstatSync, readdirSync, readFileSync } from 'node:fs';
import { record } from '../shared/workspace.mts';
import { Cancelled, CommandFailure, tryRun } from '../shared/process.mts';

// Use an opaque row index, never a rendered label, to select an action.
interface PickerOptions { header?: string; reverse?: boolean; refresh?: boolean }
export type Selection<T> = { action: 'select'; item: T } | { action: 'refresh' } | { action: 'cancel' };
export function select<T>(prompt: string, items: T[], label: (item: T) => string = String, options: PickerOptions = {}): Selection<T> {
  if (!items.length) throw Error(`no choices for ${prompt}`);
  const rows = items.map((item, index) => {
    const text = label(item);
    if (!safe(text)) throw Error('unsafe picker label');
    return `${index}\t${text}`;
  });
  const args = ['--no-multi', '--delimiter=\t', '--with-nth=2', `--prompt=${prompt}> `];
  if (options.header) args.push(`--header=${options.header}`);
  if (options.reverse) args.push('--layout=reverse', '--no-sort');
  if (options.refresh) args.push('--expect=ctrl-r');
  const result = tryRun('/usr/bin/fzf', args, { input: rows.join('\n') + '\n' });
  if (result.status === 130 || result.status === 1) return { action: 'cancel' };
  if (result.status) throw new CommandFailure('fzf', result.status);
  if (options.refresh && result.output.startsWith('ctrl-r\n')) return { action: 'refresh' };
  const index = rows.indexOf(result.output.replace(/^\n/, '').replace(/\n$/, ''));
  if (index < 0) throw Error('stale picker selection');
  return { action: 'select', item: items[index] };
}

// A cancelled required prompt aborts its transaction, including any cleanup.
export function pick<T>(prompt: string, items: T[], label?: (item: T) => string, options?: PickerOptions): T {
  const result = select(prompt, items, label, options);
  if (result.action !== 'select') throw new Cancelled();
  return result.item;
}

// Only plain single-line data can become an ANSI-enabled picker row.
const safe = (s: unknown): s is string => typeof s === 'string' && !!s && !/[\x00-\x1f\x7f]/.test(s);

// A root or child can be private or disappear during discovery. Skip only
// that path, and let unexpected failures reach the caller before fzf starts.
function discover<T>(read: () => T): T | undefined {
  try { return read(); } catch (error) {
    if (error instanceof Error && 'code' in error &&
        ['EACCES', 'EPERM', 'ENOENT', 'ENOTDIR'].includes(String(error.code))) return undefined;
    throw error;
  }
}

export function workspaceRows(roots: string[]) {
  const rows = new Set<string>();
  for (const root of roots) {
    if (!safe(root) || !discover(() => lstatSync(root).isDirectory())) continue;
    const entries = discover(() => readdirSync(root, { withFileTypes: true }));
    for (const entry of entries ?? []) {
      if (!entry.isDirectory() || !safe(entry.name)) continue;
      const path = `${root.replace(/\/$/, '')}/${entry.name}`;
      const file = `${path}/.zipline.json`;
      const manifest = discover(() => lstatSync(file, { throwIfNoEntry: false })?.isFile() ?? false);
      if (manifest === undefined) continue;
      if (manifest) {
        try {
          const data: unknown = JSON.parse(readFileSync(file, 'utf8'));
          if (record(data) && data.type === 'context' && data.archived === true) continue;
        } catch { /* An invalid manifest cannot authorize opening a context. */ }
      }
      rows.add(path);
    }
  }
  return [...rows].sort();
}

export interface Permission { key: string; state: string; status: string; label: string }
export function networkItems(raw: string): Permission[] {
  const rows: unknown = JSON.parse(raw);
  if (!Array.isArray(rows)) throw Error('invalid VM permissions');
  return rows.flatMap(row => {
    if (!record(row) || !safe(row.key) || typeof row.grant !== 'string' || !['', 'session', 'always'].includes(row.grant)) throw Error('invalid VM permission');
    const { key, grant, denied } = row;
    const port = key.startsWith('port:');
    const git = key.startsWith('git:');
    if (!grant && !denied && !git && key !== 'web') return [];
    const address = row.address ?? '127.0.0.1';
    const lan = address !== '127.0.0.1';
    const state = port ? (lan ? 'lan' : 'loopback') : grant;
    const status = port ? 'Forwarding' : grant ? `Allowed (${grant})` : record(denied)
      ? `Blocked ${denied.time} UTC ${denied.method} x${denied.count}` : 'Enable';
    const [, repo, branch] = key.split(':');
    const label = key === 'web' ? 'ALL public HTTP(S) (no Git credentials)'
      : port ? `http://${address}:${key.slice(5)}${lan ? '  [LAN]' : ''}`
      : git ? `GitHub read ${repo} / push ${branch}` : key;
    if (!safe(label) || !safe(status)) throw Error('invalid VM permission label');
    return [{ key, state, status, label }];
  });
}

export function repoRows(raw: string) {
  const entries: unknown = JSON.parse(raw);
  if (!Array.isArray(entries)) throw Error('invalid repository cache');
  return entries.flatMap(r => {
    if (!record(r) || r.source !== 'user:tmlamb') return [];
    const fields = [r.full_name, r.source, r.ssh_url, r.name];
    return fields.every(safe) ? [fields.join('\t')] : [];
  });
}

export function worktreeRows(raw: string, bare: string) {
  const rows = new Set<string>();
  for (const record of raw.split('\0\0')) {
    const [head, ...fields] = record.split('\0');
    if (!head.startsWith('worktree ')) continue;
    const path = head.slice(9);
    const branch = fields.find(f => f.startsWith('branch '))?.slice(7).replace(/^refs\/heads\//, '') ?? '';
    if (path !== bare && safe(path) && (!branch || safe(branch))) rows.add(`${path.slice(path.lastIndexOf('/') + 1)}\t${path}\t${branch}`);
  }
  return [...rows].sort();
}
