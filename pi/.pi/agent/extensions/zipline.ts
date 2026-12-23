import { spawnSync } from "node:child_process";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
    const pane = process.env.TMUX_PANE;
    if (!pane || !process.env.TMUX) return;

    const flag = "@zipline-unread";
    const hook = "pane-focus-in[731]";
    const viewed = "#{&&:#{pane_active},#{&&:#{window_active_clients},#{m:*focused*,#{client_flags}}}}";
    // Keep prompt start/end updates ordered, even for immediately dismissed dialogs.
    function tmux(...args: string[]) {
        spawnSync("tmux", args, { stdio: "ignore", timeout: 1000 });
    }

    pi.on("session_start", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        tmux("set-hook", "-pt", pane, hook, `set-option -pu ${flag}`, ";",
            "set-option", "-put", pane, flag);
    });

    const mark = () => {
        tmux("set-option", "-pFt", pane, flag, `#{?${viewed},,1}`);
    };

    pi.on("agent_settled", (event, ctx) => {
        if (ctx.mode === "tui" && !event.aborted) mark();
    });
    pi.on("ui_prompt_start", (_, ctx) => {
        if (ctx.mode === "tui") mark();
    });
    pi.on("ui_prompt_end", (_, ctx) => {
        if (ctx.mode === "tui") tmux("set-option", "-put", pane, flag);
    });
    pi.on("session_shutdown", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        tmux("set-hook", "-put", pane, hook, ";", "set-option", "-put", pane, flag);
    });
}
