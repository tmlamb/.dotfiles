# Repository sandbox

`sandbox` runs a command and its children inside Bubblewrap. The Zipline Zsh integration also routes `pi` through this launcher in sandbox-enabled worktree and context sessions. Start with a disposable standalone checkout, **not this live dotfiles repository**: modifying Stow-managed files can change the host shell and launcher.

## Zipline (recommended)

For a trial, run `ZIPLINE_SANDBOX=true zipline` and pick a **new** session. To keep using `zl` as usual, put this in `~/.config/zipline/config` (create the directory/file if absent):

```bash
ZIPLINE_AGENT=pi
ZIPLINE_SANDBOX=true
ZIPLINE_SANDBOX_NETWORK=none  # recommended; models still work via the broker
```

The switch defaults to `false`. The automatic agent and manual Zsh `pi` launches are sandboxed. The editor, shell, Git sync and Zipline itself still run on the host. Only use trusted Zipline workspace metadata. The agent must be a single executable name available in the sandbox. Existing tmux sessions are **not** retrofitted; save work and recreate them to apply config or scope-selection changes. An exited sandbox pane stays visible; use tmux's command prompt (`prefix :`) and `respawn-pane` to restart it with the same settings. A failed launch never retries outside the sandbox.

- **Worktree, zero or multiple matching contexts:** access only to that worktree. Open a context explicitly to grant a wider scope.
- **Exactly one match or explicit context:** start in the context directory with read-only `.zipline.json` and `AGENTS.md`, plus writable access to the listed worktrees. Recreate the Zipline session after membership changes. Removing a member cannot revoke an already running process's mounts.
- **Git:** Zipline's `ROOT/.bare` + `ROOT/branch` layout with absolute gitfiles is required. Metadata is read-only. Use `git status`, `diff` and `log` inside; stage, commit and push from your host shell. Shared objects and refs expose repository history across branches, not sibling working files. Shared Git config, hooks and sibling indexes aren't mounted. Submodules and nonstandard layouts may not work.
- **Login:** use `/login` in **host Pi** only. Sandboxed Pi connects to the broker automatically. Opening the same context from a member shares session state; changing the member set selects different state. The launcher prints the state directory; its `repository` marker lists the granted paths. Returning to a previous set of paths reuses its state. The broker extension shows the network mode in the Pi footer.
- **Unread dot:** install `stow --no-folding pi` and enable `focus-events on` in tmux. Relaunch the Zipline agent pane after updating; `/reload` alone can't add a mount. An unseen response or interactive prompt marks the session **●**. Focusing the Pi pane clears it. Zipline gives each sandboxed Pi pane a private FIFO at `/run/agent/zipline-unread`. A host listener accepts only mark (`1`) and clear (`0`) bytes for that pane. Any process in the sandbox can change its own indicator, but the channel accepts no commands or targets. The tmux socket stays on the host.

### Manual Pi from the shell window

With the `bin` and `zsh` Stow packages installed, open a **new** sandbox-enabled Zipline worktree or context session. Older sessions lack the `@zipline-sandbox` tmux option and behave like ordinary host sessions. `type pi` should report a shell function. Run `pi`, `pi --continue`, `pi --resume`, `pi --session-id foo`, `pi --session foo` or `pi -p 'Explain this project'` normally. The wrapper passes arguments as separate values after the launcher's `--`; Pi interprets them inside Bubblewrap.

The calling pane's session determines access, not the current directory. The launcher preserves the physical working directory within a granted worktree or at the context root. In a member directory it appends the context's `AGENTS.md` unless context files are disabled. Outside the scope or after membership changes, launch fails without falling back to host Pi. The scope shares sandbox state but Pi still groups sessions by working directory. `--session-id foo` creates or opens an ID; `--session foo` looks up an existing ID or path. Use `--resume` and Tab to include other directories in the same sandbox.

Outside marked sessions, `pi` still calls host Pi. This is a convenience for interactive Zsh, not shell isolation: other shells, scripts and direct executable paths can bypass it.

### Pi preferences and extensions

Configure Pi on the host, then relaunch the Zipline agent pane. Each direct `sandbox pi` or `sandbox --broker pi` launch refreshes the profile, including for existing workspaces. Other commands (including `sandbox bash`) don't mount it.

- The launcher uses `jq` to select display and interaction preferences such as `tuiMode`, theme, editor padding and thinking visibility. The merge runs **inside** Bubblewrap. Changing these in a sandbox lasts until relaunch; removing a host preference restores Pi's default. Model selection, trust, sessions, credentials, proxy and shell configuration stay separate.
- Global instructions, keybindings, themes, prompts, extensions and skills (including `~/.agents/skills`) are linked to read-only mounts. Standard Stow links into the matching `~/.dotfiles/pi` and `~/.dotfiles/agents` paths work. If a sandbox already has a local resource at one of these paths, back it up and move it aside; the launcher won't overwrite it.
- Install npm Pi packages on the host. The sandbox uses the installed `npm/node_modules` tree, npm declarations and resource filters. Git packages, arbitrary local paths and nonstandard resource roots aren't imported. Install standalone extensions in `~/.pi/agent/extensions/` with their dependencies. Extensions run inside the sandbox, not in the broker.
- Treat shared resource directories as public to the sandbox, including supporting files. Keep tokens, sockets and private data out of them. Read-only mounts prevent edits through those paths, not reads or changes through a separately writable checkout.

## Manual use

```sh
cd ~/src/example
sandbox bash                     # offline shell; exit to return to the host
sandbox npm test                 # offline, if dependencies are present
sandbox --broker pi              # host models, no general network
sandbox --repo ~/src/example --broker pi --continue
```

