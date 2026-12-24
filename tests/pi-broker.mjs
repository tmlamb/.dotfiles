// Private socket, disposable checkout and a fake host runtime. Never use a real provider.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { constants, mkdtemp, open, readdir, readFile, rm, stat, writeFile } from 'node:fs/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { request } from 'node:http';
import { homedir } from 'node:os';
import { text } from 'node:stream/consumers';
import { test } from 'node:test';
import { promisify } from 'node:util';
import { createBrokerServer } from '../pi-broker/.local/lib/pi-broker/server.mjs';

const exec = promisify(execFile);
const cost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
const usage = { ...cost, totalTokens: 0, cost: { ...cost, total: 0 } };
const model = { id: 'fixture', provider: 'openai-codex', name: 'Fixture', reasoning: true,
    contextWindow: 128000, maxTokens: 8192, cost, input: ['text'], api: 'host-only',
    baseUrl: 'https://secret.invalid', headers: { Authorization: 'secret' } };
const call = { type: 'toolCall', id: 'abc123', name: 'bash', arguments: {
    command: `set -eu
        grep -qxF '{}' /var/lib/pi-agent/auth.json
        test -S /run/agent/pi-broker.sock
        test "$PI_SANDBOX_NETWORK" = none
        [[ ! -v TMUX && ! -v TMUX_PANE && ! -e ${homedir()}/.pi/agent/auth.json ]]
        if [[ -v ZIPLINE_UNREAD ]]; then test -p /run/agent/zipline-unread; fi
        if [[ -f dep/package.json ]]; then
            python3 -ISB matrix.py pi
            npm install --offline --install-links --no-fund --no-audit
            test -f lifecycle-ok
        fi
        cd /opt/pi-profile
        test ! -e auth.json && test ! -e sessions || exit 1
        jq -e 'has("httpProxy") or has("shellCommandPrefix") or has("apiKey") or has("auth") | not' preferences.json
        for entry in preferences.json extensions/*; do
            [[ ! -e $entry || ! -w $entry ]] || exit 1
        done
        echo sandbox-ok`,
} };

async function* fakeStream(messages, signal, tool = call) {
    const hasResult = messages.some(m => m.role === 'toolResult');
    const content = hasResult ? [{ type: 'text', text: 'completed ✓' }] : [tool];
    const stopReason = hasResult ? 'stop' : 'toolUse';
    const partial = { role: 'assistant', content, usage, api: model.api, provider: model.provider,
        model: model.id, stopReason, timestamp: Date.now(), diagnostics: ['secret'] };
    yield { type: 'start', partial };
    if (hasResult) {
        yield { type: 'text_start', contentIndex: 0, partial };
        yield { type: 'text_delta', contentIndex: 0, delta: content[0].text, partial };
        yield { type: 'text_end', contentIndex: 0, content: content[0].text, partial };
    } else {
        yield { type: 'toolcall_start', contentIndex: 0, partial };
        yield { type: 'toolcall_delta', contentIndex: 0, delta: JSON.stringify(tool.arguments), partial };
        yield { type: 'toolcall_end', contentIndex: 0, toolCall: tool, partial };
    }
    yield { type: 'done', reason: stopReason, message: partial };
}

