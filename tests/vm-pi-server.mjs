import { createBrokerServer } from '../pi-broker/.local/lib/pi-broker/server.mjs';
import { setTimeout as delay } from 'node:timers/promises';
import { appendFileSync } from 'node:fs';
const cost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
const usage = { ...cost, totalTokens: 0, cost: { ...cost, total: 0 } };
const model = { id: 'fixture', provider: 'openai-codex', name: 'Fixture', reasoning: true,
  contextWindow: 128000, maxTokens: 8192, cost, input: ['text'], api: 'host-only',
  baseUrl: 'https://secret.invalid', headers: { Authorization: 'secret' } };
const socket = process.argv[2];
const server = createBrokerServer({
  getAvailableSnapshot: () => [model],
  async *streamSimple(_, context, { signal }) {
    appendFileSync(`${socket}.log`, 'start\n');
    const command = JSON.stringify(context.messages).includes('first prompt check toolchains')
      ? 'for project in pitcher modern; do (cd "$project/packages/app" && node -v && pnpm -v); done > pi-versions'
      : 'echo from-pi > pi-tool-result';
    const tool = { type: 'toolCall', id: 'test001', name: 'bash', arguments: { command } };
    const call = JSON.stringify(context.messages).includes('first prompt') && !context.messages.some(m => m.role === 'toolResult');
    const content = call ? [tool] : [{ type: 'text', text: 'fixture-reply' }];
    const partial = { role: 'assistant', content, usage, api: model.api, provider: model.provider,
      model: model.id, stopReason: call ? 'toolUse' : 'stop', timestamp: Date.now() };
    yield { type: 'start', partial };
    try { await delay(1500, null, { signal }); }
    catch { appendFileSync(`${socket}.log`, 'cancelled\n'); return; }
    if (call) {
      yield { type: 'toolcall_start', contentIndex: 0, partial };
      yield { type: 'toolcall_delta', contentIndex: 0, delta: JSON.stringify(tool.arguments), partial };
      yield { type: 'toolcall_end', contentIndex: 0, toolCall: tool, partial };
      yield { type: 'done', reason: 'toolUse', message: partial };
      return;
    }
    yield { type: 'text_start', contentIndex: 0, partial };
    yield { type: 'text_delta', contentIndex: 0, delta: content[0].text, partial };
    yield { type: 'text_end', contentIndex: 0, content: content[0].text, partial };
    yield { type: 'done', reason: 'stop', message: partial };
  },
});
server.listen(socket);
