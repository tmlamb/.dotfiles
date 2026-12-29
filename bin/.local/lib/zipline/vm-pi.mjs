// Explicit inputs only. No host Pi home, auth, model store, project trust,
// npm packages, arbitrary extensions or session transcripts in the guest.
import { existsSync, lstatSync, readFileSync, readdirSync, realpathSync } from 'node:fs';
import { join } from 'node:path';

export const brokerSocket = `${process.env.XDG_RUNTIME_DIR}/pi-broker.sock`;
const preferences = ['defaultProvider', 'defaultModel', 'defaultThinkingLevel', 'theme',
  'quietStartup', 'tuiMode', 'fullscreenExitOutput', 'fullscreenScrollbar',
  'fullscreenCopyOnSelect', 'fullscreenWheelScrollLines', 'editorPaddingX', 'outputPad',
  'autocompleteMaxVisible', 'showHardwareCursor', 'hideThinkingBlock', 'collapseChangelog',
  'enableSkillCommands', 'steeringMode', 'followUpMode', 'doubleEscapeAction', 'treeFilterMode'];
const extensions = ['zipline.ts', 'mentor/index.ts', 'mentor/git.ts', 'mentor/prompt.md',
  'plan-mode/index.ts', 'plan-mode/utils.ts'];

export function piProfile(home) {
  const agent = join(home, '.pi/agent');
  const settings = join(agent, 'settings.json');
  let host = {};
  try {
    if (existsSync(settings) && lstatSync(settings).isFile()) host = JSON.parse(readFileSync(settings, 'utf8')) ?? {};
  } catch {
    // Do not log the settings content or reset previously imported defaults.
    console.warn('Zipline: unreadable host Pi preferences; keeping guest settings');
    host = null;
  }
  const defaults = {};
  for (const key of preferences) {
    if (['string', 'boolean', 'number'].includes(typeof host?.[key])) defaults[key] = host[key];
  }
  const files = {};
  function include(file, name) {
    if (!existsSync(file)) return;
    const resolved = realpathSync(file);
    if (resolved !== file && resolved !== join(home, '.dotfiles/pi/.pi/agent', name)) return;
    if (!lstatSync(resolved).isFile()) return;
    files[name] = readFileSync(resolved, 'utf8');
  }
  include(join(agent, 'AGENTS.md'), 'AGENTS.md');
  for (const name of extensions) include(join(agent, 'extensions', name), `extensions/${name}`);
  // Discover bundles by SKILL.md, not by name. Prune before descending so
  // unrelated files, nested checkouts and arbitrary symlink targets stay out.
  function collect(dir, dest, stow, inBundle = false, top = true) {
    if (!existsSync(dir)) return;
    const resolved = realpathSync(dir);
    if (resolved !== dir && resolved !== stow) return;
    if (!lstatSync(resolved).isDirectory()) return;
    const entries = [];
    for (const entry of readdirSync(resolved, { withFileTypes: true })) {
      const { name } = entry;
      if (name.startsWith('.') || name === 'node_modules') continue;
      let path = join(resolved, name);
      if (entry.isSymbolicLink()) {
        if (!existsSync(path) || realpathSync(path) !== join(stow, name)) continue;
        path = join(stow, name);
      }
      entries.push({ name, path, item: entry.isSymbolicLink() ? lstatSync(path) : entry });
    }
    const bundle = inBundle || entries.some(({ name, item }) => name === 'SKILL.md' && item.isFile());
    for (const { name, path, item } of entries) {
      const target = `${dest}/${name}`;
      if (item.isDirectory()) {
        collect(path, target, join(stow, name), bundle, false);
      } else if (item.isFile() && ((top && name.endsWith('.md')) ||
          (bundle && (/\.(md|js|mjs|ts|py|sh|yaml|yml|txt)$/.test(name) || name === 'package.json')))) {
        include(path, target);
      }
    }
  }
  collect(join(agent, 'skills'), 'pi-skills', join(home, '.dotfiles/pi/.pi/agent/skills'));
  collect(join(home, '.agents/skills'), 'skills', join(home, '.dotfiles/agents/.agents/skills'));
  return { defaults: host ? defaults : null, files };
}

// Executed inside the VM. Refresh runtime resources on boot, not on each
// pane launch. Host preferences win; leave other guest settings and state alone.
export const installPi = `
const fs = require('node:fs');
const path = require('node:path');
const { defaults, files } = JSON.parse(fs.readFileSync(0, 'utf8'));
const agent = '/root/.pi/agent';
fs.mkdirSync(agent, { recursive: true });
for (const [name, text] of Object.entries(files)) {
  const target = '/run/agent/' + name;
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, text, { mode: name.endsWith('.sh') ? 0o700 : 0o600 });
}
if (files['AGENTS.md'] && !fs.lstatSync(agent + '/AGENTS.md', { throwIfNoEntry: false })) {
  fs.symlinkSync('/run/agent/AGENTS.md', agent + '/AGENTS.md');
}
if (!defaults) process.exit(0);
function read(file) {
  const stat = fs.lstatSync(file, { throwIfNoEntry: false });
  if (!stat) return {};
  if (!stat.isFile()) throw new Error('Expected regular settings file');
  const value = JSON.parse(fs.readFileSync(file, 'utf8'));
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('Invalid settings');
  return value;
}
const saved = agent + '/.zipline-defaults.json';
const settings = agent + '/settings.json';
let previous, current;
try { previous = read(saved); current = read(settings); }
catch { console.warn('Zipline: leaving malformed guest Pi settings unchanged'); process.exit(0); }
for (const key of new Set([...Object.keys(previous), ...Object.keys(defaults)])) {
  if (Object.hasOwn(defaults, key)) current[key] = defaults[key];
  else delete current[key];
}
for (const [file, data] of [[settings, current], [saved, defaults]]) {
  const tmp = file + '.' + require('node:crypto').randomUUID();
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + '\\n', { flag: 'wx', mode: 0o600 });
  fs.renameSync(tmp, file);
}
`;
