import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { createConnection, createServer } from 'node:net';
import { homedir } from 'node:os';
import { test } from 'node:test';
import { promisify } from 'node:util';
import { prefetch } from '../bin/.local/lib/sandbox/npm-prefetch.mjs';

const exec = promisify(execFile);
const sandbox = new URL('../bin/.local/scripts/sandbox', import.meta.url).pathname;
const host = '127.0.0.1';
async function fixture(t) {
    const dir = await mkdtemp(`${homedir()}/test-workspace.`);
    const key = createHash('sha256').update(dir).digest('hex');
    const state = `${homedir()}/.local/state/sandbox/projects/${key}`;
    assert.equal(await stat(state).catch(() => null), null);
    t.after(async () => {
        for (const path of [dir, state]) await rm(path, { recursive: true, force: true });
    });
    await exec('git', ['init', '-q', dir]);
    return { dir, state };
}

test('forward only the requested loopback port, then revoke it', { timeout: 12000 }, async t => {
    const { dir, state } = await fixture(t);
    await exec('python3', ['-ISB', new URL('permission-matrix.py', import.meta.url).pathname, dir]);
    const reservation = createServer().listen(0, host);
    await once(reservation, 'listening');
    const { port } = reservation.address();
    const args = ['--repo', dir, '--workspace', '--forward', String(port)];
    await assert.rejects(exec(sandbox, [...args, '--network', 'host', 'true']), /already in use/);
    await assert.rejects(exec(sandbox, [...args, 'touch', 'ran']), error => {
        assert.ok(error.stderr.includes(`host port 127.0.0.1:${port} is already in use`));
        assert.doesNotMatch(error.stderr, /cannot enforce|sandbox: forwarding/);
        return true;
    });
    assert.equal(await stat(`${dir}/ran`).catch(() => null), null);
    reservation.close();
    await once(reservation, 'close');
    const command = `
        require('node:child_process').execFileSync('python3', ['-ISB', 'matrix.py', 'forwarded'], { stdio: 'inherit' });
        const net = require('node:net');
        net.createServer(s => s.pipe(s)).listen(${port}, '127.0.0.1', () => console.log('ready'));
        process.stdin.resume().on('end', () => process.exit(0));`;
    const child = spawn(sandbox, [...args, 'node', '-e', command], { stdio: ['pipe', 'pipe', 'inherit'] });
    t.after(() => child.kill());
    const exited = once(child, 'exit');
    await Promise.race([once(child.stdout, 'data'), exited.then(() => assert.fail('listener failed'))]);
    // While the bridge is live a sibling pane shares the checkout and cache,
    // not the socket, network namespace or service on this port.
    await exec(sandbox, ['--repo', dir, '--workspace', 'python3', '-ISB', '-c', `
import errno, socket
exec(open('matrix.py').read())
with socket.socket() as s:
    s.settimeout(2)
    assert s.connect_ex(('127.0.0.1', ${port})) == errno.ECONNREFUSED
`, 'shell']);
    for (const role of ['forwarded', 'shell']) {
        assert.ok((await stat(`${state}/workspace/cache/matrix-${role}`)).isFile());
    }
    const socket = createConnection({ host, port });
    t.after(() => socket.destroy());
    socket.write('test');
    assert.equal(String((await once(socket, 'data'))[0]), 'test');
    const closed = once(socket, 'close');
    child.stdin.end();
    assert.equal((await exited)[0], 0);
    await closed;
    const rebound = createServer().listen(port, host);
    await once(rebound, 'listening');
    rebound.close();
});

