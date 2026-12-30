// Overlay editable dotfiles on the offline tool bundle. Never source host
// shell files, follow links, or copy the rest of ~/.config into a guest.
import { lstatSync, readFileSync, readdirSync, realpathSync } from 'node:fs';
import { resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

// Git parses one trusted file, without host repository discovery, includes,
// or inherited Git settings. Command slots can select these exact built-ins,
// never an arbitrary host shell fragment, executable path, or extra flag.
const commands = new Map([['core.pager', 'delta'], ['interactive.difffilter', 'delta --color-only']]);
const boolean = ['true', 'yes', 'on', '1', 'false', 'no', 'off', '0'];
const preferences = new Map([
  ['user.name', null], ['user.email', null],
  ['push.autosetupremote', boolean],
  ['branch.autosetupmerge', [...boolean, 'always', 'inherit', 'simple']],
  ['merge.conflictstyle', ['merge', 'diff3', 'zdiff3']],
  ['pull.ff', [...boolean, 'only']],
  ['delta.navigate', boolean], ['delta.dark', boolean],
]);

export function gitPreferences(home: string) {
  const file = resolve(home, '.gitconfig');
  if (!lstatSync(file, { throwIfNoEntry: false })) return '';
  const source = realpathSync(file);
  if (source !== file && source !== resolve(home, '.dotfiles/git/.gitconfig')) return '';
  if (!lstatSync(source).isFile()) return '';
  const pattern = `^(${[...preferences.keys(), ...commands.keys()].join('|').replaceAll('.', '[.]')})$`;
  const result = spawnSync('/usr/bin/git', ['config', '--file', '-', '--no-includes', '--null', '--get-regexp', pattern], {
    cwd: '/', env: { GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: '/dev/null' },
    input: readFileSync(source), encoding: 'utf8', timeout: 3000,
  });
  if (result.status === 1) return ''; // No matching keys.
  if (result.status !== 0) throw new Error('Cannot parse host Git preferences');
  const selected = new Map<string, string>();
  for (const entry of result.stdout.split('\0')) {
    if (!entry) continue;
    const [key, value = 'true', ...extra] = entry.split('\n');
    if (commands.has(key)) {
      const command = commands.get(key);
      if (!extra.length && value === command) selected.set(key, command);
      else selected.delete(key);
      continue;
    }
    if (!preferences.has(key)) continue;
    const allowed = preferences.get(key);
    if (extra.length || !value.trim() || /[\x00-\x1f\x7f]/.test(value) ||
        (allowed && !allowed.includes(value.toLowerCase()))) throw new Error(`Invalid Git preference: ${key}`);
    selected.set(key, allowed ? value.toLowerCase() : value);
  }
  // Only printable single-line strings reach here. Quoting protects literal
  // backslashes, quotes, whitespace and comment characters in author names.
  let config = '';
  // Reordering sections should not trigger another profile installation.
  for (const key of [...selected.keys()].sort()) {
    const value = selected.get(key);
    const [section, name] = key.split('.');
    config += `[${section}]\n\t${name} = ${JSON.stringify(value)}\n`;
  }
  return config;
}

export function personalConfig(repo = resolve(import.meta.dirname, '../../../..'), home = process.env.HOME!) {
  const files: Record<string, string> = { gitconfig: gitPreferences(home), alias: '', zshrc: '', 'nvim/init.lua': '' };
  function include(source: string, name: string) {
    const file = resolve(repo, source);
    const stat = lstatSync(file, { throwIfNoEntry: false });
    if (!stat?.isFile() || realpathSync(file) !== file) return;
    files[name] = readFileSync(file, 'utf8');
  }
  include('zsh/.zshrc', 'zshrc');
  include('personal/.config/personal/alias', 'alias');
  for (const name of ['.zshrc', 'p10k.zsh']) include(resolve(import.meta.dirname, 'profile', name), name);
  // Read the Stow source directly, just like .zshrc. A standalone wizard
  // file is also supported, but never follow a redirected home symlink.
  files['host-p10k.zsh'] = '';
  include('zsh/.p10k.zsh', 'host-p10k.zsh');
  include(resolve(home, '.p10k.zsh'), 'host-p10k.zsh');
  const nvim = 'nvim/.config/nvim';
  include(`${nvim}/init.lua`, 'nvim/init.lua');
  function lua(dir: string) {
    const path = resolve(repo, nvim, dir);
    if (!lstatSync(path, { throwIfNoEntry: false })?.isDirectory() || realpathSync(path) !== path) return;
    for (const entry of readdirSync(path, { withFileTypes: true })) {
      if (entry.name.startsWith('.')) continue;
      const name = `${dir}/${entry.name}`;
      if (entry.isDirectory()) lua(name);
      else if (entry.isFile() && name.endsWith('.lua') && name !== 'lua/tom/lazy/copilot.lua') {
        include(`${nvim}/${name}`, `nvim/${name}`);
      }
    }
  }
  if (files['nvim/init.lua']) {
    lua('lua');
    lua('lsp');
  }
  return Buffer.from(JSON.stringify(files));
}

// Guest only. Replace the managed Lua tree as a unit so removed modules don't
// linger. Keep native parsers, plugin sources and their lockfile together.
export const stageConfig = readFileSync(new URL('./guest/stage-config.cjs', import.meta.url), 'utf8');

// Shared by boot and live refresh. Check syntax, not plugin behavior. Keep
// validation non-interactive and never execute the incoming configuration.
const applyConfig = readFileSync(new URL('./guest/apply-config', import.meta.url), 'utf8');

// The boot profile stays mounted read-only. Only swap the lightweight
// configuration under /run, never the software or a running application's state.
export function configScript(name: 'activate-config' | 'refresh-config' | 'install-software') {
  const script = readFileSync(new URL(`./guest/${name}`, import.meta.url), 'utf8');
  return `apply_config() {\n${applyConfig}\n}\n${script}`;
}
export const activateConfig = configScript('activate-config');
