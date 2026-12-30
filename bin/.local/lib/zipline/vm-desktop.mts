import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';

// Launch in the desktop session, not the controller's restricted service.
function openDesktop(url: string) {
  return promisify(execFile)('/usr/bin/systemd-run', [
    '--user', '--quiet', '--collect', '--expand-environment=no', '/usr/bin/xdg-open', url,
  ], { timeout: 5000 });
}

// Only navigation forms emitted by vim-rhubarb, including Markdown line links.
function githubLink(value: string, repos: Set<string>) {
  const match = /^https:\/\/github\.com\/([\w.-]+\/[\w.-]+)(\/[^?#]*)?(?:\?plain=1)?(?:#L\d+(?:-L\d+)?)?$/.exec(value);
  if (!match || /\s/.test(value) || !repos.has(match[1].toLowerCase())) return false;
  const path = match[2] || '/';
  if (path === '/') return true;
  if (!/^\/(?:tree|blob|commit|commits|releases\/tag)\/.+/.test(path)) return false;
  return path.slice(1).split('/').every(part => {
    const name = decodeURIComponent(part);
    return name && name !== '.' && name !== '..' && !/[\p{Cc}/\\%]/u.test(name);
  });
}

type SendText = (value: string) => Promise<unknown>;
export function browserHook(sources: { repo: string }[], launch: SendText = openDesktop) {
  const repos = new Set(sources.map(source => source.repo.toLowerCase()));
  return textPost('http://browser.internal/open', 4096, 2000, value => githubLink(value, repos), launch);
}

// wl-copy forks to serve the selection. Don't leave output pipes open in that child.
export function copyText(text: string) {
  return new Promise<void>((resolve, reject) => {
    const child = spawn('/usr/bin/wl-copy', ['--type', 'text/plain;charset=utf-8'], {
      stdio: ['pipe', 'ignore', 'ignore'], timeout: 2000,
    });
    child.on('error', reject);
    child.on('exit', code => code === 0 ? resolve() : reject(new Error('Clipboard write failed')));
    child.stdin.on('error', reject);
    child.stdin.end(text);
  });
}

export function clipboardHook(attached: () => boolean, copy: SendText = copyText) {
  return textPost('http://clipboard.internal/copy', 1024 * 1024, 150,
    value => value.length > 0 && !value.includes('\0'), async value => {
      if (!attached()) throw new Error('No attached client');
      await copy(value);
    });
}

function textPost(endpoint: string, limit: number, interval: number, valid: (text: string) => boolean, send: SendText) {
  let next = 0;
  return async (request: Request) => {
    if (request.url !== endpoint || request.method !== 'POST' || !request.body) {
      return new Response(null, { status: 403 });
    }
    let value;
    try {
      const body = [];
      let size = 0;
      for await (const chunk of request.body) {
        size += chunk.length;
        if (size > limit) return new Response(null, { status: 413 });
        body.push(chunk);
      }
      value = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(Buffer.concat(body));
      if (!valid(value)) return new Response(null, { status: 403 });
    } catch {
      return new Response(null, { status: 400 });
    }
    const now = performance.now();
    if (now < next) return new Response(null, { status: 429 });
    next = now + interval;
    try {
      await send(value);
      return new Response(null, { status: 204 });
    } catch {
      return new Response(null, { status: 502 });
    }
  };
}
