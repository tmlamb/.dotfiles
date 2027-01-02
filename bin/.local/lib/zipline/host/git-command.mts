import { capture, replace, stream, tryRun } from '../shared/process.mts';
import { filterOverrides, transports } from './git-policy.mts';

const file = '/usr/bin/git';
const localOperations = new Set(['branch', 'bundle', 'check-ref-format', 'config', 'for-each-ref',
  'merge', 'merge-base', 'update-ref', 'rev-parse', 'show-ref', 'status', 'symbolic-ref', 'worktree']);
const events = ['post-checkout', 'post-merge', 'post-index-change', 'reference-transaction',
  'pre-auto-gc', 'pre-merge-commit', 'prepare-commit-msg', 'commit-msg', 'post-commit'];
const config = (values: string[]) => values.flatMap(value => ['-c', value]);
const defaults = ['--no-lazy-fetch', '--no-replace-objects', '--no-optional-locks', '--no-pager', ...config([
  'core.hooksPath=/dev/null', 'core.fsmonitor=false', 'submodule.recurse=false', 'maintenance.auto=false',
  'credential.helper=', 'credential.interactive=false', 'transfer.credentialsInUrl=die',
  ...events.map(event => `hook.${event}.enabled=false`),
])];

function environment() {
  const env = { ...process.env };
  for (const name of ['DIR', 'COMMON_DIR', 'WORK_TREE', 'IMPLICIT_WORK_TREE', 'INDEX_FILE', 'OBJECT_DIRECTORY',
    'ALTERNATE_OBJECT_DIRECTORIES', 'SHALLOW_FILE', 'GRAFT_FILE', 'REPLACE_REF_BASE', 'PREFIX', 'CONFIG', 'NAMESPACE']) {
    delete env[`GIT_${name}`];
  }
  return env;
}

// Only fixed management call sites may use this adapter. The caller's Git
// configuration still applies, but never controls hooks, filters or lazy I/O.
function command(argv: string[]) {
  const offset = argv[0] === '-C' ? 2 : 0;
  const [operation, subcommand, flag] = argv.slice(offset);
  const dir = offset ? argv[1] : '.';
  const env = environment();
  if (operation === 'fetch' || operation === 'clone' || operation === 'ls-remote') {
    let settings = '';
    if (env.GIT_ALLOW_PROTOCOL === undefined) {
      const result = tryRun(file, ['--no-pager', '-C', dir, 'config', '--null', '--get-regexp',
        '^protocol\\.(allow|(file|ssh|https)\\.allow)$'], { env });
      if (result.status > 1) throw Error('cannot verify Git transport policy');
      settings = result.output;
    }
    env.GIT_ALLOW_PROTOCOL = transports(settings, env.GIT_ALLOW_PROTOCOL, env.GIT_PROTOCOL_FROM_USER ?? '1');
    env.GIT_TERMINAL_PROMPT = '0';
    env.GIT_ASKPASS = '/usr/bin/false';
  } else {
    if (!localOperations.has(operation)) throw Error('unsupported Git management operation');
    env.GIT_ALLOW_PROTOCOL = '';
  }
  const options = [...defaults];
  const remove = operation === 'worktree' && subcommand === 'remove';
  const tree = operation === 'merge' || (operation === 'worktree' && subcommand === 'add' && flag !== '--orphan');
  if (operation === 'status' || remove || tree) {
    const target = argv.at(-1)!;
    const checkout = remove ? target : dir;
    const names = capture(file, ['--no-pager', '-C', checkout, 'config', '--null', '--name-only', '--list'], { env });
    options.push(...config(filterOverrides(names)));
    const check = tryRun('/usr/bin/bash', ['-p', `${import.meta.dirname}/check-checkout.sh`,
      tree ? 'tree' : 'index', target, ...options, '-C', checkout], { env });
    if (check.status) throw Error('cannot verify checkout (filter, submodule, special index entry or Git read failure); review with trusted host Git');
  }
  return { args: [...options, ...argv], env };
}

export function git(dir: string, ...argv: string[]) {
  const { args, env } = command(['-C', dir, ...argv]);
  const result = tryRun(file, args, { env });
  return { status: result.status, output: result.output.replace(/\n$/, '') };
}
export function bundle(dir: string, branch: string | null | undefined) {
  const ref = git(dir, 'symbolic-ref', 'HEAD');
  if (!branch || ref.status || ref.output !== `refs/heads/${branch}`) throw Error(`host branch changed during import: ${dir}`);
  const { args, env } = command(['-C', dir, 'bundle', 'create', '-', 'HEAD', ref.output]);
  return stream(file, args, env);
}
export function execGit(argv: string[]) {
  const { args, env } = command(argv);
  replace(file, args, env);
}
