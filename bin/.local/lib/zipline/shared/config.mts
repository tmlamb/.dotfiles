// Trusted shell configuration can define hooks and arrays. Only scalar
// policy values cross this boundary; never evaluate a serialized config.
export function sessionEditor([backend, network, mode, editor, agent, port, root]: string[]) {
  if (backend !== 'vm' || network !== 'none') throw Error('remove obsolete ZIPLINE_SANDBOX_BACKEND and ZIPLINE_SANDBOX_NETWORK settings; use Ctrl-E for permissions');
  const sandboxed = mode === 'workspace' || mode === 'lab';
  if (mode !== 'false' && !sandboxed) throw Error('ZIPLINE_SANDBOX must be false, workspace or lab');
  if (sandboxed) {
    if (editor && !['vim', 'nvim'].includes(editor)) throw Error('workspace editor must be nvim or vim');
    if (!/^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$/.test(agent)) throw Error('sandbox agent must be a single executable name');
  }
  if (port && !sandboxed) throw Error('port forwarding requires a sandboxed workspace');
  if (port && !validPort(port)) throw Error('invalid workspace port');
  if (!root.startsWith('/') || /[\x00-\x1f\x7f]/.test(root)) throw Error('ZIPLINE_WORKSPACES must be an absolute path');
  return editor || (sandboxed ? 'nvim' : 'vim');
}

export function validPort(value: unknown): value is string {
  return typeof value === 'string' && /^[1-9][0-9]{3,4}$/.test(value) && +value >= 1024 && +value <= 65535;
}
