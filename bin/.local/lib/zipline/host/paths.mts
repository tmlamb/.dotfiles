import { execFileSync } from 'node:child_process';
import { lstatSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { parseManifest } from '../shared/workspace.mts';

const home = process.env.HOME!;
const uid = process.geteuid!();
const stat = (p: string) => lstatSync(p, { throwIfNoEntry: false });
const inside = (p: string, root: string) => p === root || p.startsWith(root + '/');
const overlaps = (a: string, b: string) => inside(a, b) || inside(b, a);
function canonical(p: string) {
  if (/[\x00-\x1f\x7f]/.test(p) || realpathSync.native(p) !== p) throw Error(`unsafe path: ${p}`);
}
function owned(p: string) {
  canonical(p);
  if (!stat(p)?.isDirectory() || stat(p)?.uid !== uid) throw Error('expected a user-owned directory');
}
function registration(tree: string, checkMounts: (p: string) => void) {
  const bare = `${dirname(tree)}/.bare`;
  owned(bare);
  if (tree === bare || !stat(`${tree}/.git`)?.isFile()) throw Error('not a Zipline worktree');
  for (const entry of ['HEAD', 'objects', 'refs', 'packed-refs', 'shallow', 'worktrees']) {
    if (stat(`${bare}/${entry}`)?.isSymbolicLink()) throw Error('symlinked Git metadata');
  }
  if (!stat(`${bare}/HEAD`)?.isFile() || !stat(`${bare}/objects`)?.isDirectory() || !stat(`${bare}/refs`)?.isDirectory())
    throw Error('missing common Git metadata');
  checkMounts(bare);
  const admin = /^gitdir: ([^\n]+)\n$/.exec(readFileSync(`${tree}/.git`, 'utf8'))?.[1];
  if (!admin || dirname(admin) !== `${bare}/worktrees` || !stat(admin)?.isDirectory()) throw Error('invalid gitfile path');
  canonical(admin);
  for (const entry of ['commondir', 'gitdir', 'HEAD']) {
    if (!stat(`${admin}/${entry}`)?.isFile()) throw Error(`missing worktree ${entry}`);
  }
  if (readFileSync(`${admin}/commondir`, 'utf8').replace(/\n+$/, '') !== '../..' ||
      readFileSync(`${admin}/gitdir`, 'utf8').replace(/\n+$/, '') !== `${tree}/.git`) throw Error('mismatched worktree registration');
}

function directory(dir: string, agent: string) {
  if (!dir.startsWith(`${home}/workspaces/`) && !dir.startsWith(`${home}/go/src/`))
    throw Error('VM import accepts only writable development directories under ~/workspaces or ~/go/src');
  if (dir.split('/').some(p => p === '.git' || p === '.bare')) throw Error('cannot import Git metadata as a directory');
  if (agent !== 'on' && agent !== 'off') throw Error('invalid agent policy');
  const profiles = `.ssh .gnupg .aws .kube .docker .password-store .pki .mozilla .azure .npm .claude .pulumi .expo .dropbox .zen
    .pi/agent .local/share/keyrings .local/share/opencode .config/gh .config/gcloud .config/Bitwarden .config/keepassxc
    .config/github-copilot .config/google-chrome .config/chromium .config/mozilla .config .cache .local .dotfiles .pi .agents
    .oh-my-zsh bin go/bin .local/bin .local/scripts .local/lib .local/share/nvim`.split(/\s+/);
  for (const p of [...profiles.map(p => `${home}/${p}`), resolve(import.meta.dirname, '../../..')]) {
    if (statSync(p, { throwIfNoEntry: false })?.isDirectory() && overlaps(dir, realpathSync.native(p)))
      throw Error('directory overlaps a host profile or tool directory');
  }
  const problem = execFileSync('find', ['.', '-xdev', '-mindepth', '1',
    '(', '(', '-name', '.git', '!', '-path', './.git', '-o', '-name', '.bare', '-o', '-name', '.zipline.json', ')', '-printf', 'nested repository or context', '-quit', ')',
    '-o', '(', '!', '-type', 'd', '!', '-type', 'f', '!', '-type', 'l', '-printf', 'socket, FIFO or device', '-quit', ')',
    '-o', '(', '-type', 'f', '-links', '+1', '-printf', 'hard-linked file', '-quit', ')'], { cwd: dir, encoding: 'utf8' });
  if (problem) throw Error(`directory contains a ${problem}; select a narrower directory`);
  const git = stat(`${dir}/.git`);
  if (git && (!git.isDirectory() || !stat(`${dir}/.git/HEAD`)?.isFile())) throw Error('expected a standalone checkout or registered worktree');
  return { class: 'development', access: 'read-write', agent, approval: false };
}

// Never invoke Git to discover trust. Read the mount table once per batch.
export function validate(kind: string, paths: string[], agent = 'on') {
  owned(home);
  if (!uid || !/^\/home\/[^/]+$/.test(home)) throw Error('expected a user-owned home');
  // findmnt escapes individual bytes, not Unicode code points. Decode UTF-8
  // only after restoring the original bytes, including in non-ASCII paths.
  const mounts = execFileSync('findmnt', ['--raw', '--noheadings', '--output', 'TARGET']).toString('latin1')
    .split('\n').map(p => Buffer.from(p.replace(/\\x([\da-f]{2})/gi,
      (_, hex: string) => String.fromCharCode(parseInt(hex, 16))), 'latin1').toString('utf8'));
  function checkMounts(p: string) {
    const mount = mounts.find(m => inside(m, p));
    if (mount) throw Error(`unexpected mount: ${mount}`);
  }
  const state = `${home}/.local/state/sandbox`;
  checkMounts(state);
  if (!paths.length || paths.some(p => !p)) throw Error('missing VM source path');
  for (const path of paths) {
    owned(path);
    if (!path.startsWith(home + '/')) throw Error('expected a user-owned project below home');
    for (const p of [state, ...['.pi/agent/install', '.local/bin/node', '.local/lib/node_modules/npm', '.local/lib/node_modules/corepack', '.cache/node/corepack'].map(p => `${home}/${p}`)]) {
      if (overlaps(path, p)) throw Error(`project overlaps ${p}`);
    }
    checkMounts(path);
    if (kind === 'worktree') registration(path, checkMounts);
    else if (kind === 'directory') return directory(path, agent);
    else if (kind === 'context') {
      for (const file of ['.zipline.json', 'AGENTS.md']) {
        const info = stat(`${path}/${file}`);
        if (!info?.isFile() || info.uid !== uid) throw Error(`invalid context file: ${file}`);
      }
    } else throw Error('unknown VM source kind');
  }
}

export function snapshot(base: string, dir: string, raw?: string) {
  owned(dir);
  if (dirname(dir) !== base) throw Error('invalid context directory');
  const file = `${dir}/.zipline.json`;
  if (raw === undefined && (!stat(file)?.isFile() || stat(file)?.uid !== uid)) throw Error('invalid context manifest');
  const data = parseManifest(raw ?? readFileSync(file, 'utf8'));
  for (const { repo_root: root, worktree_dir: tree } of data.repos) {
    if (dirname(root) !== base || root === dir || dirname(tree) !== root) throw Error('invalid context membership');
    owned(root);
  }
  validate('worktree', data.repos.map(r => r.worktree_dir));
  return data;
}
