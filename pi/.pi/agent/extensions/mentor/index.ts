import { readFileSync } from "node:fs";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { registerGitTools } from "./git.ts";

const prompt = readFileSync(new URL("./prompt.md", import.meta.url), "utf8").trim();
const tools = new Set(["read", "grep", "find", "ls", "git_status", "git_diff", "git_log", "git_show"]);
const stateKey = "mentor-state";

export default function mentor(pi: ExtensionAPI) {
	registerGitTools(pi);
	pi.registerFlag("mentor", { type: "boolean", description: "Start in read-only mentor mode" });

	// Keep the snapshot local: a resumed session may have different CLI tools or extensions.
	let previous: string[] | undefined;

	function enforce() {
		const active = pi.getActiveTools();
		if (active.length !== tools.size || active.some(name => !tools.has(name))) {
			pi.setActiveTools([...tools]);
		}
	}

	function apply(enabled: boolean, ctx: ExtensionContext) {
		if (enabled && !previous) {
			// Let plan mode release its tools before taking our snapshot.
			pi.events.emit("mentor:active", true);
			previous = pi.getActiveTools();
		} else if (!enabled && previous) {
			pi.setActiveTools(previous);
			previous = undefined;
			pi.events.emit("mentor:active", false);
		}
		if (enabled) enforce();
		ctx.ui.setStatus("mentor", enabled ? ctx.ui.theme.fg("accent", "🎓 Mentor") : undefined);
	}

	function restore(ctx: ExtensionContext, startup = false) {
		const entry = ctx.sessionManager.getBranch().reverse().find(e => e.type === "custom" && e.customType === stateKey);
		const saved = entry?.type === "custom" && (entry.data as { enabled?: boolean } | undefined)?.enabled === true;
		const requested = startup && pi.getFlag("mentor") === true;
		if (requested && !saved) pi.appendEntry(stateKey, { enabled: true });
		apply(saved || requested, ctx);
	}

	pi.on("session_start", (event, ctx) => restore(ctx, event.reason === "startup"));
	pi.on("session_tree", (_, ctx) => restore(ctx));
	pi.on("session_shutdown", event => {
		// Pi carries the active tools into the replacement runtime on /reload.
		if (event.reason === "reload" && previous) pi.setActiveTools(previous);
	});
	pi.registerCommand("mentor", {
		description: "Toggle read-only mentoring or use /mentor on|off|status",
		handler: async (args, ctx) => {
			const action = args.trim().toLowerCase();
			if (!["", "on", "off", "status"].includes(action)) {
				ctx.ui.notify("Usage: /mentor [on|off|status]", "warning");
				return;
			}
			const enabled = action === "" ? !previous : action === "on";
			if (action !== "status" && enabled !== Boolean(previous)) {
				if (!ctx.isIdle()) {
					ctx.ui.notify("Wait for the current run to finish before changing modes.", "warning");
					return;
				}
				pi.appendEntry(stateKey, { enabled });
				apply(enabled, ctx);
			}
			ctx.ui.notify(previous ? "Mentor mode on (read-only)" : "Mentor mode off", "info");
		},
	});

	pi.on("before_agent_start", event => {
		if (!previous) return;
		enforce();
		event.systemPromptOptions.sections.mentor = prompt;
	});
	pi.on("tool_call", event => {
		if (previous && !tools.has(event.toolName)) {
			return { block: true, reason: "Mentor mode permits read-only inspection." };
		}
	});
}
