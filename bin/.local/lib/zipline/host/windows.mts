import { lib, run } from '../shared/process.mts';
import { createHash } from 'node:crypto';
import { describe } from './sessions.mts';
import { snapshot } from './paths.mts';
import { basename, dirname } from 'node:path';
import { matchingContexts, type Scope } from '../shared/workspace.mts';
import { tmuxAt } from './tmux.mts';

type Layout = Pick<Scope, 'selected' | 'context' | 'worktrees' | 'policy'>;
type Window = { role: 'editor' | 'agent' | 'shell'; cwd: string; label?: string };
export function windowPlan(scope: Layout, backend: 'host' | 'vm') {
  const { selected, context, worktrees } = scope;
  const agent: Window = { role: 'agent', cwd: context || selected };
  const windows: Window[] = [];
  if (selected === context) {
    windows.push(agent);
    for (const tree of worktrees) windows.push({ role: 'editor', cwd: tree, label: basename(dirname(tree)) });
  } else {
    windows.push({ role: 'editor', cwd: selected });
    if (scope.policy?.agent !== 'off') windows.push(agent);
  }
  if (backend === 'vm' || selected !== context) windows.push({ role: 'shell', cwd: selected });
  return { windows, focus: selected === context ? 0 : windows.length - 1 };
}

// tmux expands formats in -c and -n even when passed as separate arguments.
const literal = (value: string) => value.replaceAll('#', '##');
export function launch([backend, socket, session, first, agent, editor, root, selected, context, kind, policy, port]: string[]) {
  if (!/^\$\d+$/.test(session) || !socket.startsWith('/')) throw new Error('Missing tmux target');
  const tmux = tmuxAt(socket);
  if (kind === 'member') {
    context = matchingContexts(root, selected, true)[0] ?? '';
    kind = 'repository';
  }
  if (!/^%\d+$/.test(first)) throw Error('Missing initial pane');
  let layout: Layout;
  if (backend === 'vm') {
    // Fail closed even during setup: new panes must never fall back to a host shell.
    const shell = 'exec /usr/bin/bash -p "$HOME/.local/lib/zipline/sandbox-agent.sh" --session-shell';
    tmux('set-option', '-t', session, 'default-command', shell, ';',
      'set-option', '-t', session, 'default-shell', '/usr/bin/bash', ';',
      'set-environment', '-t', session, 'ZIPLINE_SCOPE_ID', 'pending', ';',
      'set-option', '-t', session, '@zipline-sandbox', 'pending');
    const scope = describe(root, selected, context, kind, policy);
    const raw = JSON.stringify(scope);
    const pin = createHash('sha256').update(raw).digest('hex');
    tmux('set-option', '-t', session, '@zipline-sandbox', raw, ';',
      'set-environment', '-t', session, 'ZIPLINE_SCOPE_ID', pin, ';',
      'set-option', '-t', session, '@zipline-workspace', '1', ';',
      'set-option', '-w', '-t', first, 'remain-on-exit', 'on');
    run('/usr/bin/bash', ['-p', `${lib}/vm.sh`, 'start', socket, session, raw, port]);
    if (tmux('show-options', '-qv', '-t', session, '@zipline-sandbox') !== raw) throw Error('Workspace changed during launch');
    layout = scope;
  } else if (backend === 'host') {
    const repos = context ? snapshot(root, context).repos : [];
    layout = { selected, context, worktrees: repos.map(repo => repo.worktree_dir) };
  } else throw new Error('Unknown window backend');

  const { windows, focus } = windowPlan(layout, backend);
  let target = first;
  for (const [index, window] of windows.entries()) {
    const { role, cwd } = window;
    const label = role === 'agent' ? agent : window.label;
    const options = label ? ['-n', literal(label)] : [];
    let pane = first;
    if (!index && label) tmux('rename-window', '-t', first, literal(label));
    if (backend === 'vm') {
      // The first pane is inert. Every replacement or new pane uses explicit
      // argv and the pinned entry point. Never retry a failure as a host command.
      const command = ['/usr/bin/bash', '-p', `${lib}/sandbox-agent.sh`, `--session-${role}`];
      if (role !== 'shell') command.push(role === 'agent' ? agent : editor);
      if (!index) {
        if (role === 'editor') tmux('set-option', '-wt', first, 'remain-on-exit', 'failed');
        tmux('respawn-pane', '-k', '-t', first, '-c', literal(cwd), ...command);
      } else {
        pane = tmux('new-window', '-dP', '-F', '#{pane_id}', '-t', session, ...options, '-c', literal(cwd), ...command);
      }
    } else {
      if (index) pane = tmux('new-window', '-dP', '-F', '#{pane_id}', '-t', session, ...options, '-c', literal(cwd));
      if (role !== 'shell') tmux('send-keys', '-t', pane, `set -o ignoreeof; ${role === 'editor' ? `${editor} .` : agent}`, 'Enter');
    }
    if (role === 'agent' && agent === 'pi') tmux('set-option', '-pt', pane, '@zipline-pi', '1');
    if (index === focus) target = pane;
  }
  tmux('select-window', '-t', target);
}
