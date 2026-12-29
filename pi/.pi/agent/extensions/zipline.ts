import { spawnSync } from "node:child_process";
import { closeSync, constants, openSync, writeSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

// Never block the TUI if the host listener has gone away or the pipe is full.
function notify(state: "idle" | "unread" | "working") {
    try {
        const channel = process.env.ZIPLINE_VM_EVENTS ?? "";
        if (!/^[a-f0-9]{24}$/.test(channel)) return;
        const fd = openSync(`/run/agent/zipline-${channel}`, constants.O_WRONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
        try { writeSync(fd, { idle: "0", unread: "1", working: "2" }[state]); }
        finally { closeSync(fd); }
    } catch { /* Notifications are optional. */ }
}

export default function (pi: ExtensionAPI) {
    // Only defer to tmux when its policy indicator is configured and visible.
    if (process.env.ZIPLINE_VM !== "1") {
        pi.on("session_start", (_, ctx) => {
            if (ctx.mode === "tui") {
                const covered = process.env.TMUX_PANE && spawnSync("/usr/bin/python3",
                    ["-ISB", `${process.env.HOME}/.local/lib/zipline/status.py`],
                    { stdio: "ignore", timeout: 2500 }).status === 0;
                ctx.ui.setStatus("sandbox", covered ? undefined : ctx.ui.theme.fg("error", "🔴 Host"));
            }
        });
    }

    const pane = process.env.TMUX_PANE ?? "";
    const sandbox = process.env.ZIPLINE_VM === "1" && !!process.env.ZIPLINE_VM_EVENTS;
    if (!sandbox && (!pane || !process.env.TMUX)) return;

    const flag = "@zipline-unread";
    const working = "@zipline-working";
    const hook = "pane-focus-in[731]";
    const viewed = "#{&&:#{pane_active},#{&&:#{window_active_clients},#{m:*focused*,#{client_flags}}}}";
    // Keep prompt start/end updates ordered, even for immediately dismissed dialogs.
    function tmux(...args: string[]) {
        spawnSync("tmux", args, { stdio: "ignore", timeout: 1000 });
    }

    let running = false;
    let prompting = false;
    function update(state: "idle" | "unread" | "working") {
        if (sandbox) return notify(state);
        tmux("set-option", "-pFt", pane, flag, state === "unread" ? `#{?${viewed},,1}` : "", ";",
            "set-option", "-pt", pane, working, state === "working" ? "1" : "");
    }

    pi.on("session_start", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        running = prompting = false;
        if (sandbox) return notify("idle");
        tmux("set-hook", "-pt", pane, hook, `set-option -pu ${flag}`, ";",
            "set-option", "-put", pane, flag, ";", "set-option", "-put", pane, working);
    });

    pi.on("agent_start", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        running = true;
        if (!prompting) update("working");
    });

    pi.on("agent_settled", (event, ctx) => {
        if (ctx.mode !== "tui") return;
        running = false;
        if (!prompting) update(event.aborted ? "idle" : "unread");
    });
    pi.on("ui_prompt_start", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        prompting = true;
        update("unread");
    });
    pi.on("ui_prompt_end", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        prompting = false;
        update(running ? "working" : "idle");
    });
    pi.on("session_shutdown", (_, ctx) => {
        if (ctx.mode !== "tui") return;
        if (sandbox) return notify("idle");
        tmux("set-hook", "-put", pane, hook, ";", "set-option", "-put", pane, flag, ";",
            "set-option", "-put", pane, working);
    });
}
