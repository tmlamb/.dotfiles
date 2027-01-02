import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { list } from './storage/inventory.mts';
import { replace, report } from './shared/process.mts';

const usage = () => readFileSync(new URL('./usage.txt', import.meta.url), 'utf8');
const hostCommands = new Set(['clone', 'worktree', 'context', 'sync']);
const optionalId = new Set(['vm-backup', 'vm-restore', 'vm-reset', 'vm-profile']);

// Replace the process rather than proxying terminal I/O or binary exports.
// Nothing from the command line is ever interpreted as a shell program.
function shell(file: 'host.sh' | 'vm.sh', ...args: string[]) {
  replace('/usr/bin/bash', ['-p', join(import.meta.dirname, file), ...args]);
}

function main([cmd = '', ...args]: string[]) {
  if (cmd === 'task') return shell('host.sh', 'task', ...args);
  if (cmd === 'orchestrator' && !args.length) return shell('host.sh', 'orchestrator');
  if (cmd === 'lab') {
    if (!args.length) return shell('host.sh', 'picker', 'lab');
    if (args.length === 1 && args[0] === 'install') {
      return replace('/usr/bin/python', ['-IB', join(import.meta.dirname, 'lab/workspace.py')]);
    }
    throw Error('Use zl lab to pick a Lab workspace or zl lab install to build its template. See zl help for workspace commands.');
  }
  if (cmd === 'vm-list' || cmd === 'vm-backups') {
    if (args.length) throw new Error(usage());
    const backups = cmd === 'vm-backups';
    return list(join(process.env.HOME!, '.local/state/sandbox', backups ? 'vm-backups' : 'vms'), backups);
  }
  if (optionalId.has(cmd) || cmd === 'vm-export' || cmd === 'vm-recover') {
    if (args.length > 1 || (!optionalId.has(cmd) && !args[0])) throw new Error(usage());
    return shell('vm.sh', cmd.slice(3), ...args);
  }
  if (cmd === '--no-agent') {
    if (args.length !== 1 || !args[0]) throw new Error('usage: zipline --no-agent DIRECTORY');
    return shell('host.sh', 'no-agent', args[0]);
  }
  if (args.length > (cmd === 'context' ? 1 : 0)) throw new Error(usage());
  if (['-h', '--help', 'help'].includes(cmd)) return process.stdout.write(usage());
  if (cmd.startsWith('-')) throw new Error(`unknown option: ${cmd}`);
  if (!cmd) return shell('host.sh', 'picker');
  if (hostCommands.has(cmd)) return shell('host.sh', cmd, ...args);
  return shell('host.sh', 'directory', cmd);
}

await report(() => main(process.argv.slice(2)));
