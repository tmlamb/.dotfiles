import { closeSync, openSync, readSync } from 'node:fs';
import { isatty } from 'node:tty';
import { validPort } from '../shared/config.mts';
import { Cancelled, capture } from '../shared/process.mts';
import { record } from '../shared/workspace.mts';
import { networkItems, pick, select, type Permission } from './picker.mts';

function prompt(message: string) {
  if (!isatty(0) || !isatty(2)) throw Error('interactive confirmation required');
  // Opening a fresh descriptor avoids libuv's non-blocking stdin flags.
  const tty = openSync('/dev/tty', 'r');
  const buffer = Buffer.alloc(4096);
  let length: number;
  try {
    process.stderr.write(`${message}: `);
    length = readSync(tty, buffer);
  } finally { closeSync(tty); }
  if (!length || buffer[length - 1] !== 10) throw new Cancelled();
  const value = buffer.toString('utf8', 0, length - 1).trim();
  if (!value || /[\x00-\x1f\x7f]/.test(value)) throw new Cancelled();
  return value;
}

export function permissionChoices(key: string, state: string) {
  if (key === 'forward') return [['session', 'Forward HTTP and WebSockets until VM stops']];
  if (key.startsWith('port:')) return [
    ['revoke', 'Stop forwarding and disconnect clients'],
    state === 'lan' ? ['session', 'Switch to host loopback only'] : ['lan', 'Switch to local network (LAN)'],
  ];
  if (state === 'session' || state === 'always') return [['revoke', 'Revoke for future requests']];
  return [['session', 'Allow until VM stops'], ['always', 'Always allow for this workspace']];
}

function confirmLan(raw: string, port: string, name: string) {
  const rows: unknown = JSON.parse(raw);
  if (!Array.isArray(rows) || !rows.length) throw Error('No private IPv4 LAN available. Reopen older VM sessions for LAN support.');
  const options = rows.map(row => {
    if (!record(row) || typeof row.action !== 'string' || typeof row.address !== 'string') throw Error('invalid LAN interface');
    return { action: row.action, address: row.address, label: `${row.name}  ${row.address}/${row.prefix}` };
  });
  const lan = pick('LAN interface ', options, row => row.label, { reverse: true, header: 'Choose a trusted private network | Esc cancels' });
  let header = `VM ${name} | Anyone on this subnet can access the guest port. No TLS or authentication. Esc cancels`;
  if (port === '8081') header += `\nExpo: enter the URL manually, or restart Metro with REACT_NATIVE_PACKAGER_HOSTNAME=${lan.address} for QR.`;
  return pick('Confirm LAN ', [lan], row => `Expose http://${row.address}:${port} to this subnet until VM stops`, { reverse: true, header }).action;
}

// The socket is pinned for the whole interaction. Reopening a session with
// the same label cannot redirect a grant. The controller validates it again.
export function editNetwork(socket: string, name: string, context: boolean) {
  if (!socket.startsWith('/') || /[\x00-\x1f\x7f]/.test(name)) throw Error('invalid network target');
  const request = (...args: string[]) => capture('/usr/bin/curl', ['-qfsS', '--noproxy', '*', '--max-time', '7',
    '--unix-socket', socket, ...args, 'http://localhost/'], { timeout: 8000 });
  const additions: Permission[] = [
    { key: 'add', label: 'Add exact origin', status: '+', state: '' },
    { key: 'forward', label: 'Forward dev server to host loopback', status: '+', state: '' },
    { key: 'lan', label: 'Forward dev server to local network (LAN)', status: '+', state: '' },
  ];
  if (context) additions.push({ key: 'context', label: 'Current context', status: 'Edit', state: '' });
  for (;;) {
    const items = networkItems(request());
    if (!items.length) throw Error('controls unavailable. Wait for startup, or reopen a pre-upgrade VM.');
    const selection = select(`VM ${name} network `, [...items, ...additions], row => `${row.status}  ${row.label}`, {
      reverse: true, refresh: true, header: 'Enter: edit | Ctrl-R: refresh | Esc: back | All guest processes share grants',
    });
    if (selection.action === 'refresh') continue;
    if (selection.action === 'cancel') return;
    const item = selection.item;
    if (item.key === 'context') return 'context';
    try {
      let { key, label } = item;
      if (key === 'lan' || key === 'forward') {
        const port = prompt('HTTP port (1024-65535)');
        if (!validPort(port)) continue;
        key = `port:${port}`;
        label = `http://127.0.0.1:${port}`;
      } else if (key === 'add') {
        const origin = prompt('Exact origin (e.g. https://registry.npmjs.org)');
        key = label = (origin.includes('://') ? origin : `https://${origin}`).replace(/\/$/, '');
      }
      let action = item.key === 'lan' ? 'lan' : pick('Confirm ', permissionChoices(item.key, item.state), option => option[1], {
        reverse: true, header: `${label} | VM ${name} | All guest processes | Esc cancels`,
      })[0];
      if (action === 'lan') action = confirmLan(request('--request-target', '/lan'), key.slice(5), name);
      request('-X', 'POST', '--url-query', `key=${key}`, '--url-query', `action=${action}`);
    } catch (error) {
      if (!(error instanceof Cancelled)) throw error;
    }
  }
}
