# Zipline sandbox roadmap

**Status: proposed.** The commands, menu options and defaults below are design targets, not current features. See the [operator guide](sandbox.md) for current behavior and the [architecture](zipline-architecture.md) for trust boundaries.

The first priority is to let someone fetch upstream changes without also authorizing every process in the VM to push commits. The broader goal is to grant only the access a task needs, limit how long it lasts and show what used it.

## What stays the same

- Keep Pi, editors, shells, builds and Docker inside one VM per workspace. Keep persistent disks as the default. Do not mount a writable host checkout, shared home, SSH agent or host Docker socket.
- Treat the whole guest as one trust domain. A grant made for one command is available to dependencies, containers and background processes too. A guest process name is not proof of identity.
- Keep permission decisions, credentials and enforcement on the host. A blocked request is information, not a recommendation to approve it. Never retry a failed sandbox launch on the host.
- Deny external web access by default. Keep native DNS policy synchronized with HTTP permissions and fail closed if an update cannot be confirmed.
- Preserve detached work. Expire high-impact permissions rather than shutting down a VM just because nobody is typing.

## Delivery order

| Priority | Change | User-visible outcome |
| --- | --- | --- |
| 1 | Separate GitHub fetch and push | Pull changes without granting publication rights |
| 2 | Expiring network grants | Open the web for five minutes without remembering to revoke it |
| 3 | Network activity history | See which destinations used a grant |
| 4 | Disposable workspaces | Run unfamiliar code without changing an existing workspace disk |
| 5 | Download-only grants and presets | Install dependencies with narrower access than a full origin grant |
| 6 | Inference controls | Bound provider usage and pause it from the host |
| 7 | Unattended capability expiry | Limit exposure while builds and agents continue running |
| 8 | Sensitive file import warnings | Review likely secrets before copying a directory |
| 9 | Restricted review profile | Review a change in a fresh VM with no publication capability |

## Phase 1: Narrow and observe grants

### 1. Separate GitHub fetch and push

Today [`vm-github.mts`](../bin/.local/lib/zipline/vm-github.mts) assigns `git-upload-pack` and `git-receive-pack` the same grant. Split them by Git service, including each service's discovery request. HTTP method alone cannot distinguish fetching from pushing.

- Offer repository fetch access independently of push access. Label fetch as repository-wide, not branch-limited.
- Scope push to the approved repository and destination branch. Offer one push or access until VM shutdown, not permanent push by default. Require extra confirmation for the default branch, `main` and `master`.
- For one-shot approval, show the repository, destination and old/new commit IDs in the host picker. Bind approval to that exact update. Consume it atomically before forwarding the authenticated update, not on discovery. A failed send requires fresh approval.
- Migrate existing combined grants to fetch-only or require reapproval. Never silently restore push rights. Keep GitHub branch protection responsible for reviews, ancestry and workflow restrictions.

**Acceptance:** fetch succeeds while push is denied, even with broad web access. A changed commit, changed branch, replay or concurrent second update cannot reuse one approval. Retain the existing restrictions on tags, deletions and multi-ref pushes.

### 2. Expiring network grants

Extend [`vm-network.mts`](../bin/.local/lib/zipline/vm-network.mts) and the [host picker](../bin/.local/lib/zipline/host/network-menu.mts) with **5 minutes** and **30 minutes** alongside **until VM stops**. Keep **always** for exact origins. Prefer no permanent broad web grant; explicitly handle existing saved web grants during rollout.

- Show remaining time and whether another grant still covers the destination. Temporary grants never survive a restart.
- Enforce deadlines on the host when checking requests as well as scheduling revocation. Use the existing serialized native DNS update and acknowledgment path. Preserve DNS access needed by other live grants.
- State the boundary clearly: expiry denies new requests. It cannot recall data already sent, cancel every in-flight request or clean a persistent disk.

**Acceptance:** exercise expiry while attached, detached and after host sleep. Test overlapping origin and web grants, simultaneous renewal and expiry, and failed native updates. Confirm that a stale DNS policy cannot leave the VM running with broader access.

### 3. Network activity history

Extend the existing blocked-destination view with a bounded, host-owned, per-boot summary of allowed and denied HTTP requests. Show origin, method, counts, first/last activity, decision and authorizing grant. Record grant creation, expiry and revocation separately. Add byte counts only where reliable.

Keep paths, queries, request bodies, headers and credentials out of the history. Treat hostnames as untrusted and potentially sensitive. Do not persist them by default. Distinguish HTTP activity from DNS, inference and traffic the hooks do not observe.

**Acceptance:** after a temporary web grant expires, the user can identify the origins used and selectively grant them. High-cardinality traffic cannot grow memory without bound or evict all permission-change events. No automatic approval follows from the history.

## Phase 2: Isolate risky work and constrain routine access

### 4. Disposable workspaces

Proposed command: `zl --ephemeral DIRECTORY`.

Start from a fresh prepared template and import committed project state, not a copy of the persistent workspace disk. Use a distinct launch identity, no inherited grants, no previous chats or caches and no authenticated writes by default. Clearly label disposable sessions before launch and while attached. Explain how to export work before shutdown.

