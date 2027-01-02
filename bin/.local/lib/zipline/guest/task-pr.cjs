#!/usr/bin/env node
const [repo, title] = process.argv.slice(2);
const body = require('node:fs').readFileSync(0, 'utf8');
async function main() {
  const response = await fetch('http://task.internal/pulls', {
    method: 'POST', body: JSON.stringify({ repo, title, body }), redirect: 'error',
  });
  if (!response.ok) throw Error('PR creation failed. Check branch, grant and App configuration.');
  console.log(await response.text());
}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
