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

export function piProfile(home: string) {
  const agent = join(home, '.pi/agent');
  const settings = join(agent, 'settings.json');
  let host: Record<string, unknown> | null = {};
  try {
    if (existsSync(settings) && lstatSync(settings).isFile()) host = JSON.parse(readFileSync(settings, 'utf8')) ?? {};
  } catch {
    // Do not log the settings content or reset previously imported defaults.
    console.warn('Zipline: unreadable host Pi preferences; keeping guest settings');
    host = null;
  }
  const defaults: Record<string, string | boolean | number> = {};
  for (const key of preferences) {
    const value = host?.[key];
    if (typeof value === 'string' || typeof value === 'boolean' || typeof value === 'number') defaults[key] = value;
  }
  const files: Record<string, string> = {};
  function include(file: string, name: string) {
    if (!existsSync(file)) return;
    const resolved = realpathSync(file);
    if (resolved !== file && resolved !== join(home, '.dotfiles/pi/.pi/agent', name)) return;
    if (!lstatSync(resolved).isFile()) return;
    files[name] = readFileSync(resolved, 'utf8');
  }
  for (const name of ['AGENTS.md', 'keybindings.json']) include(join(agent, name), name);
  for (const name of extensions) include(join(agent, 'extensions', name), `extensions/${name}`);
  // Discover bundles by SKILL.md, not by name. Prune before descending so
  // unrelated files, nested checkouts and arbitrary symlink targets stay out.
  function collect(dir: string, dest: string, stow: string, inBundle = false, top = true) {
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
export const installPi = readFileSync(new URL('./guest/install-pi.cjs', import.meta.url), 'utf8');
