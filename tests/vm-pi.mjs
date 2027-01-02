import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { piProfile } from '../bin/.local/lib/zipline/vm-pi.mts';

test('VM Pi profile selects named resources and primitive preferences, never login or trust data', t => {
  const home = mkdtempSync(join(tmpdir(), 'vm-pi.'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const put = (name, text) => {
    const path = join(home, name);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, text);
  };
  for (const name of ['auth.json', 'trust.json', 'models-store.json', 'sessions/example.jsonl', 'extensions/extra.ts']) {
    put(`.pi/agent/${name}`, 'secret');
  }
  put('.pi/agent/settings.json', JSON.stringify({ defaultProvider: 'fixture', defaultModel: 'model',
    hideThinkingBlock: false, shellCommandPrefix: 'secret', packages: ['secret'], extensions: ['secret'],
    theme: { nested: 'secret' }, apiKey: 'secret' }));
  const bindings = JSON.stringify({ 'tui.altScreen.halfPageUp': 'ctrl+u', 'tui.altScreen.halfPageDown': 'ctrl+d' });
  put('.dotfiles/pi/.pi/agent/keybindings.json', bindings);
  symlinkSync(join(home, '.dotfiles/pi/.pi/agent/keybindings.json'), join(home, '.pi/agent/keybindings.json'));
  put('.pi/agent/extensions/zipline.ts', 'indicator');
  put('.agents/skills/expo-router/SKILL.md', 'skill');
  put('.agents/skills/teach/SKILL.md', 'teach');
  put('.agents/skills/teach/MISSION-FORMAT.md', 'mission');
  put('.agents/skills/expo-router/.hidden/token.md', 'secret');
  put('.agents/skills/expo-router/credentials.json', 'secret');
  put('.agents/skills/new-skill/SKILL.md', 'new');
  put('.agents/skills/new-skill/scripts/run.mjs', 'script');
  put('.agents/skills/new-skill/node_modules/pkg/readme.md', 'secret');
  put('.agents/skills/not-a-skill/private.md', 'secret');
  put('.pi/agent/skills/group/another/SKILL.md', 'another');
  put('.pi/agent/skills/standalone.md', 'standalone');
  put('external/SKILL.md', 'secret');
  symlinkSync(join(home, 'external'), join(home, '.agents/skills/unsafe'));
  const stowed = '.dotfiles/pi/.pi/agent/skills/stowed/SKILL.md';
  put(stowed, 'linked');
  mkdirSync(join(home, '.pi/agent/skills/stowed'));
  symlinkSync(join(home, stowed), join(home, '.pi/agent/skills/stowed/SKILL.md'));
  symlinkSync(join(home, '.pi/agent/auth.json'), join(home, '.agents/skills/expo-router/link.md'));
  const result = piProfile(home);
  assert.deepEqual(result.defaults, { defaultProvider: 'fixture', defaultModel: 'model', hideThinkingBlock: false });
  assert.deepEqual(result.files, {
    'keybindings.json': bindings,
    'extensions/zipline.ts': 'indicator', 'skills/expo-router/SKILL.md': 'skill',
    'skills/teach/SKILL.md': 'teach', 'skills/teach/MISSION-FORMAT.md': 'mission',
    'skills/new-skill/SKILL.md': 'new', 'skills/new-skill/scripts/run.mjs': 'script',
    'pi-skills/group/another/SKILL.md': 'another', 'pi-skills/standalone.md': 'standalone',
    'pi-skills/stowed/SKILL.md': 'linked',
  });
  put('.pi/agent/settings.json', '{invalid');
  assert.equal(piProfile(home).defaults, null);
});