test('broker pressure', { timeout: 15000 }, async t => {
    const dir = await mkdtemp('/tmp/broker-pressure.');
    const socketPath = `${dir}/broker.sock`;
    const body = { provider: model.provider, id: model.id, messages: [{ role: 'user', content: 'hello' }] };
    const json = JSON.stringify(body);
    let calls = 0;
    let stream = fakeStream;
    const server = createBrokerServer({
        getAvailableSnapshot: () => [model],
        streamSimple(_, context, { signal }) {
            calls++;
            return stream(context.messages, signal);
        },
    });
    t.after(async () => {
        server.close();
        server.closeAllConnections();
        await rm(dir, { recursive: true, force: true });
    });
    server.listen(socketPath);
    await once(server, 'listening');

    function upload(type = 'application/json') {
        return request({ socketPath, path: '/stream', method: 'POST', agent: false,
            headers: { 'Content-Type': type }, signal: t.signal });
    }
    async function post(data = json, type = 'application/json', padding = 0) {
        const req = upload(type);
        const response = once(req, 'response');
        if (padding) {
            // Chunked, valid JSON with trailing whitespace. Neither a declared
            // length nor a parse error can stand in for counting received bytes.
            req.write(data);
            const spaces = Buffer.alloc(65536, 32);
            while (padding > 0) {
                const chunk = spaces.subarray(0, padding);
                if (!req.write(chunk)) await once(req, 'drain');
                padding -= chunk.length;
            }
            req.end();
        } else req.end(data);
        return (await response)[0];
    }

    await t.test('bad input and oversized uploads never reach inference', async () => {
        for (const [data, type, status] of [
            ['{"secret":', 'application/json', 400], ['null', 'application/json', 400],
            [json, 'text/plain', 415],
            ...[{ messages: [null] }, { messages: [] }, { messages: [{ role: 'unknown' }] },
                { reasoning: 'unknown' }, { maxTokens: model.maxTokens + 1 }, { temperature: -1 }]
                .map(extra => [JSON.stringify({ ...body, ...extra }), 'application/json', 400]),
        ]) {
            const res = await post(data, type);
            assert.equal(res.statusCode, status);
            assert.equal(await text(res), '');
        }
        const padding = 32 * 1024 * 1024 - Buffer.byteLength(json);
        const rejected = await post(json, 'application/json', padding + 1);
        assert.equal(rejected.statusCode, 413);
        assert.equal(rejected.headers.connection, 'close');
        assert.equal(await text(rejected), '');
        assert.equal(calls, 0);
        const accepted = await post(json, 'application/json', padding);
        assert.equal(accepted.statusCode, 200);
        assert.match(await text(accepted), /"type":"done"/);
        assert.equal(calls, 1);
    });

    await t.test('disconnect during upload or before the first frame releases the request', async () => {
        const before = calls;
        const incoming = once(server, 'request');
        const partial = upload();
        const reset = once(partial, 'error');
        partial.write(json); // valid JSON but no end of the HTTP body
        const [, response] = await incoming;
        const closed = once(response, 'close');
        partial.destroy();
        await Promise.all([reset, closed]);
        assert.equal(calls, before);

        const started = Promise.withResolvers();
        const cancelled = Promise.withResolvers();
        stream = async function* (_, signal) {
            started.resolve();
            await once(signal, 'abort');
            cancelled.resolve();
        };
        const pending = upload();
        const disconnected = once(pending, 'error');
        pending.end(json);
        await started.promise;
        pending.destroy();
        await Promise.all([disconnected, cancelled.promise]);
        assert.equal(calls, before + 1);
    });

    await t.test('provider diagnostics stay private on errors and exceptions', async () => {
        for (const [detail, message] of [
            ['401', 'Check provider login on the host'], ['429', 'Provider rate limit exceeded'],
            ['prompt is too long', 'context_length_exceeded'], ['unexpected', 'Host model request failed'],
        ]) {
            stream = async function* () {
                yield { type: 'error', reason: 'error', error: { errorMessage: `${detail}: secret` } };
            };
            assert.deepEqual(JSON.parse(await text(await post())), { type: 'error', reason: 'error', message });
        }
        stream = () => { throw new Error('secret'); };
        const failed = await post();
        assert.equal(failed.statusCode, 502);
        assert.equal(await text(failed), '');
        stream = async function* () {
            yield { type: 'start', partial: { diagnostics: ['secret'] } };
            throw new Error('secret');
        };
        assert.equal(await text(await post()), '{"type":"start"}\n');
    });

    await t.test('slow readers pause delivery; draining or cancelling releases the stream', async () => {
        const delta = 'x'.repeat(64 * 1024);
        const limit = 128;
        for (const cancel of [false, true]) {
            let produced = 0;
            const closed = Promise.withResolvers();
            stream = async function* (_, signal) {
                try {
                    while (produced < limit) {
                        produced++;
                        yield { type: 'text_delta', contentIndex: 0, delta };
                    }
                    yield { type: 'done', reason: 'stop', message: { role: 'assistant', content: [] } };
                } finally { closed.resolve(signal.aborted); }
            };
            const slow = await post();
            // Leave the HTTP response unread until the Unix socket fills.
            let paused;
            do {
                paused = produced;
                await delay(30);
            } while (paused !== produced);
            assert.ok(paused > 0 && paused < limit, `produced ${paused} frames`);
            stream = fakeStream;
            assert.match(await text(await post()), /"type":"done"/);
            assert.equal(produced, paused);
            if (cancel) slow.destroy();
            else {
                const lines = (await text(slow)).trimEnd().split('\n');
                assert.equal(lines.length, limit + 1);
                assert.equal(JSON.parse(lines.at(-1)).type, 'done');
            }
            assert.equal(await closed.promise, cancel);
            assert.equal(produced, cancel ? paused : limit);
        }
    });
});

