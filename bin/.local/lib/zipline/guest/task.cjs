#!/usr/bin/env node
// Installed only in the orchestrator VM. The host validates every field.
const fs = require('node:fs');
const id = require('node:crypto').randomBytes(12).toString('hex');
const args = process.argv.slice(2);
const prompt = args[0] === 'create' ? fs.readFileSync(0, 'utf8') : '';
const request = Buffer.from(JSON.stringify({ id, args, prompt }) + '\n');
if (request.length > 32768) throw Error('Request too long');
const path = '/run/tasks/' + id;
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function main() {
  for (let i = 0; i < 100 && !fs.existsSync('/run/tasks/requests'); i++) await sleep(100);
  const fd = fs.openSync('/run/tasks/requests', fs.constants.O_WRONLY | fs.constants.O_NONBLOCK);
  try {
    let offset = 0;
    const deadline = Date.now() + 10000;
    while (offset < request.length) {
      try { offset += fs.writeSync(fd, request, offset, request.length - offset); }
      catch (error) {
        if (error.code !== 'EAGAIN' || Date.now() >= deadline) throw error;
        await sleep(50);
      }
    }
  } finally { fs.closeSync(fd); }
  for (let i = 0; i < 3000; i++) {
    if (fs.existsSync(path)) {
      const response = JSON.parse(fs.readFileSync(path, 'utf8'));
      fs.unlinkSync(path);
      if (response.error) throw Error(response.error);
      console.log(JSON.stringify(response.result, null, 2));
      return;
    }
    await sleep(250);
  }
  throw Error('Task request timed out. Check task list before retrying.');
}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
