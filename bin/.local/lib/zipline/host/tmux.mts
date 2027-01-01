import { capture } from '../shared/process.mts';
import { contexts } from '../shared/workspace.mts';
import { describe, sessionDecision } from './sessions.mts';

export function tmuxAt(socket: string) {
  if (!socket.startsWith('/')) throw Error('missing tmux server');
  return (...args: string[]) => capture('/usr/bin/tmux', ['-S', socket, ...args], { timeout: 5000 }).replace(/\n$/, '');
}

export function closeSession(socket: string, session: string) {
  if (!/^\$\d+$/.test(session)) throw Error('invalid session ID');
  const tmux = tmuxAt(socket);
  tmux('set-option', '-t', session, 'detach-on-destroy', 'off');
  for (const client of tmux('list-clients', '-t', session, '-F', '#{client_name}').split('\n').filter(Boolean)) {
    try { tmux('switch-client', '-c', client, '-l'); } catch { /* No prefix-L destination. */ }
  }
  tmux('kill-session', '-t', session);
}

// Use session options, not pane-local format overrides. Only the numeric ID
// is a target. The label is for diagnostics, never a fallback selector.
export function checkSession([socket, id, label, mode, root, selected, launch, policy]: string[]) {
  if (!/^\$\d+$/.test(id)) throw Error('invalid session ID');
  const tmux = tmuxAt(socket);
  const option = (key: string) => tmux('show-options', '-qv', '-t', `${id}:`, `@zipline-${key}`);
  if (option('initializing')) throw Error('session still initializing');
  const marker = option('workspace'), raw = option('sandbox');
  const sandbox = !!raw || marker === '1';
  let expected = sandbox ? '' : tmux('display-message', '-pt', `${id}:`, '#{session_path}');
  if (selected && sandbox && (mode === 'workspace' || mode === 'lab')) {
    const profile = mode === 'lab' ? 'lab' : '';
    if (launch === 'directory') expected = JSON.stringify(describe(root, selected, '', 'directory', policy, profile));
    else {
      const all = contexts(root);
      const matches = all.filter(c => !c.archived && c.trees.has(selected));
      const context = all.some(c => c.path === selected) ? selected : matches.length === 1 ? matches[0].path : '';
      expected = JSON.stringify(describe(root, selected, context, 'repository', 'null', profile));
    }
  }
  switch (sessionDecision(mode, marker, raw, selected, expected)) {
    case 'reuse': return;
    case 'scope': throw Error(`session ${label} has a different scope. Close it with Ctrl-X or select its session row.`);
    case 'mode': {
      const requested = mode === 'lab' ? 'Lab' : mode === 'workspace' ? 'Sandbox' : 'Host';
      const existing = !sandbox ? 'Host' : JSON.parse(raw).profile === 'lab' ? 'Lab' : 'Sandbox';
      throw Error(`session mode conflict for ${label}\n\n  Requested: ${requested}\n  Running:   ${existing}\n\n` +
        `The running session was left unchanged.\nSelect its session row to reconnect in ${existing} mode.\n` +
        `To use ${requested}, save your work, close the session with Ctrl-X, then reopen it.`);
    }
  }
}
