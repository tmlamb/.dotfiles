const fs = require('node:fs');
const path = require('node:path');
const { defaults, files } = JSON.parse(fs.readFileSync(0, 'utf8'));
const agent = path.join(require('node:os').homedir(), '.pi/agent');
fs.mkdirSync(agent, { recursive: true });
for (const [name, text] of Object.entries(files)) {
  const target = '/run/agent/' + name;
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, text, { mode: name.endsWith('.sh') ? 0o700 : 0o600 });
}
for (const name of ['AGENTS.md', 'keybindings.json']) {
  const link = path.join(agent, name);
  if (files[name] && !fs.lstatSync(link, { throwIfNoEntry: false })) {
    fs.symlinkSync('/run/agent/' + name, link);
  }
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
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
  fs.renameSync(tmp, file);
}
