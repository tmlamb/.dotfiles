import { spawnSync } from "node:child_process";
import { closeSync, constants, openSync, writeSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

// Never block the TUI if the host listener has gone away or the pipe is full.
function notify(unread: boolean) {
    try {
        const fd = openSync("/run/agent/zipline-unread", constants.O_WRONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
        try { writeSync(fd, unread ? "1" : "0"); }
        finally { closeSync(fd); }
    } catch { /* Notifications are optional. */ }
}

export default function (pi: ExtensionAPI) {
    const pane = process.env.TMUX_PANE ?? "";
    const sandbox = process.env.ZIPLINE_UNREAD === "1" && !!process.env.PI_SANDBOX_NETWORK;
    if (!sandbox && (!pane || !process.env.TMUX)) return;

    const flag = "@zipline-unread";
    const hook = "pane-focus-in[731]";
    const viewed = "#{&&:#{pane_active},#{&&:#{window_active_clients},#{m:*focused*,#{client_flags}}}}";
    // Keep prompt start/end updates ordered, even for immediately dismissed dialogs.
    function tmux(...args: string[]) {
        spawnSync("tmux", args, { stdio: "ignore", timeout: 1000 });
    }

    pi.on("session_start", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        if (sandbox) return notify(false);
        tmux("set-hook", "-pt", pane, hook, `set-option -pu ${flag}`, ";",
            "set-option", "-put", pane, flag);
    });

    const mark = () => sandbox ? notify(true) : tmux("set-option", "-pFt", pane, flag, `#{?${viewed},,1}`);
    const clear = () => sandbox ? notify(false) : tmux("set-option", "-put", pane, flag);

    pi.on("agent_settled", (event, ctx) => {
        if (ctx.mode === "tui" && !event.aborted) mark();
    });
    pi.on("ui_prompt_start", (_, ctx) => {
        if (ctx.mode === "tui") mark();
    });
    pi.on("ui_prompt_end", (_, ctx) => {
        if (ctx.mode === "tui") clear();
    });
    pi.on("session_shutdown", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        if (sandbox) return notify(false);
        tmux("set-hook", "-put", pane, hook, ";", "set-option", "-put", pane, flag);
    });
}