With no `--repo`, the launcher walks physical parents to the nearest `.git` and keeps the current directory. `--repo DIR` requires a checkout root and starts there. Standalone Git checkouts and Zipline-style linked worktrees below `/home/USER` are supported. Manual invocation does not automatically widen the grant to a matching context. Check the printed writable path before working. There is no confirmation or rollback.

## Setup

From the dotfiles root, install the Stow packages and enable the socket (no separate npm install):

```sh
stow --no-folding bin pi-broker
systemctl --user daemon-reload
systemctl --user enable --now pi-broker.socket
# From a disposable checkout:
sandbox --broker pi --list-models
```

Put `~/.local/scripts` on `PATH`. This first version targets this machine's Arch-style merged `/usr`, Bash, GNU coreutils, util-linux, Bubblewrap 0.13.1 with unprivileged user namespaces, and these host-managed runtimes:

- Pi: `~/.pi/agent/install/current-version` and `releases/<version>` beneath the same install directory
- Node: `~/.local/bin/node`
- npm and npx: `~/.local/lib/node_modules/npm`

All commands currently require those runtimes. Update them outside the sandbox. Interactive Pi and Bash use Python 3 inside the sandbox to relay terminal size changes across `--new-session`. A bare interactive `sandbox bash` also uses util-linux `script` for a private controlling terminal, so Ctrl-C interrupts the foreground job without killing the pane. No terminal transcript is saved.

### Verification

Run `bash tests/verify-sandbox.sh` from the dotfiles root. Install the `pi` Stow package for the notification tests and the development dependencies in `pi/` for type checking. The suite also requires ShellCheck, jq, tmux, Git, Python 3 and ripgrep. It uses disposable checkouts, private tmux servers, a loopback listener and a fake broker, not the live model account. See [Phase 2C](sandbox-plan.md#phase-2c---verification-and-hardening) for the manual checklist.

If namespaces are denied, check the host's Bubblewrap/user namespace policy; don't run as root. Unexpected mounts under `/usr`, the checkout, state or runtime directories can block startup by design.

## Credentials and state

Zipline grants `--broker` only to sandboxed `pi`. For manual invocations request it explicitly. No broker socket is mounted for ordinary `sandbox bash` or `sandbox npm test`. A previously configured `ZIPLINE_SANDBOX_NETWORK=host` still grants full networking; remove it or set `none` and recreate the tmux session. Existing sandbox login files are not deleted; sign out of any old sandbox credentials separately.

The systemd user socket (`%t/pi-broker.sock`, mode 0600) activates the broker on demand. `pi-broker/.local/lib/pi-broker/` contains the host startup (`main.mjs`), inference policy (`broker.mjs`), HTTP handling (`server.mjs`) and the only broker file mounted into Pi (`extension.ts`). The extension uses HTTP over the socket, not TCP. `GET /models` returns filtered chat model metadata. `POST /stream` accepts a provider/model ID, transcript and limited generation options. Responses are newline-delimited Pi events. Tool calls return to the sandbox; the host does not run an agent or load project extensions. The host's managed Pi SDK handles authentication and refresh. The catalog includes available SDK chat models, not providers added by host extensions, classifiers or image-generation models.

After host `/login`, `/logout`, model configuration changes or `pi update`, run `systemctl --user restart pi-broker.service` and restart sandboxed Pi. Use `systemctl --user status pi-broker.{socket,service}` for diagnosis. To disable access stop both units and disable the socket; restart sandbox sessions after replacing the socket. `node --test tests/pi-broker.mjs` tests an isolated fake provider with the real Pi CLI and the installed Zipline extension in a private tmux server, without external requests. `PI_OFFLINE=1` suppresses Pi startup checks; Bubblewrap, not that variable, isolates networking.

For a single checkout, the private home, Pi agent directory and cache persist by canonical checkout path. To locate them on the **host**, use the same absolute root printed at startup:

```sh
repo=$(realpath ~/src/example)
key=$(printf %s "$repo" | sha256sum | cut -d' ' -f1)
state="$HOME/.local/state/sandbox/projects/$key"
printf '%s\n' "$state"
head -n 1 "$state/repository"
```

Moving a checkout creates fresh state; reusing its path **reuses the previous credentials and sessions**. Before replacing a checkout, stop its sessions, revoke any dedicated credentials, verify the marker, and remove or archive just that project's state. Never source files from it on the host. Removal does not undo checkout edits.

## Limits

- Working files are writable, including ignored files and secrets. Standalone checkouts also grant writable `.git` and hooks, unlike linked worktrees. Existing hard links, sockets or tools that run changed files outside the sandbox can cross this boundary. Review changes before running anything on the host. Project-local Pi extensions and npm scripts can read the project's persisted credentials, even offline.
- `/usr` is visible read-only except for a masked `/usr/local`. The Pi release, Node and npm are read-only. The sandbox uses synthetic `/etc` files, private `/tmp` and `/run`, a PID namespace and a minimal `/dev`. Online mode additionally shares resolver configuration and CA certificates.
- **Every process in a broker-enabled sandbox can consume your provider quota and send data via inference**, even with `--network none`. No per-client budget is enforced. Credentials stay on the host; the broker sees the transcript. Do not expose this socket to untrusted accounts or the network.
- `--network host` is **unfiltered host networking**, including localhost, LAN services and internet access. It is not limited to the model provider. No SSH agent, browser or desktop sockets are intentionally passed through.
- This assumes a trusted host, runtime, terminal and stable mount paths during setup. It shares the host kernel, standard streams and resources. It is not a VM or a boundary for hostile builds.

See [the phased plan](sandbox-plan.md) for remaining verification and later capabilities.