test('broker boundary and real Pi tool round trips', { timeout: 45000 }, async t => {
    const runtime = await mkdtemp(`${homedir()}/broker-test.`);
    const dir = `${runtime}/checkout`;
    const state = `${homedir()}/.local/state/sandbox/projects/${createHash('sha256').update(dir).digest('hex')}`;
    assert.equal(await stat(state).catch(() => null), null);
    const socketPath = `${runtime}/pi-broker.sock`;
    const calls = [];
    let stream = fakeStream;
    const server = createBrokerServer({
        getAvailableSnapshot: () => [model, { ...model, provider: 'another-provider' }],
        streamSimple(selected, context, options) {
            calls.push({ selected, context, options });
            return stream(context.messages, options.signal);
        },
    });
    t.after(async () => {
        server.close();
        server.closeAllConnections();
        await rm(runtime, { recursive: true, force: true });
        await rm(state, { recursive: true, force: true });
    });
    await exec('git', ['init', '-q', dir]);
    await exec('python3', ['-ISB', new URL('permission-matrix.py', import.meta.url).pathname, dir]);
    await writeFile(`${runtime}/matrix-private`, 'canary');
    await exec('mkdir', [`${dir}/dep`]);
    await writeFile(`${dir}/package.json`, JSON.stringify({ dependencies: { probe: 'file:dep' } }));
    await writeFile(`${dir}/dep/package.json`, JSON.stringify({ name: 'probe', version: '1.0.0', scripts: {
        postinstall: 'test ! -e /run/user && test ! -e /opt/workspace && touch ../../lifecycle-ok',
    } }));
    server.listen(socketPath);
    await once(server, 'listening');
    async function send(path, payload) {
        const req = request({ socketPath, path, method: payload ? 'POST' : 'GET',
            headers: { 'Content-Type': 'application/json' } });
        req.end(JSON.stringify(payload));
        const [res] = await once(req, 'response');
        return res;
    }
    const catalog = await text(await send('/models'));
    assert.doesNotMatch(catalog, /secret|baseUrl|headers/);
    assert.match(catalog, /another-provider/);
    const body = { provider: model.provider, id: model.id, messages: [{ role: 'user', content: 'hello' }] };
    for (const extra of [{ id: 'unknown' }, { headers: {} }, { baseUrl: 'http://localhost' }, { env: {} }, { apiKey: 'x' }]) {
        const res = await send('/stream', { ...body, ...extra });
        assert.equal(res.statusCode, 400);
        res.resume();
    }
    assert.equal(calls.length, 0);
    const launcher = new URL('../bin/.local/scripts/sandbox', import.meta.url).pathname;
    function printTurn(network = 'none') {
        // Only the explicitly injected broker extension is needed for this turn.
        const flags = network === 'host' ? ['--no-extensions', '--no-skills', '--no-prompt-templates'] : [];
        const child = exec(launcher, ['--network', network, '--broker', 'pi', ...flags, '--no-session', '--provider', model.provider,
            '--model', model.id, '--tools', 'bash', '-p', 'test'], {
            cwd: dir, env: { ...process.env, XDG_RUNTIME_DIR: runtime, MATRIX_SECRET: 'canary', NPM_TOKEN: 'canary' }, timeout: 10000,
        });
        child.child.stdin.end();
        return child;
    }
    const { stdout } = await printTurn();
    assert.match(stdout, /completed ✓/);
    assert.match(JSON.stringify(calls[1].context.messages.find(m => m.role === 'toolResult')), /sandbox-ok/);
    for (const root of [dir, `${state}/agent`, `${state}/home`, `${state}/cache`]) {
        assert.ok((await stat(`${root}/matrix-pi`)).isFile());
    }
    assert.ok((await stat(`${dir}/lifecycle-ok`)).isFile());
    assert.equal(calls.length, 2);
    assert.equal(calls[0].selected, model);
    await t.test('Networked Pi uses the private fake provider and the same checkout state', async () => {
        // No registry calls, package scripts or external connectivity probes.
        // The namespace identity in matrix.py distinguishes host networking.
        const probe = { ...call, arguments: { command: `set -eu
            grep -qxF '{}' /var/lib/pi-agent/auth.json
            test -f /var/cache/agent/matrix-pi
            python3 -ISB matrix.py pi-networked
            echo networked-matrix-ok` } };
        stream = (messages, signal) => fakeStream(messages, signal, probe);
        try {
            const { stdout } = await printTurn('host');
            assert.match(stdout, /completed ✓/);
            assert.equal(calls.length, 4);
            assert.equal(calls[2].selected, model);
            const result = calls[3].context.messages.find(m => m.role === 'toolResult');
            assert.match(JSON.stringify(result), /networked-matrix-ok/);
            for (const root of [dir, `${state}/agent`, `${state}/home`, `${state}/cache`]) {
                assert.ok((await stat(`${root}/matrix-pi-networked`)).isFile());
            }
        } finally {
            stream = fakeStream;
        }
    });
    await t.test('interactive Pi, isolated unread indicators and recovery', async () => {
        // Exercise actual TUI events without relying on a particular user's prompts.
        const extension = `${dir}/probe.mjs`;
        await writeFile(extension, `
            import { writeFileSync } from 'node:fs';
            export default function (pi) {
                const size = () => writeFileSync('size', process.stdout.columns + 'x' + process.stdout.rows);
                pi.on('session_start', () => { size(); process.stdout.on('resize', size); });
                pi.registerCommand('probe-dialog', { handler: async (_, ctx) => {
                    await ctx.ui.confirm('Test prompt', 'Dismiss this dialog');
                }});
                pi.registerCommand('probe-crash', { handler: async () => process.kill(process.pid, 'SIGKILL') });
            }
        `);
        const tmux = async (...args) => (await exec('tmux', ['-f', '/dev/null', '-S', `${runtime}/tmux.sock`, ...args], {
            env: { ...process.env, XDG_RUNTIME_DIR: runtime, ZIPLINE_UNREAD: '1' },
        })).stdout.trim();
        const launch = [launcher, '--broker', 'pi', '--no-session', '-e', extension,
            '--provider', model.provider, '--model', model.id, '--tools', 'bash'];
        const field = (name, key) => tmux('display-message', '-pt', `${name}:`, `#{${key}}`);
        const unread = name => field(name, '@zipline-unread');
        const working = name => field(name, '@zipline-working');
        const pipes = async () => (await readdir(runtime)).filter(name => name.startsWith('zipline-unread.'));
        const keys = (name, ...args) => tmux('send-keys', '-t', `${name}:`, ...args);
        async function wait(name, label, predicate) {
            for (let i = 0; i < 80; i++) {
                if (await predicate()) return;
                await delay(75);
            }
            const pane = await tmux('capture-pane', '-pt', `${name}:`).catch(() => 'pane unavailable');
            assert.fail(`${name}: ${label}\n${pane}`);
        }
        try {
            await tmux('new-session', '-ds', 'agent', '-c', dir, ...launch, 'test');
            await tmux('set-option', '-wt', 'agent:', 'remain-on-exit', 'on');
            await wait('agent', 'completion', async () => await unread('agent') === '1');
            assert.match(await tmux('capture-pane', '-pt', 'agent:'), /🔒 Restricted/);
            assert.match(JSON.stringify(calls.at(-1).context.messages.find(m => m.role === 'toolResult')), /sandbox-ok/);
            await tmux('set-hook', '-pRt', 'agent:', 'pane-focus-in');
            assert.equal(await unread('agent'), '');
            await tmux('resize-window', '-t', 'agent:', '-x', '111', '-y', '39');
            await wait('agent', 'resize', async () => await readFile(`${dir}/size`, 'utf8') === '111x39');

            const [agentPipe] = await pipes();
            const events = `${runtime}/${agentPipe}/events`;
            const info = await stat(events);
            assert.ok(info.isFIFO());
            assert.equal(info.mode & 0o777, 0o600);
            async function notify(bytes) {
                const fd = await open(events, constants.O_WRONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
                try { assert.equal((await fd.write(bytes)).bytesWritten, bytes.length); }
                finally { await fd.close(); }
            }
            await tmux('new-session', '-ds', 'other', '-c', dir, ...launch, 'test');
            await wait('other', 'second completion', async () => await unread('other') === '1');
            assert.equal(await unread('agent'), '');
            // The FIFO is a stream of one-byte signals, not a line protocol.
            // Unknown bytes cannot mark a pane or clear its sibling.
            await notify('x'.repeat(4096));
            await delay(150);
            assert.equal(await unread('agent'), '');
            assert.equal(await unread('other'), '1');
            await notify('1');
            await wait('agent', 'mark after ignored bytes', async () => await unread('agent') === '1');
            await notify('0');
            await wait('agent', 'single-byte clear', async () => await unread('agent') === '');
            assert.equal(await unread('other'), '1');
            await keys('agent', '/probe-dialog', 'Enter');
            await wait('agent', 'prompt', async () => await unread('agent') === '1');
            await keys('agent', 'Escape');
            await wait('agent', 'dismissal', async () => await unread('agent') === '');
            assert.equal(await unread('other'), '1');

            let started = false, cancelled = false;
            stream = async function* (_, signal) {
                started = true;
                const done = once(signal, 'abort');
                yield { type: 'start' };
                await done;
                cancelled = true;
            };
            await keys('agent', 'cancel me', 'Enter');
            await wait('agent', 'request start', async () => started && await working('agent') === '1');
            await tmux('set-hook', '-pRt', 'agent:', 'pane-focus-in');
            assert.equal(await working('agent'), '1');
            assert.equal(await unread('agent'), '');
            await keys('agent', 'Escape');
            await wait('agent', 'request cancellation', () => cancelled);
            await wait('agent', 'idle after cancellation', async () => await working('agent') === '');
            assert.equal(await unread('agent'), '');

            stream = fakeStream;
            await keys('agent', 'another turn', 'Enter');
            await wait('agent', 'completion after abort', async () => await unread('agent') === '1');
            assert.equal(await working('agent'), '');
            assert.equal((await pipes()).length, 2);
            // More than the listener can replay within the cleanup deadline.
            await notify('01'.repeat(128));
            await keys('agent', '/probe-crash', 'Enter');
            await wait('agent', 'crash cleanup', async () =>
                await field('agent', 'pane_dead') === '1' && await unread('agent') === '' && (await pipes()).length === 1);
            await assert.rejects(stat(events), { code: 'ENOENT' });
            assert.equal(await unread('other'), '1');
            await tmux('respawn-pane', '-t', 'agent:', '-c', dir, ...launch, 'test');
            await wait('agent', 'completion after restart', async () => await unread('agent') === '1');
            assert.equal(await unread('other'), '1');
        } finally {
            await tmux('kill-server').catch(() => {});
        }
        await wait('agent', 'all listeners removed', async () => (await pipes()).length === 0);
    });
    await t.test('manual Zsh Pi creates and resumes a named session inside a context', async t => {
        const root = `${runtime}/repo`, tree = `${root}/topic`, context = `${runtime}/pair`;
        const key = createHash('sha256').update(`context\0${context}\0${tree}\0`).digest('hex');
        const scopeState = `${homedir()}/.local/state/sandbox/projects/${key}`;
        assert.equal(await stat(scopeState).catch(() => null), null);
        const lib = new URL('../bin/.local/lib/zipline/', import.meta.url).pathname;
        const socket = `${runtime}/manual.sock`;
        const env = { ...process.env, XDG_RUNTIME_DIR: runtime, TERM: 'xterm-256color' };
        delete env.TMUX;
        const tmux = async (...args) => (await exec('tmux', ['-f', '/dev/null', '-S', socket, ...args], { env })).stdout.trim();
        t.after(async () => {
            await tmux('kill-server').catch(() => {});
            await rm(scopeState, { recursive: true, force: true });
        });
        await exec('git', ['init', '--bare', `${root}/.bare`]);
        await exec('git', ['-C', `${root}/.bare`, 'worktree', 'add', '--orphan', '-b', 'topic', tree]);
        await exec('mkdir', [context, `${tree}/sub dir`]);
        await writeFile(`${context}/.zipline.json`, JSON.stringify({ version: 1, type: 'context', name: 'pair',
            branch: 'topic', repos: [{ repo_root: root, worktree_dir: tree }] }));
        await writeFile(`${context}/AGENTS.md`, 'Test instructions for the shared worktree.');
        const scope = (await exec('/usr/bin/bash', ['-p', `${lib}sandbox-agent.sh`, '--describe', runtime,
            tree, context, 'none'])).stdout.trim();
        // Never contact a real provider if the wrapper accidentally falls back.
        await writeFile(`${runtime}/pi`, '#!/usr/bin/bash\nexit 99\n', { mode: 0o700 });
        const pane = await tmux('new-session', '-ds', 'manual', '-P', '-F', '#{pane_id}', 'sleep 60');
        await tmux('set-option', '-t', 'manual', '@zipline-sandbox', scope);
        async function turn(flag, prompt) {
            const child = exec('zsh', ['-f', '-c', 'source "$1"; shift; pi "$@"', 'zsh', `${lib}pi.zsh`,
                flag, 'foo', '--provider', model.provider, '--model', model.id, '-p', prompt], {
                cwd: `${tree}/sub dir`, timeout: 10000,
                env: { ...process.env, PATH: `${runtime}:/usr/bin`, XDG_RUNTIME_DIR: runtime,
                    TMUX: `${socket},0,0`, TMUX_PANE: pane },
            });
            child.child.stdin.end();
            const { stdout, stderr } = await child;
            assert.ok(stderr.includes(`state ${scopeState}`));
            assert.match(stdout, /completed ✓/);
        }
        await turn('--session-id', 'original prompt');
        await turn('--session', 'resume *; $HOME');
        const transcript = JSON.stringify(calls.at(-1).context.messages);
        assert.ok(transcript.includes('original prompt') && transcript.includes('resume *; $HOME'));

        // Exercise the real binding through a private tmux client, not a split
        // or shell command. This server sees only the fixture broker socket.
        await tmux('source-file', new URL('../tmux/.tmux.conf', import.meta.url).pathname);
        const client = exec('script', ['-qe', '-c', 'exec tmux -S "$TEST_SOCKET" attach -t manual', '/dev/null'],
            { env: { ...env, TEST_SOCKET: socket }, timeout: 10000 });
        try {
            for (let i = 0; i < 50 && !await tmux('list-clients'); i++) await delay(50);
            client.child.stdin.write('\x02\x10'); // prefix Ctrl-p
            let screen = '';
            for (let i = 0; i < 60; i++) {
                screen = await tmux('capture-pane', '-pt', 'manual:');
                if (screen.includes('/var/lib/pi-agent') || screen.includes('ctrl+c')) break;
                await delay(75);
            }
            assert.match(screen, /\/var\/lib\/pi-agent|ctrl\+c/);
            assert.doesNotMatch(screen, /🔒 Restricted|sandbox: writable checkout|sandbox: network/);
            assert.match(await tmux('display-message', '-pt', 'manual:', '#{E:status-right}'), /🔒 Restricted/);
            assert.equal(await tmux('display-message', '-pt', 'manual:', '#{session_windows}:#{window_panes}:#{window_name}'), '2:1:pi');
            const piPane = await tmux('display-message', '-pt', 'manual:', '#{pane_id}');
            assert.equal(await tmux('show-options', '-pqv', '-t', piPane, '@zipline-pi'), '1');
            // The extra Pi window must ask before forwarding Ctrl-D.
            let output = '';
            client.child.stdout.on('data', chunk => { output += chunk; });
            client.child.stdin.write('\x04');
            for (let i = 0; i < 40 && !output.includes('Ctrl-D to Pi'); i++) await delay(50);
            assert.match(output, /Ctrl-D to Pi/);
            client.child.stdin.write('n');
            await delay(100);
            assert.equal(await tmux('display-message', '-pt', piPane, '#{pane_dead}'), '0');
            client.child.stdin.write('\x02p'); // previous window, not another Pi
            for (let i = 0; i < 40 && await tmux('display-message', '-pt', 'manual:', '#{pane_id}') !== pane; i++) await delay(50);
            assert.equal(await tmux('display-message', '-pt', 'manual:', '#{pane_id}:#{session_windows}'), `${pane}:2`);
            assert.equal(await tmux('display-message', '-pt', pane, '#{pane_dead}'), '0');
        } finally {
            await tmux('detach-client', '-s', 'manual').catch(() => {});
            await client;
        }
    });
    await t.test('overlapping requests keep responses separate', async () => {
        const both = Promise.withResolvers();
        let active = 0;
        stream = async function* (messages) {
            if (++active === 2) both.resolve();
            await both.promise;
            yield { type: 'text_delta', contentIndex: 0, delta: messages[0].content };
        };
        await Promise.all(['left', 'right'].map(async content => {
            const response = await send('/stream', { ...body, messages: [{ role: 'user', content }] });
            assert.equal(JSON.parse(await text(response)).delta, content);
        }));
    });
    await t.test('a dropped broker connection reports a failed turn without hanging', async () => {
        stream = async function* (_, signal) {
            const closed = once(signal, 'abort');
            yield { type: 'start' };
            await delay(50);
            server.closeAllConnections();
            await closed;
        };
        await assert.rejects(printTurn(), error => {
            assert.equal(error.code, 1, error.stderr);
            assert.match(error.stderr, /aborted|reset|incomplete|disconnected/i);
            assert.doesNotMatch(error.stderr, /secret|uncaught/i);
            return true;
        });
    });
    stream = async function* () { yield { type: 'error', reason: 'error', error: { errorMessage: 'secret' } }; };
    assert.doesNotMatch(await text(await send('/stream', body)), /secret/);
    const aborted = Promise.withResolvers();
    stream = async function* (_, signal) {
        signal.addEventListener('abort', aborted.resolve, { once: true });
        yield { type: 'start' };
        await aborted.promise;
    };
    const pending = await send('/stream', body);
    pending.destroy();
    await aborted.promise;
});
