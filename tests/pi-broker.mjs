// Private socket, disposable checkout and a fake host runtime. Never use a real provider.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { request } from 'node:http';
import { text } from 'node:stream/consumers';
import { test } from 'node:test';
import { createBrokerServer } from '../pi-broker/.local/lib/pi-broker/server.mjs';

const cost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
const usage = { ...cost, totalTokens: 0, cost: { ...cost, total: 0 } };
const model = { id: 'fixture', provider: 'openai-codex', name: 'Fixture', reasoning: true,
    contextWindow: 128000, maxTokens: 8192, cost, input: ['text'], api: 'host-only',
    baseUrl: 'https://secret.invalid', headers: { Authorization: 'secret' } };
async function* fakeStream(messages, signal, tool = { type: 'toolCall', id: 'abc123', name: 'bash', arguments: { command: 'true' } }) {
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
