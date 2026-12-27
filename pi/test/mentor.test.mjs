import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { cpSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import mentor from '../.pi/agent/extensions/mentor/index.ts';

function host({ tools = ['read', 'bash', 'edit', 'write', 'extra'], branch = [], flag = false } = {}) {
	const events = new EventEmitter();
	const hooks = {}, commands = {}, git = {};
	const ctx = {
		isIdle: () => true, hasUI: true,
		ui: { setStatus() {}, setWidget() {}, notify() {}, theme: { fg: (_, text) => text } },
		sessionManager: { getBranch: () => [...branch] },
	};
	const pi = {
		events: { emit: events.emit.bind(events), on(name, fn) { events.on(name, fn); return () => events.off(name, fn); } },
		on(name, fn) { (hooks[name] ??= []).push(fn); },
		registerTool(tool) { git[tool.name] = tool; },
		registerFlag() {}, registerShortcut() {}, getFlag: name => name === 'mentor' && flag,
		registerCommand(name, { handler }) { commands[name] = args => handler(args ?? '', ctx); },
		appendEntry(customType, data) { branch.push({ type: 'custom', customType, data }); },
		getActiveTools: () => tools, setActiveTools(names) { tools = names; },
		async exec(command, args, { cwd }) {
			return { code: 0, stdout: execFileSync(command, args, { cwd, encoding: 'utf8' }) };
		},
	};
	async function emit(name, event = {}) {
		for (const hook of hooks[name] ?? []) {
			const result = await hook(event, ctx);
			if (result) return result;
		}
	}
	return { pi, emit, commands, branch, git };
}

const allowed = ['read', 'grep', 'find', 'ls', 'git_status', 'git_diff', 'git_log', 'git_show'];

test('mentor enforces the allowlist, injects instructions and restores per branch', async () => {
	const { pi, emit, commands, branch } = host();
	mentor(pi);
	const initial = pi.getActiveTools();
	await commands.mentor('on');
	await commands.mentor('on');
	assert.equal(branch.length, 1);
	pi.setActiveTools(['write']);
	const event = { systemPromptOptions: { sections: {} } };
	await emit('before_agent_start', event);
	assert.match(event.systemPromptOptions.sections.mentor, /never apply changes/i);
	assert.deepEqual(pi.getActiveTools(), allowed);
	for (const toolName of ['edit', 'write', 'bash', 'extra', 'codemode']) {
		assert.equal((await emit('tool_call', { toolName })).block, true);
	}
	for (const toolName of allowed) assert.equal(await emit('tool_call', { toolName }), undefined);
	await commands.mentor('off');
	assert.deepEqual(pi.getActiveTools(), initial);
	branch.pop();
	await emit('session_tree');
	assert.deepEqual(pi.getActiveTools(), allowed);
	branch.pop();
	await emit('session_tree');
	assert.deepEqual(pi.getActiveTools(), initial);
});

test('startup flag persists; reload restores original tools; explicit off survives reload', async () => {
	const first = host({ flag: true, tools: ['read', 'extra'] });
	mentor(first.pi);
	await first.emit('session_start', { reason: 'startup' });
	assert.deepEqual(first.pi.getActiveTools(), allowed);
	await first.emit('session_shutdown', { reason: 'reload' });
	const second = host({ branch: first.branch, tools: first.pi.getActiveTools(), flag: true });
	mentor(second.pi);
	await second.emit('session_start', { reason: 'reload' });
	assert.deepEqual(second.pi.getActiveTools(), allowed);
	await second.commands.mentor('off');
	await second.emit('session_start', { reason: 'reload' });
	assert.deepEqual(second.pi.getActiveTools(), ['read', 'extra']);
});

test('plan prompts and execution menu pause in either extension load order', async t => {
	// Patch only the disposable copy, even when the checkout is read-only.
	const root = mkdtempSync(join(tmpdir(), 'mentor-plan-'));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const dir = join(root, 'plan');
	writeFileSync(join(root, 'package.json'), '{"type":"module"}');
	symlinkSync(join(import.meta.dirname, '../node_modules'), join(root, 'node_modules'), 'dir');
	cpSync('node_modules/@earendil-works/pi-coding-agent/examples/extensions/plan-mode', dir, { recursive: true });
	execFileSync('patch', ['-p2', '-d', dir, '-i', join(import.meta.dirname, '../.pi/agent/extensions/mentor/plan-mode.patch')]);
	const { default: plan } = await import(join(dir, 'index.ts'));
	for (const extensions of [[mentor, plan], [plan, mentor]]) {
		const { pi, emit, commands } = host();
		const initial = pi.getActiveTools();
		for (const extension of extensions) extension(pi);
		await emit('session_start', { reason: 'startup' });
		await commands.plan();
		const planTools = pi.getActiveTools();
		await commands.mentor();
		await commands.plan();
		assert.deepEqual(pi.getActiveTools(), allowed);
		const event = { messageType: 'user', systemPromptOptions: { sections: {} } };
		assert.equal(await emit('before_agent_start', event), undefined);
		await emit('agent_end', { messages: [{ role: 'assistant', content: [{ type: 'text', text: 'Plan:\n1. Review the changes' }] }] });
		await commands.mentor();
		assert.deepEqual(pi.getActiveTools(), planTools);
		assert.equal((await emit('before_agent_start', event)).message.customType, 'plan-mode-context');
		await commands.plan();
		assert.deepEqual(pi.getActiveTools(), initial);
	}
});

test('Git tools inspect real staged and unstaged changes without accepting flags', async t => {
	const cwd = mkdtempSync(join(tmpdir(), 'mentor-git-'));
	t.after(() => rmSync(cwd, { recursive: true, force: true }));
	const run = (...args) => execFileSync('git', ['-c', 'core.hooksPath=/dev/null', ...args], { cwd });
	run('init', '-q');
	const file = join(cwd, 'example');
	writeFileSync(file, 'original\n');
	run('add', 'example');
	run('-c', 'user.name=Test', '-c', 'user.email=test@example.org', 'commit', '--no-gpg-sign', '-qm', 'first commit');
	writeFileSync(file, 'staged\n');
	run('add', 'example');
	writeFileSync(file, 'unstaged\n');
	const { pi, git } = host();
	mentor(pi);
	const inspect = async (name, args = {}) => (await git[name].execute('', args, undefined, undefined, { cwd })).content[0].text;
	assert.match(await inspect('git_status'), /MM example/);
	assert.match(await inspect('git_log'), /first commit/);
	assert.match(await inspect('git_show'), /\+original/);
	assert.match(await inspect('git_diff', { staged: true }), /\+staged/);
	assert.match(await inspect('git_diff', { path: 'example' }), /\+unstaged/);
	await assert.rejects(inspect('git_show', { commit: '--output=example' }), /commit hash/);
	assert.equal(await inspect('git_diff', { path: '--output=example' }), '(no output)');
});
