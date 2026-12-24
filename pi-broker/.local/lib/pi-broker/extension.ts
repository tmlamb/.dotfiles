import { request, type IncomingMessage } from 'node:http';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import {
    createAssistantMessageEventStream, ToolCallArgumentsStream,
    type Api, type AssistantMessage, type Model, type SimpleStreamOptions, type TranscriptContext,
} from '@earendil-works/pi-ai';
import type { ExtensionAPI } from '@earendil-works/pi-coding-agent';

function send(path: string, signal?: AbortSignal, body?: unknown): Promise<IncomingMessage> {
    return new Promise((resolve, reject) => {
        const req = request({
            socketPath: '/run/agent/pi-broker.sock', path, signal, agent: false,
            method: body ? 'POST' : 'GET', headers: { 'Content-Type': 'application/json' },
        }, response => {
            if (response.statusCode === 200) return resolve(response);
            response.resume();
            reject(new Error(`Model broker HTTP ${response.statusCode}`));
        });
        req.on('error', reject);
        req.end(body ? JSON.stringify(body) : undefined);
    });
}

function streamSimple(model: Model<Api>, context: TranscriptContext, options: SimpleStreamOptions = {}) {
    const stream = createAssistantMessageEventStream();
    const partial: AssistantMessage = {
        role: 'assistant', api: model.api, provider: model.provider, model: model.id,
        content: [], stopReason: 'pending', timestamp: Date.now(),
        usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
    };
    const args = new Map<number, ToolCallArgumentsStream>();
    async function run() {
        const { signal, reasoning, temperature, maxTokens } = options;
        const payload = { provider: model.provider, id: model.id, messages: context.messages,
            reasoning, temperature, maxTokens };
        const replacement = await options.onPayload?.(payload, model);
        const response = await send('/stream', signal, replacement ?? payload);
        try {
            await options.onResponse?.({ status: 200, headers: {} }, model);
            const lines = createInterface({ input: response, crlfDelay: Infinity });
            for await (const line of lines) {
                signal?.throwIfAborted();
                const event = JSON.parse(line);
                await options.onProviderStreamEvent?.(event, model);
                const { type, contentIndex: i, delta } = event;
                const block = partial.content[i];
                switch (type) {
                    case 'start': break;
                    case 'text_start': partial.content[i] = { type: 'text', text: '' }; break;
                    case 'thinking_start': partial.content[i] = { type: 'thinking', thinking: '' }; break;
                    case 'text_delta': if (block?.type === 'text') block.text += delta; break;
                    case 'thinking_delta': if (block?.type === 'thinking') block.thinking += delta; break;
                    case 'text_end': if (block?.type === 'text') block.text = event.content; break;
                    case 'thinking_end': if (block?.type === 'thinking') block.thinking = event.content; break;
                    case 'toolcall_start':
                        args.set(i, new ToolCallArgumentsStream());
                        partial.content[i] = { type: 'toolCall', id: event.id, name: event.name, arguments: {} };
                        break;
                    case 'toolcall_delta':
                        if (block?.type === 'toolCall') block.arguments = args.get(i)!.append(delta);
                        break;
                    case 'toolcall_end': partial.content[i] = event.toolCall; args.delete(i); break;
                    case 'done': stream.push(event); return;
                    case 'error': throw new Error(event.message);
                    default: throw new Error('Unknown model broker event');
                }
                stream.push({ ...event, partial });
            }
            throw new Error('Incomplete model broker stream');
        } finally {
            response.destroy();
        }
    }
    void run().catch(error => {
        const reason = options.signal?.aborted ? 'aborted' : 'error';
        partial.stopReason = reason;
        partial.errorMessage = reason === 'aborted' ? 'Request aborted' : String(error);
        stream.push({ type: 'error', reason, error: partial });
    }).finally(() => stream.end());
    return stream;
}

export default async function (pi: ExtensionAPI) {
    const network = process.env.PI_SANDBOX_NETWORK;
    pi.on('session_start', (_event, ctx) => {
        if (ctx.mode === 'tui' && network && process.env.ZIPLINE_TMUX_STATUS !== '1') {
            ctx.ui.setStatus('sandbox', ctx.ui.theme.fg(network === 'host' ? 'warning' : 'success',
                network === 'host' ? '🌐 Networked' : '🔒 Restricted'));
        }
    });
    const response = await send('/models', AbortSignal.timeout(15_000));
    const models: Model<Api>[] = JSON.parse(await text(response));
    if (!models.length) throw new Error('No broker models. Log in on the host and restart pi-broker.service.');
    for (const [provider, group] of Object.entries(Object.groupBy(models, m => m.provider))) {
        pi.registerProvider(provider, {
            api: 'pi-broker', baseUrl: 'http://pi-broker.invalid', apiKey: 'local-socket',
            models: group!, streamSimple,
        });
    }
}
