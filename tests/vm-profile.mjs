import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { gitPreferences } from '../bin/.local/lib/zipline/vm-profile.mts';

function fixture(t) {
  const home = mkdtempSync(join(tmpdir(), 'vm-config.'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  return home;
}

test('stowed Git identity and exact Delta choices round-trip without unrelated host config', t => {
  const home = fixture(t);
  mkdirSync(join(home, '.dotfiles/git'), { recursive: true });
  symlinkSync('.dotfiles/git/.gitconfig', join(home, '.gitconfig'));
  writeFileSync(join(home, 'included'), '[user]\nname = private\n');
  writeFileSync(join(home, '.dotfiles/git/.gitconfig'), String.raw`
[user]
  name = "Jane \"J\" #1; \\Dev"
  email = user@example.invalid
  signingKey = private
[push]
  autoSetupRemote = true
[branch]
  autoSetupMerge = true
[merge]
  conflictStyle = zdiff3
[pull]
  ff = only
[core]
  pager = delta
  hooksPath = private
  sshCommand = private
[interactive]
  diffFilter = delta --color-only
[delta]
  navigate = true
  dark = true
  pager = private
[credential]
  helper = !private
[http]
  extraHeader = private
[alias]
  run = !private
[include]
  path = ${home}/included
`);
  const input = gitPreferences(home);
  const actual = execFileSync('git', ['config', '--file', '-', '--no-includes', '--list'], { input, encoding: 'utf8' });
  assert.deepEqual(actual.trim().split('\n'), [
    'user.name=Jane "J" #1; \\Dev', 'user.email=user@example.invalid', 'push.autosetupremote=true',
    'branch.autosetupmerge=true', 'merge.conflictstyle=zdiff3', 'pull.ff=only', 'core.pager=delta',
    'interactive.difffilter=delta --color-only', 'delta.navigate=true', 'delta.dark=true',
  ].sort());
});

test('Git configuration ignores foreign links and nonliteral commands and rejects malformed input', t => {
  const home = fixture(t);
  const file = join(home, '.gitconfig');
  assert.equal(gitPreferences(home), '');
  writeFileSync(join(home, 'other'), '[user]\nname = private\n');
  symlinkSync('other', file);
  assert.equal(gitPreferences(home), '');
  rmSync(file);
  writeFileSync(file, '[core]\npager = delta\npager = "delta; private"\n[interactive]\ndiffFilter = delta --color-only | private\n');
  assert.equal(gitPreferences(home), '');
  for (const input of ['[bad', '[user]\nname = "Jane\\n[credential]"', '[pull]\nff = invalid']) {
    writeFileSync(file, input);
    assert.throws(() => gitPreferences(home));
  }
});