test('forwarded HTTP serves live checkout edits without sharing host networking', { timeout: 12000 }, async t => {
    const { dir } = await fixture(t);
    const listener = createServer(socket => socket.destroy()).listen(0, host);
    t.after(() => listener.close());
    await once(listener, 'listening');
    const reservation = createServer().listen(0, host);
    await once(reservation, 'listening');
    const { port } = reservation.address();
    reservation.close();
    await once(reservation, 'close');
    const file = `${dir}/index.html`;
    await writeFile(file, 'initial page');
    const command = `
        const probe = require('node:net').connect(${listener.address().port}, '127.0.0.1');
        probe.once('connect', () => process.exit(2));
        probe.once('error', error => {
            if (error.code !== 'ECONNREFUSED') throw error;
            require('node:http').createServer((req, res) => {
                res.end(require('node:fs').readFileSync('index.html'));
            }).listen(${port}, '127.0.0.1', () => console.log('ready'));
        });
        process.stdin.resume().on('end', () => process.exit(0));`;
    const child = spawn(sandbox, ['--repo', dir, '--workspace', '--network', 'host', '--forward', String(port), 'node', '-e', command],
        { stdio: ['pipe', 'pipe', 'inherit'] });
    t.after(() => child.kill());
    const exited = once(child, 'exit');
    await Promise.race([once(child.stdout, 'data'), exited.then(() => assert.fail('HTTP server failed or reached host loopback'))]);
    const page = async () => {
        const response = await fetch(`http://${host}:${port}/`, { signal: AbortSignal.timeout(3000), redirect: 'error' });
        assert.equal(response.status, 200);
        return response.text();
    };
    assert.equal(await page(), 'initial page');
    await writeFile(file, 'live update');
    assert.equal(await page(), 'live update');
    child.stdin.end();
    assert.equal((await exited)[0], 0);
});

test('only verified public npm tarballs seed offline installs', { timeout: 12000 }, async t => {
    const { dir, state } = await fixture(t);
    const cache = createRequire(`${homedir()}/.local/lib/node_modules/npm/package.json`)('cacache');
    const cacheDir = `${state}/workspace/cache/npm/_cacache`;
    await mkdir(`${dir}/package`);
    await writeFile(`${dir}/package/package.json`, JSON.stringify({ name: 'probe', version: '1.0.0' }));
    await exec('tar', ['-czf', 'probe.tgz', 'package'], { cwd: dir });
    const bytes = await readFile(`${dir}/probe.tgz`);
    const integrity = 'sha512-' + createHash('sha512').update(bytes).digest('base64');
    const resolved = 'https://registry.npmjs.org/probe/-/probe-1.0.0.tgz';
    const entry = { version: '1.0.0', resolved, integrity };
    const pkg = { dependencies: { probe: '1.0.0' } };
    const lock = { lockfileVersion: 3, packages: { '': pkg, 'node_modules/probe': entry } };
    await writeFile(`${dir}/package.json`, JSON.stringify(pkg));
    await writeFile(`${dir}/package-lock.json`, JSON.stringify({ lockfileVersion: 3, packages: {} }));
    await exec(sandbox, ['--repo', dir, '--prefetch-npm']);
    await assert.rejects(exec(sandbox, ['--repo', dir, '--prefetch-npm', 'true']));
    entry.resolved = 'https://registry.npmjs.org.example.invalid/probe/-/probe.tgz';
    await assert.rejects(prefetch(lock, cache, cacheDir, () => assert.fail('unexpected fetch')), /only public/);
    entry.resolved = resolved;
    await assert.rejects(prefetch(lock, cache, cacheDir, async () => new Response('wrong bytes')), /integrity/i);
    await prefetch(lock, cache, cacheDir, async (url, options) => {
        assert.equal(url, resolved);
        assert.equal(options.redirect, 'error');
        return new Response(bytes);
    });
    await writeFile(`${dir}/package-lock.json`, JSON.stringify(lock));
    // A previous session can modify persisted files behind cacache's index.
    // Use disposable non-package bytes. Offline installation must fail closed,
    // not install them, and a verified refill should recover the same scope.
    const install = () => exec(sandbox, ['--workspace', '--repo', dir, 'npm', 'ci', '--offline', '--no-audit']);
    const cached = await cache.get.info(cacheDir, resolved);
    assert.equal(cached.integrity, integrity);
    await writeFile(cached.path, 'corrupt fixture');
    await assert.rejects(install(), error => /ENOTCACHED|EINTEGRITY/.test(error.stderr));
    assert.equal(await stat(`${dir}/node_modules/probe/package.json`).catch(() => null), null);
    await cache.rm.content(cacheDir, integrity);
    await prefetch(lock, cache, cacheDir, async () => new Response(bytes));
    await install();
    assert.ok((await stat(`${dir}/node_modules/probe/package.json`)).isFile());
});
