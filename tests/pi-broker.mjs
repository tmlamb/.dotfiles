// Private socket, disposable checkout and a fake host runtime. Never use a real provider.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, readdir, readFile, rm, stat, writeFile } from 'node:fs/promises';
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
        cd /opt/pi-profile
        test ! -e auth.json && test ! -e sessions || exit 1
        jq -e 'has("httpProxy") or has("shellCommandPrefix") or has("defaultModel") | not' preferences.json
        for entry in preferences.json extensions/*; do
            [[ ! -e $entry || ! -w $entry ]] || exit 1
        done
        echo sandbox-ok`,
} };

async function* fakeStream(messages) {
    const hasResult = messages.some(m => m.role === 'toolResult');
    const content = hasResult ? [{ type: 'text', text: 'completed ✓' }] : [call];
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
        yield { type: 'toolcall_delta', contentIndex: 0, delta: JSON.stringify(call.arguments), partial };
        yield { type: 'toolcall_end', contentIndex: 0, toolCall: call, partial };
    }
    yield { type: 'done', reason: stopReason, message: partial };
}

test('broker boundary and real offline Pi tool round trip', { timeout: 30000 }, async t => {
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
    function printTurn() {
        const child = exec(launcher, ['--broker', 'pi', '--no-session', '--provider', model.provider,
            '--model', model.id, '--tools', 'bash', '-p', 'test'], {
            cwd: dir, env: { ...process.env, XDG_RUNTIME_DIR: runtime }, timeout: 10000,
        });
        child.child.stdin.end();
        return child;
    }
    const { stdout } = await printTurn();
    assert.match(stdout, /completed ✓/);
    assert.equal(calls.length, 2);
    assert.equal(calls[0].selected, model);
    assert.match(JSON.stringify(calls[1].context.messages.find(m => m.role === 'toolResult')), /sandbox-ok/);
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
        const pipes = async () => (await readdir(runtime)).filter(name => name.startsWith('zipline-unread.'));
        const keys = (name, ...args) => tmux('send-keys', '-t', `${name}:`, ...args);
        async function wait(name, label, predicate) {
            for (let i = 0; i < 80; i++) {
                if (await predicate()) return;
                await delay(75);
            }
            assert.fail(`${name}: ${label}\n${await tmux('capture-pane', '-pt', `${name}:`)}`);
        }
        try {
            await tmux('new-session', '-ds', 'agent', '-c', dir, ...launch, 'test');
            await tmux('set-option', '-wt', 'agent:', 'remain-on-exit', 'on');
            await wait('agent', 'completion', async () => await unread('agent') === '1');
            assert.match(JSON.stringify(calls.at(-1).context.messages.find(m => m.role === 'toolResult')), /sandbox-ok/);
            await tmux('set-hook', '-pRt', 'agent:', 'pane-focus-in');
            assert.equal(await unread('agent'), '');
            await tmux('resize-window', '-t', 'agent:', '-x', '111', '-y', '39');
            await wait('agent', 'resize', async () => await readFile(`${dir}/size`, 'utf8') === '111x39');

            await tmux('new-session', '-ds', 'other', '-c', dir, ...launch, 'test');
            await wait('other', 'second completion', async () => await unread('other') === '1');
            assert.equal(await unread('agent'), '');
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
            await wait('agent', 'request start', () => started);
            await keys('agent', 'Escape');
            await wait('agent', 'request cancellation', () => cancelled);
            await delay(250);
            assert.equal(await unread('agent'), '');

            stream = fakeStream;
            await keys('agent', 'another turn', 'Enter');
            await wait('agent', 'completion after abort', async () => await unread('agent') === '1');
            assert.equal((await pipes()).length, 2);
            await keys('agent', '/probe-crash', 'Enter');
            await wait('agent', 'crash cleanup', async () =>
                await field('agent', 'pane_dead') === '1' && await unread('agent') === '' && (await pipes()).length === 1);
            await tmux('respawn-pane', '-t', 'agent:', '-c', dir, ...launch, 'test');
            await wait('agent', 'completion after restart', async () => await unread('agent') === '1');
            assert.equal(await unread('other'), '1');
        } finally {
            await tmux('kill-server').catch(() => {});
        }
    });
    await t.test('manual Zsh Pi creates and resumes a named session inside a context', async t => {
        const root = `${runtime}/repo`, tree = `${root}/topic`, context = `${runtime}/pair`;
        const key = createHash('sha256').update(`context\0${context}\0${tree}\0`).digest('hex');
        const scopeState = `${homedir()}/.local/state/sandbox/projects/${key}`;
        assert.equal(await stat(scopeState).catch(() => null), null);
        const lib = new URL('../bin/.local/lib/zipline/', import.meta.url).pathname;
        const socket = `${runtime}/manual.sock`;
        const tmux = async (...args) => (await exec('tmux', ['-f', '/dev/null', '-S', socket, ...args])).stdout.trim();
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
