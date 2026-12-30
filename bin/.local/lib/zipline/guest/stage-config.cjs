const fs = require('node:fs');
const path = require('node:path');
const files = JSON.parse(fs.readFileSync(0, 'utf8'));
const root = '/run/zipline-config';
fs.rmSync(root, { recursive: true, force: true });
fs.mkdirSync(root);
for (const [name, text] of Object.entries(files)) {
  const file = path.join(root, name);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text);
}
