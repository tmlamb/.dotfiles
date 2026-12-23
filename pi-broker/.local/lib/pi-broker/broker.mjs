// Inference only. No AgentSession, resource discovery, tool execution or project cwd.
export function catalog(runtime) {
    return runtime.getAvailableSnapshot().map(model => {
        // Never serialize a provider's base URL, headers, auth or compatibility config.
        const { provider, id, name, reasoning, thinkingLevelMap, input, cost,
            contextWindow, maxTokens, label, rank } = model;
        return { provider, id, name, reasoning, thinkingLevelMap, input, cost,
            contextWindow, maxTokens, label, rank };
    });
}

const levels = ['off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'];
const roles = ['system', 'user', 'assistant', 'toolResult'];

export function inference(runtime, body, signal) {
    // Treat the client as untrusted. Only the host chooses models, endpoints,
    // credentials and transport. Never spread client data into SDK options.
    if (!body || typeof body !== 'object' || Object.keys(body).some(key =>
        !['provider', 'id', 'messages', 'reasoning', 'maxTokens', 'temperature'].includes(key))) return;
    const { provider, id, messages, reasoning, maxTokens, temperature } = body;
    const model = runtime.getAvailableSnapshot().find(m => m.provider === provider && m.id === id);
    if (!model || !Array.isArray(messages) || !messages.length || !messages.every(m => roles.includes(m?.role))) return;
    if (reasoning !== undefined && !levels.includes(reasoning)) return;
    if (maxTokens !== undefined && (!Number.isSafeInteger(maxTokens) || maxTokens < 1 || maxTokens > model.maxTokens)) return;
    if (temperature !== undefined && (!Number.isFinite(temperature) || temperature < 0 || temperature > 2)) return;
    return runtime.streamSimple(model, { messages }, { signal, reasoning, maxTokens, temperature });
}

// Provider errors can include request headers, URLs and fragments of credentials.
function failure(message) {
    if (/context_length_exceeded|context window|prompt is too long/i.test(message)) return 'context_length_exceeded';
    if (/rate limit|\b429\b/i.test(message)) return 'Provider rate limit exceeded';
    if (/\b40[13]\b|authentication|unauthorized|expired token/i.test(message)) return 'Check provider login on the host';
    return 'Host model request failed';
}

export function frame(event) {
    const { type, contentIndex, partial } = event;
    // Pi's shared partial grows with every token. Send only changes and one
    // authoritative final message, retaining provider signatures for later turns.
    if (type === 'error') return { type, reason: event.reason, message: failure(event.error.errorMessage) };
    if (type === 'done') {
        const { role, content, api, provider, model, responseModel, responseId, providerThinkingLevel,
            thinkingLevel, usage, stopReason, endTurn, timestamp, durationMs } = event.message;
        if (stopReason === 'deferred') return { type: 'error', reason: 'error', message: 'Deferred requests are unsupported' };
        return { type, reason: event.reason, message: { role, content, api, provider, model, responseModel,
            responseId, providerThinkingLevel, thinkingLevel, usage, stopReason, endTurn, timestamp, durationMs } };
    }
    if (type === 'start') return { type };
    if (type.endsWith('_delta')) return { type, contentIndex, delta: event.delta };
    if (type === 'toolcall_start') {
        const { id, name } = partial.content[contentIndex];
        return { type, contentIndex, id, name };
    }
    if (type === 'toolcall_end') return { type, contentIndex, toolCall: event.toolCall };
    if (type === 'text_end' || type === 'thinking_end') return { type, contentIndex, content: event.content };
    return { type, contentIndex };
}