**Acceptance:** a disposable session cannot reattach to, mutate or delete the persistent workspace. Detaching preserves the running session; stopping discards only its disposable state. Test failed startup, controller crashes, stale disk cleanup and simultaneous launches. Verify that the next session starts clean.

### 5. Download-only grants and presets

Introduce a narrower alternative to unrestricted origin access. Start with an explicit HTTPS origin, `GET`/`HEAD`, no request body and conservative path, query and header rules. Recheck redirects. Make unsupported requests visible rather than silently widening access.

Pilot one opt-in Node package download preset. Use real installation traces to decide which additional origins and operations are necessary before adding Python, Go or Docker presets. Keep presets on the host and show their scope before approval.

**Limit:** downloads are not an exfiltration barrier. An allowed service can receive information in URLs, headers and request patterns. Presets also do not make downloaded code trustworthy.

**Acceptance:** a representative locked install works with the documented policy. Publishing, unapproved redirects and requests outside that policy remain blocked. Show when a broader active grant overrides the narrower choice.

### 6. Inference controls

The [inference bridge](../bin/.local/lib/zipline/vm-broker.mts) keeps provider credentials off the guest, but all guest processes can use inference even when web access is disabled.

- Add a host-side pause switch, per-workspace concurrency limits and a usage summary. Define what happens to active turns when paused.
- Add optional model restrictions and token or cost budgets. Define the accounting period and persistence across VM restarts. Distinguish estimates from enforceable limits; do not advertise a hard spending cap without reliable accounting.

**Acceptance:** parallel clients share the same limits. Restarting a VM does not reset a persistent budget. Pausing prevents new turns without closing the workspace. Usage summaries contain no prompt or response content.

## Phase 3: Safer unattended work, imports and reviews

### 7. Unattended capability expiry

Reuse the deadline mechanism from item 2 for temporary push access and LAN forwarding. Prefer a fixed maximum lifetime for high-impact grants: guest-generated traffic must not keep them alive indefinitely. Show expiry and renewal in the host picker. Preserve the existing attachment requirement for clipboard writes.

**Acceptance:** a detached build continues, but expired LAN routes stop accepting connections and disconnect existing clients. Reattaching does not restore expired permissions.

### 8. Sensitive file import warnings

Before copying a plain directory, flag likely secrets such as `.env`, `.env.*`, private keys and service-account files. Show relative paths, not contents. Offer review, exclusion or cancellation. Apply exclusions to the actual import without weakening existing file, link and mount checks.

Keep Git history separate: excluding a working-tree path does not remove earlier commits. Explain that distinction and evaluate optional history scanning separately. A clean scan is not proof that there are no secrets.

**Acceptance:** excluded files never reach the guest. Cancellation publishes no disk. Changed files and unsafe paths cannot bypass existing import checks between preview and copy.

### 9. Restricted review profile

Proposed command: `zl --review DIRECTORY`. Build on disposable mode rather than introducing another VM backend. Enable inference, disable authenticated push, desktop bridges and LAN forwarding, and start with external web access denied. Show the remaining inference channel explicitly.

Allow local edits and tests inside the disposable copy. The guarantee is that review work cannot alter the persistent workspace or use Zipline's authenticated publication path, not that a root-capable guest cannot write files.

**Acceptance:** normal grant controls cannot enable prohibited capabilities in review mode. Switching to a development session requires an explicit new launch. No disk state or permissions carry over.

## Verification and rollout

Ship each item independently with operator documentation, denial tests and explicit handling of existing saved state. Start with portable policy tests, then exercise real enforcement on an installed host:

```sh
bash tests/verify-sandbox.sh --portable
bash tests/verify-sandbox.sh --host
```

For every Gondolin upgrade, requalify default-deny networking, DNS before HTTP hooks, private and host address filtering, redirects, grant expansion and revocation, failed policy updates and shutdown. Test the actual backend Zipline uses rather than assuming another project's backend behaves identically. See the [recovery and upgrade guide](sandbox-recovery.md).

## Projects informing the plan

These are design references, not audited dependencies or evidence that a particular control is sufficient.

- [pi-subagent](https://github.com/vegardx/pi-subagent): host-controlled Git handoffs, separate reader/writer workflows and cumulative budgets.
- [Pot egress policy](https://github.com/heyhuynhgiabuu/pot/blob/HEAD/src/sandbox/egress.ts): expiring one-shot approvals and method-aware request checks.
- [pi-mounts](https://github.com/bry-guy/pi-mounts/blob/HEAD/src/vm.ts): role-specific permissions and path-restricted egress.
- [pi-roam-gondolin](https://github.com/badlogic/pi-roam-gondolin): idle shutdown, explicit allowlists and backend-specific checks.
- [Tuor](https://github.com/codethief/tuor): disposable copy-on-write VM disks and selective persistence.
- [Muaddib](https://github.com/pasky/muaddib/tree/HEAD/src/agent/gondolin): network approvals, destination validation and filesystem limits.
- [pi-chat](https://github.com/earendil-works/pi-chat) and [pi-gondolin](https://github.com/pasky/pi-gondolin): alternative workspace and tool isolation models.
