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
export function launch([backend, socket, session, first, agent, editor, root, selected, context, kind, policy, port, delegation = '']: string[]) {
  if (!/^\$\d+$/.test(session) || !socket.startsWith('/')) throw new Error('Missing tmux target');
  const tmux = tmuxAt(socket);
  if (delegation && (backend !== 'vm' || agent !== 'pi' || (delegation === 'orchestrator'
    ? kind !== 'directory' || selected !== `${root}/zipline-orchestrator`
    : !/^[a-f0-9]{16}$/.test(delegation) || !selected.endsWith(`/agent-${delegation}`)))) throw Error('invalid delegated launch');
  if (kind === 'member') {
    context = matchingContexts(root, selected, true)[0] ?? '';
    kind = 'repository';
  }
  if (!/^%\d+$/.test(first)) throw Error('Missing initial pane');
  let layout: Layout;
  const lab = backend === 'lab';
  if (lab) backend = 'vm';
  if (backend === 'vm') {
    // Fail closed even during setup: new panes must never fall back to a host shell.
    const shell = 'exec /usr/bin/bash -p "$HOME/.local/lib/zipline/sandbox-agent.sh" --session-shell';
    tmux('set-option', '-t', session, 'default-command', shell, ';',
      'set-option', '-t', session, 'default-shell', '/usr/bin/bash', ';',
      'set-environment', '-t', session, 'ZIPLINE_SCOPE_ID', 'pending', ';',
      'set-option', '-t', session, '@zipline-sandbox', 'pending');
    const scope = describe(root, selected, context, kind, policy, lab ? 'lab' : '');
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
  if (lab) {
    // Only the terminal crosses the VM boundary. Keep the normal layout inside
    // guest tmux, and leave every other host session's key bindings alone.
    // Keep project paths out of tmux's command parser (notably trailing ';').
    const plan = JSON.stringify(windows.flatMap(({ role, cwd, label }) => [role, cwd, label ?? '']));
    tmux('bind-key', '-T', 'zipline-lab', 'C-]', 'new-window', '-c', '#{session_path}',
      '/usr/bin/env', `${lib}/../../scripts/zipline`);
    tmux('set-option', '-t', session, 'prefix', 'None', ';',
      'set-option', '-t', session, 'prefix2', 'None', ';',
      'set-option', '-t', session, 'key-table', 'zipline-lab', ';',
      'set-option', '-wt', first, 'remain-on-exit', 'failed', ';',
      'rename-window', '-t', first, 'Lab', ';',
      'respawn-pane', '-k', '-t', first, '/usr/bin/bash', '-p',
      `${lib}/sandbox-agent.sh`, '--session-lab', agent, editor, String(focus), plan);
    return;
  }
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
      if (role === 'agent' && delegation) command.push(delegation);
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
    if (delegation ? role === 'agent' : index === focus) target = pane;
  }
  tmux('select-window', '-t', target);
}
