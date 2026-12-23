import { truncateHead, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";

const path = Type.Optional(Type.String({ minLength: 1, description: "Literal file or directory relative to the working directory" }));
const diffOptions = ["--no-ext-diff", "--no-textconv", "--ignore-submodules=all", "--no-color"];

export function registerGitTools(pi: ExtensionAPI) {
	async function run(args: string[], cwd: string, signal?: AbortSignal) {
		const result = await pi.exec("git", [
			"--no-pager", "--no-optional-locks", "--literal-pathspecs", "--no-lazy-fetch",
			"-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", ...args,
		], { cwd, signal, timeout: 10_000, maxBuffer: 256 * 1024 });
		if (result.code !== 0 && !result.truncated) {
			throw new Error(result.stderr.trim().slice(0, 2000) || "Git inspection interrupted");
		}
		const output = truncateHead(result.stdout);
		let text = output.content;
		if (output.truncated || result.truncated) text += "\n[Output truncated; narrow the request.]";
		return { content: [{ type: "text" as const, text: text || "(no output)" }], details: undefined };
	}

	const defaults = {
		defaultActive: false,
		annotations: { readOnlyHint: true },
	};
	const limit = " Output limited to 2,000 lines or 50 KB.";
	pi.registerTool({
		...defaults, name: "git_status", label: "Git status",
		description: "Show branch and working tree status." + limit,
		parameters: Type.Object({}),
		execute: (_, _params, signal, _update, ctx) =>
			run(["status", "--short", "--branch", "--ignore-submodules=all"], ctx.cwd, signal),
	});
	pi.registerTool({
		...defaults, name: "git_diff", label: "Git diff",
		description: "Review unstaged changes, or staged changes with staged=true." + limit,
		parameters: Type.Object({ path, staged: Type.Optional(Type.Boolean()) }),
		execute: (_, { path, staged }, signal, _update, ctx) => run([
			"diff", ...diffOptions, ...(staged ? ["--cached"] : []), "--", ...(path ? [path] : []),
		], ctx.cwd, signal),
	});
	pi.registerTool({
		...defaults, name: "git_log", label: "Git log",
		description: "List the last 20 commits, optionally for one path." + limit,
		parameters: Type.Object({ path }),
		execute: (_, { path }, signal, _update, ctx) =>
			run(["log", "-20", "--oneline", "--no-show-signature", "--", ...(path ? [path] : [])], ctx.cwd, signal),
	});
	pi.registerTool({
		...defaults, name: "git_show", label: "Git show",
		description: "Show a commit and its patch by hash or HEAD, optionally for one path." + limit,
		parameters: Type.Object({ path, commit: Type.Optional(Type.String()) }),
		execute: (_, { path, commit = "HEAD" }, signal, _update, ctx) => {
			if (!/^(HEAD|[a-fA-F0-9]{4,64})$/.test(commit)) throw new Error("Expected HEAD or a commit hash");
			return run(["show", ...diffOptions, "--no-show-signature", `${commit}^{commit}`, "--", ...(path ? [path] : [])], ctx.cwd, signal);
		},
	});
}
