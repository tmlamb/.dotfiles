import { spawn, spawnSync } from 'node:child_process';
import { basename, dirname, isAbsolute } from 'node:path';

export const lib = dirname(import.meta.dirname);
export class Cancelled extends Error {}

// Do not include argv, stdin or environment values in diagnostics. They can
// contain a private repository URL, an entire scope or a credential.
export class CommandFailure extends Error {
  readonly status: number;
  constructor(file: string, status: number, detail = `exit ${status}`) {
    super(`${basename(file)} failed (${detail})`);
    this.status = status;
  }
}

interface Options {
  cwd?: string;
  env?: NodeJS.ProcessEnv;
  input?: string | Buffer;
  timeout?: number;
  quiet?: boolean;
  terminal?: boolean;
}

// Bounded output for metadata only. Use replace() or inherited descriptors
// for bundles, terminal sessions, exports and unbounded native pipelines.
export function tryRun(file: string, args: string[], options: Options = {}) {
  if (!isAbsolute(file)) throw Error('expected absolute executable path');
  const { cwd, env, input, timeout, quiet, terminal } = options;
  const result = spawnSync(file, args, {
    cwd, env, input, timeout, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    stdio: terminal ? 'inherit' : [input === undefined ? 'ignore' : 'pipe', 'pipe', quiet ? 'ignore' : 'inherit'],
  });
  if (result.error || result.status === null) {
    const code = (result.error as NodeJS.ErrnoException | undefined)?.code ?? result.signal ?? 'interrupted';
    throw new CommandFailure(file, 1, code);
  }
  return { status: result.status, output: result.stdout ?? '' };
}
export function capture(file: string, args: string[], options?: Options) {
  const result = tryRun(file, args, options);
  if (result.status) throw new CommandFailure(file, result.status);
  return result.output;
}
export function run(file: string, args: string[], options?: Options) {
  capture(file, args, { ...options, terminal: true });
}
export function stream(file: string, args: string[], env = process.env) {
  if (!isAbsolute(file)) throw Error('expected absolute executable path');
  return spawn(file, args, { env, stdio: ['ignore', 'pipe', 'inherit'] });
}
export function replace(file: string, args: string[], env = process.env): never {
  if (!isAbsolute(file) || !process.execve) throw Error('Zipline requires an absolute executable and managed Node 24');
  process.execve(file, [file, ...args], env);
  throw Error(`cannot execute ${basename(file)}`);
}
export async function report(action: () => unknown) {
  try { await action(); }
  catch (error) {
    if (error instanceof Cancelled) return;
    console.error('zipline:', error instanceof Error ? error.message : 'operation failed');
    process.exitCode = 1;
  }
}
