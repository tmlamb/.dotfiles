import { capture } from '../shared/process.mts';
import { matchingContexts, type Scope, type Source } from '../shared/workspace.mts';
import { existsSync, lstatSync, realpathSync, statSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, basename, join } from 'node:path';
import { git, execGit } from './git-command.mts';
import { pick, worktreeRows } from './picker.mts';

function required(dir: string, ...args: string[]) {
  const result = git(dir, ...args);
  if (result.status) throw Error(`Git ${args[0]} failed in ${dir}`);
  return result.output;
}
function check(dir: string, ...args: string[]) {
  const { status } = git(dir, ...args);
  if (status > 1) throw Error(`cannot verify Git ${args[0]} in ${dir}`);
  return status === 0;
}

export function hostSources(scope: Scope): Source[] {
  const paths = scope.kind === 'directory' ? [scope.selected] : [scope.context, ...scope.worktrees].filter(Boolean);
  return paths.map(path => {
    // Retain the original stat format, including birth time and timezone.
    const identity = capture('/usr/bin/stat', ['-c', '%i:%w', '--', path]).trimEnd();
    const ref = existsSync(`${path}/.git`) ? required(path, 'symbolic-ref', 'HEAD') : '';
    let repo = '';
    if (ref.startsWith('refs/heads/') && scope.kind !== 'directory' && scope.worktrees.includes(path)) {
      const url = git(path, 'config', '--local', '--no-includes', '--get-all', 'remote.origin.url');
      if (!url.status) {
        const match = /^(?:git@github\.com:|ssh:\/\/git@github\.com\/|https:\/\/github\.com\/)([a-zA-Z0-9_-]+\/[a-zA-Z0-9_.-]+)$/.exec(url.output);
        repo = match?.[1].replace(/\.git$/, '') ?? '';
      }
    }
    return { path, identity, branch: ref.replace(/^refs\/heads\//, '') || null, repo };
  });
}

function refs(root: string, branch: string) {
  const local = `refs/heads/${branch}`, remote = `refs/remotes/origin/${branch}`;
  const has = (ref: string) => check(root, 'show-ref', '--verify', '--quiet', ref);
  return { local, remote, hasLocal: has(local), hasRemote: has(remote) };
}
function branchBase(root: string, branch: string) {
  const { local, remote, hasLocal, hasRemote } = refs(root, branch);
  if (!hasLocal) {
    if (!hasRemote) throw Error(`missing default branch: ${branch}`);
    return remote;
  }
  if (hasRemote) {
    if (check(root, 'merge-base', '--is-ancestor', local, remote)) return remote;
    if (!check(root, 'merge-base', '--is-ancestor', remote, local))
      console.error(`Warning: ${branch} and origin/${branch} diverged; branching from local ${branch}.`);
  }
  return local;
}

function defaultBranch(root: string) {
  const head = git(`${root}/.bare`, 'symbolic-ref', '--quiet', '--short', 'HEAD');
  if (!head.status && head.output) return head.output.replace(/^refs\/heads\//, '');
  const origin = git(root, 'symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD');
  if (!origin.status && origin.output) return origin.output.replace(/^origin\//, '');
  return pick('default branch', branches(root, true));
}
function branches(root: string, remoteOnly = false) {
  const refs = required(root, 'for-each-ref', '--format=%(refname)', ...(remoteOnly ? [] : ['refs/heads']), 'refs/remotes/origin');
  return [...new Set(refs.split('\n').map(r => r.replace(/^refs\/(heads|remotes\/origin)\//, '')).filter(r => r && r !== 'HEAD'))].sort();
}

function clone(base: string, url: string, root: string) {
  if (dirname(root) !== base || join(base, basename(root)) !== root || /[\x00-\x1f\x7f]/.test(root)) throw Error('unexpected repository path');
  mkdirSync(base, { recursive: true });
  mkdirSync(root);
  const created = lstatSync(root);
  const bare = `${root}/.bare`;
  try {
    required('.', 'clone', '--bare', '--no-recurse-submodules', '--', url, bare);
    writeFileSync(`${root}/.git`, 'gitdir: ./.bare\n', { flag: 'wx' });
    required(bare, 'config', 'remote.origin.fetch', '+refs/heads/*:refs/remotes/origin/*');
    required(root, 'fetch', '--prune', '--no-recurse-submodules', 'origin');
    const branch = defaultBranch(root);
    const path = `${root}/${branch.replaceAll('/', '-')}`;
    const { hasLocal, hasRemote } = refs(root, branch);
    if (hasLocal || hasRemote) {
      required(root, 'worktree', 'add', '--', path, hasLocal ? branch : `origin/${branch}`);
      required(path, 'branch', `--set-upstream-to=origin/${branch}`);
    } else required(root, 'worktree', 'add', '--orphan', '-b', branch, '--', path);
    return path;
  } catch (error) {
    const current = lstatSync(root, { throwIfNoEntry: false });
    if (current?.dev === created.dev && current.ino === created.ino) rmSync(root, { recursive: true });
    throw error;
  }
}

export function prepare(root: string, branch: string, path: string) {
  const entry = lstatSync(path, { throwIfNoEntry: false });
  if (dirname(path) !== root || entry?.isSymbolicLink() || ['.', '..'].includes(path.slice(root.length + 1)))
    throw Error('expected a direct worktree child');
  if (entry) {
    const common = statSync(required(path, 'rev-parse', '--path-format=absolute', '--git-common-dir'));
    const bare = statSync(`${root}/.bare`);
    if (!lstatSync(`${path}/.git`).isFile() || common.dev !== bare.dev || common.ino !== bare.ino ||
        required(path, 'branch', '--show-current') !== branch) throw Error(`cannot use ${path}: not a worktree of ${root} on ${branch}`);
  } else {
    const { hasLocal, hasRemote } = refs(root, branch);
    if (hasLocal) required(root, 'worktree', 'add', '--', path, branch);
    else if (hasRemote) required(root, 'worktree', 'add', '--track', '-b', branch, '--', path, `origin/${branch}`);
    else required(root, 'worktree', 'add', '--no-track', '-b', branch, '--', path, branchBase(root, defaultBranch(root)));
  }
  return path;
}

function operationClear(dir: string) {
  const gitDir = required(dir, 'rev-parse', '--absolute-git-dir');
  return !['MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'REBASE_HEAD', 'BISECT_START', 'rebase-merge', 'rebase-apply', 'sequencer']
    .some(marker => lstatSync(`${gitDir}/${marker}`, { throwIfNoEntry: false }));
}

// The caller checks live tmux membership both before this potentially slow
// inspection and immediately before invoking the protected ff-only merge.
function fastForward(dir: string, upstream: string) {
  if (!check(dir, 'symbolic-ref', '-q', 'HEAD')) return '';
  if (!upstream) {
    const ref = git(dir, 'rev-parse', '--symbolic-full-name', '@{upstream}');
    if (ref.status) return '';
    upstream = ref.output;
  }
  if (!upstream.startsWith('refs/remotes/origin/') || !check(dir, 'show-ref', '--verify', '--quiet', upstream) ||
      check(dir, 'merge-base', '--is-ancestor', upstream, 'HEAD') || !operationClear(dir)) return '';
  if (required(dir, 'status', '--porcelain', '--untracked-files=normal', '--ignore-submodules=none')) {
    console.error(`Fetch only: ${dir} has local changes.`);
    return '';
  }
  if (!check(dir, 'merge-base', '--is-ancestor', 'HEAD', upstream)) {
    console.error(`Warning: ${dir} diverged from ${upstream}; keeping local commits.`);
    return '';
  }
  return upstream;
}

// Resolve, fetch and inspect within this process. The final merge stays
// behind a second live tmux check in the terminal-owning shell.
function syncPlan(dir: string, branch: string, active: string) {
  const top = git(dir, 'rev-parse', '--show-toplevel');
  if (top.status || realpathSync(dir) !== top.output) return '';
  if (git(dir, 'fetch', '--prune', '--no-recurse-submodules', 'origin').status)
    throw Error(`failed to fetch origin for ${dir}; keeping local state`);
  if (active === 'busy') {
    console.error(`Fetch only: ${dir} is in use by tmux.`);
    return '';
  }
  if (branch && required(dir, 'branch', '--show-current') !== branch) {
    console.error(`Fetch only: ${dir} is not on the context branch ${branch}.`);
    return '';
  }
  try { return fastForward(dir, branch ? `refs/remotes/origin/${branch}` : ''); }
  catch (error) {
    console.error(`Fetch only: ${dir}: ${error instanceof Error ? error.message : 'cannot verify checkout'}`);
    return '';
  }
}

function keepReason(base: string, context: string, root: string, path: string, branch: string) {
  if (dirname(root) !== base || dirname(path) !== root || realpathSync(path) !== path || !lstatSync(`${path}/.git`).isFile() ||
      realpathSync(required(path, 'rev-parse', '--path-format=absolute', '--git-common-dir')) !== `${root}/.bare` ||
      required(path, 'branch', '--show-current') !== branch) return 'missing or mismatched context worktree';
  const other = matchingContexts(base, path).find(dir => dir !== context);
  if (other) return `also used by ${other}`;
  const head = required(path, 'rev-parse', '--verify', 'HEAD');
  // Stale tracking refs never authorize deletion. A new branch need not
  // have an upstream if its commit is reachable on another origin branch.
  if (git(path, 'fetch', '--quiet', '--prune', '--no-tags', '--no-recurse-submodules', 'origin',
    '+refs/heads/*:refs/remotes/origin/*').status) return 'cannot verify commits on origin';
  if (!required(path, 'for-each-ref', `--contains=${head}`, '--format=%(refname)', 'refs/remotes/origin/')) return 'unpushed commits';
  if (required(path, 'rev-parse', '--verify', 'HEAD') !== head || required(path, 'branch', '--show-current') !== branch)
    return 'checkout changed during verification';
  if (!operationClear(path)) return 'Git operation in progress or unknown';
  if (required(path, 'status', '--porcelain', '--untracked-files=normal', '--ignored', '--ignore-submodules=none'))
    return 'uncommitted, untracked or ignored files';
  return '';
}

// Delegation must never reuse a checkout or prefer an unpublished local default.
export function taskTree(root: string, id: string) {
  const branch = `agent/${id}`, path = `${root}/agent-${id}`;
  if (!/^[a-f0-9]{16}$/.test(id) || realpathSync.native(root) !== root ||
      !lstatSync(`${root}/.bare`).isDirectory() || !lstatSync(`${root}/.git`).isFile() ||
      required(root, 'rev-parse', '--absolute-git-dir') !== `${root}/.bare` ||
      lstatSync(path, { throwIfNoEntry: false })) throw Error('unsafe task repository or existing checkout');
  const head = required(root, 'ls-remote', '--symref', 'origin', 'HEAD', `refs/heads/${branch}`);
  const match = /^ref: refs\/heads\/([^\s]+)\tHEAD\n([a-f0-9]{40,64})\tHEAD$/.exec(head);
  if (!match || match[1] === branch) throw Error('missing remote default or existing task branch');
  const [, base, commit] = match;
  required(root, 'fetch', '--no-tags', '--no-recurse-submodules', 'origin', `refs/heads/${base}`);
  if (required(root, 'rev-parse', '--verify', 'FETCH_HEAD') !== commit) throw Error('remote changed during fetch; retry');
  required(root, 'worktree', 'add', '--no-track', '-b', branch, '--', path, commit);
  return { repo_root: root, worktree_dir: path, base, commit };
}

export function gitTask([action, ...args]: string[]) {
  switch (action) {
    case 'exec': return execGit(args);
    case 'task-tree': return console.log(JSON.stringify(taskTree(args[0], args[1])));
    case 'clone': return console.log(clone(args[0], args[1], args[2]));
    case 'prepare': return console.log(prepare(args[0], args[1], args[2]));
    case 'sync': return console.log(syncPlan(args[0], args[1], args[2]));
    case 'fast-forward': return console.log(fastForward(args[0], args[1]));
    case 'keep': return console.log(keepReason(args[0], args[1], args[2], args[3], args[4]));
    case 'branches': return branches(args[0]).forEach(b => console.log(b));
    case 'worktrees': {
      const bare = `${args[0]}/.bare`;
      return worktreeRows(required(bare, 'worktree', 'list', '--porcelain', '-z'), bare).forEach(row => console.log(row));
    }
    default: throw Error('unknown Git management operation');
  }
}
