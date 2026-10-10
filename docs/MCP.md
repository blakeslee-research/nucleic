# User MCP servers

This document covers Nucleic's support for user-defined MCP (Model Context Protocol) servers —
distinct from Nucleic's own MCP tool surface (knowledge graph, `host_exec`, the VM tools, git/gh
gates — see `KNOWLEDGE_GRAPH.md` and `ADAPTERS.md`). "User MCP servers" here means servers the user
(or a repository) has defined, that a coding-agent session should be able to call as MCP tools.

## Overview

A user MCP server is either:

- **Host-bridged** (`MCPServerPlacement.host`): Nucleic itself acts as the MCP *client* to the real
  server (spawned on the Mac, or reached over HTTP), and re-exposes it to the sandboxed harness as a
  small virtual MCP server that Nucleic controls end to end — every tool call, resource read, and
  prompt fetch passes through Nucleic's own approval gate before the real server ever sees it.
- **Container-local** (`MCPServerPlacement.container`): the real server process is started *inside*
  the session's sandboxed container, and the harness (Claude, Codex, …) talks to it directly and
  natively, the same way it would talk to any MCP server the user configured for it. Container
  placement requires a sandboxed project; on an unsandboxed project it is dropped with a warning
  (`MCPServerRegistry.launchSpec`, `Sources/NucleicCore/MCP/MCPServerRegistry.swift:208-211`).

Both kinds are defined once, in Nucleic's own registry or imported from files the harnesses already
read (`~/.claude.json`, a repo's `.mcp.json`, `~/.codex/config.toml`), and both can be scoped
per-project. Nucleic decides placement, approval policy, and — for host-bridged servers — every
tool-call decision; container-local servers get Nucleic's gate only where the harness's own approval
channel would otherwise be unavailable (see the per-harness table below).

## Concepts

### Sources and precedence

`MCPServerSource` (`Sources/NucleicCore/MCP/MCPServerConfig.swift`): `.nucleic` (defined directly in
Nucleic's UI), `.claudeUser` (imported from `~/.claude.json` top-level `mcpServers`), `.claudeProject`
(imported from `~/.claude.json`'s `projects[path].mcpServers` for a given project path),
`.mcpJSON` (imported from a repo's checked-in `.mcp.json`), `.codex` (imported from
`~/.codex/config.toml`).

When two sources define a server with the same name, `MCPServerRegistry.precedence()`
(`MCPServerRegistry.swift:307-315`) picks one: `nucleic` (5) > `mcpJSON` (4) > `claudeProject` (3) >
`claudeUser` (2) > `codex` (1). A server defined directly in Nucleic's settings always wins over
anything imported.

### Placement: host vs. container

Set per server (`MCPServerConfig.placement`), and overridable per project
(`MCPServerOverride.placement`, surfaced in the project sheet's "MCP Servers" card and in the global
Settings tab). Container placement always carries the caveat shown next to every placement picker in
the UI (`MCPPlacementCopy`, `Sources/NucleicApp/MCPServersSettingsTab.swift:6-11`): it puts the
server's full environment, including secrets, into the sandbox process's environment, so real
long-lived credentials should stay on host placement where Nucleic keeps them out of the container
entirely (see Secrets below).

### Approval modes

`MCPServerApprovalMode`: `.gated` (default) or `.autoAllow`. This is a per-server trust knob the user
sets explicitly; it is layered under, not instead of, the tool-risk ladder (see Architecture).
`.autoAllow` never applies to a call risk-classified as `.destructive` — a destructive tool call is
always at least asked once, even on an auto-allow server
(`MCPBridgedToolPolicy.preDecision`, `Sources/NucleicCore/MCP/MCPBridgedToolApproval.swift:61-86`).

### Trust for repo-sourced entries

`.mcpJSON` and `.claudeProject` are the two sources `MCPServerSource.isRepoSupplied` reports true
for — a checked-in `.mcp.json`, or an entry another tool wrote into `~/.claude.json` for a specific
project path, is code someone else can put in a repository you clone. Both are imported **disabled
and container-placed**, and are never launched on discovery — the importer reads the same
`isRepoSupplied` flag the registry's trust gate does, so the two cannot disagree about which sources
are untrusted (`MCPConfigImporter.parseEntries`,
`Sources/NucleicCore/MCP/MCPConfigImporter.swift:370-380`). The Settings and per-project UI show them
under "Found in <repo>" with the command line and the *names* (never values) of any env vars or
headers they would set, for review before enabling
(`MCPRepoSourced.reviewDetail`, `MCPServersSettingsTab.swift:88-105`).

Container placement is not just the import default for these entries: it is pinned.
`MCPServerRegistry.apply()` (`MCPServerRegistry.swift:361-373`) **refuses** a stored
`placement == .host` override for a repo-supplied source and warns once, and the two UI surfaces
offer no Host option for such a row at all (`MCPServersSettingsTab.repoSourcedRow`,
`ProjectMCPSettingsCard.row`). Host placement is what gives a definition the user's own machine,
their `PATH` and their filesystem, so a definition that arrived from a repository must not be able to
get there through a setting that carries no fresh review.

Enabling one records the SHA-256 of the **canonical JSON of that entry's own definition** — keys
sorted, no whitespace (`MCPCanonicalJSON`, `MCPConfigImporter.swift:56-112`) — in
`MCPServerConfig.sourceContentHash`, and stores it as `MCPServerOverride.trustedContentHash`. Per
entry rather than per file, because `~/.claude.json` is rewritten by the Claude CLI on almost every
run: a whole-file hash would invalidate trust for every `.claudeProject` server across every project
whenever anything in that file changed. Editing a *different* server in the same file now leaves
trust intact; editing the entry itself re-arms the review.

On every later resolution, `MCPServerRegistry.resolveDetailed` (`MCPServerRegistry.swift:97-190`)
compares the two hashes: if they no longer match, the server is treated as **needing review again** —
it does not silently keep running the old, trusted version, and it does not silently start running
the new one. This is a fail-closed design: a config with `sourceContentHash == nil` (or any
comparison that cannot be satisfied) also lands in "needs review," never in "trust anyway," and
Settings reports that same `.needsReview` state rather than calling it trusted
(`MCPRepoSourced.trust`, `MCPServersSettingsTab.swift:65-75`).

`${VAR}` / `${VAR:-default}` expansion (`MCPEnvExpansion.expand`,
`MCPConfigImporter.swift:14-52`) never happens at import, for any source. It happens once, inside
`MCPServerRegistry.expanding()` (`MCPServerRegistry.swift:283-342`), for **every** source — a
`.claudeUser`, `.codex` or `.nucleic` definition is user-authored and trusted by definition, so its
placeholders are substituted like any other. What the trust gate governs is only *whether a
repo-supplied entry gets that far*: the gate runs first, so an untrusted repo entry is dropped before
anything is expanded into it. A value that still looks like `${VAR}` after expansion (a variable
whose value is itself a reference) is reported as a warning rather than passed to the server as-is.

## Architecture

### The host bridge

`MCPHostBridge` (`Sources/NucleicCore/MCP/MCPHostBridge.swift`) is an actor that speaks MCP as a
*client* to each host-bridged server's real process (stdio) or endpoint (HTTP). It is the only thing
in Nucleic that ever launches a host-bridged server's actual command or opens its actual HTTP
connection.

- **Instance keying** (`instanceKey`, `MCPHostBridge.swift:215-225`): a stdio server is keyed by
  `(serverID, projectID)` — a fresh process per project, so one project's server crash or state
  doesn't affect another's. An HTTP server is keyed by `serverID` alone, since an HTTP endpoint has
  no per-project process to isolate.
- **Lazy start, idle stop**: an instance starts on first use and is torn down after
  `MCPHostBridge`'s idle timeout (600s default) if nothing has used it
  (`scheduleIdleStop`/`idleStop`, `MCPHostBridge.swift:362-381`).
- **Restart backoff**: on an unexpected exit, `session()` (`MCPHostBridge.swift:248-345`) restarts
  the instance up to 3 times per rolling 300-second window, with exponential backoff (`2^(n-1)`
  seconds, capped at 4s) between attempts. After the third restart in the window,
  `restartsExhausted` is set and no further automatic restart is attempted — Systems (see below)
  surfaces a "failed — gave up, Restart to retry" row and a manual Restart button.
- **`probe(config:)`**: starts a server outside any session scope just long enough to read its
  handshake and tool list, then stops it — this is what backs the "Test" button in Settings.
- **Retired sessions**: `detach(scope:)` records the session id, and any later `attach` for it throws
  `MCPBridgeError.detached` instead of re-attaching (`MCPHostBridge.swift:54-56,131-155,259-268`).
  Teardown and a late in-flight request genuinely race — the harness's own MCP client can still be
  mid-`tools/call` when the session ends — and without this the late request re-attaches to the
  instance the detach was releasing, keeping a server alive with nobody left to stop it. The rule for
  clearing a retirement is deliberately narrow: **only a fresh `registerBridgedServers` does**, via
  `reactivate(scope:)` (`MCPApprovalServer.swift`, after the non-empty guard). An incoming
  `initialize` does not, because the harness's client is exactly the party racing the teardown. The
  retirement set is a 256-entry FIFO; a session id that ages out has long since stopped issuing
  calls. On the proxy side the same condition surfaces as the ordinary retired-registration JSON-RPC
  error (`-32601`, "MCP server is no longer registered for this session") rather than as a tool
  failure, since the tool did not misbehave.

### Virtual servers on the control relay

Each host-bridged server is re-exposed to the harness as its own tiny Streamable-HTTP MCP server at
`/mcp/servers/<name>` (`MCPLaunchSpec.bridgedPath(for:)`, `Sources/NucleicCore/MCP/MCPLaunchSpec.swift:135-137`)
on the same control-relay HTTP server that already hosts Nucleic's own `nucleic` MCP server and the
git/gh/command approval endpoints (`MCPApprovalServer`,
`Sources/NucleicCore/Claude/MCPApprovalServer.swift`; see `VSOCK_CONTROL_PLANE.md` for how that
server reaches a container). Requests are authenticated by the same per-run bearer token as every
other endpoint on that server.

`handleBridgedMCP` (`MCPApprovalServer.swift:2234-2403`) is the JSON-RPC dispatcher for these virtual
servers: `initialize`, `ping`, `tools/list`, `tools/call`, and (gated the same way) `resources/read`,
`resources/subscribe`, `prompts/get`. List-type methods (`resources/list`, `prompts/list`) are not
gated — only methods that read or execute something are.

Every bridged tool's identity, as seen by the harness and by every approval decision, is the
qualified name `mcp__<serverName>__<toolName>`
(`MCPBridgedToolCall.qualifiedName`, `Sources/NucleicCore/MCP/MCPBridgedToolApproval.swift`).

### Risk and approval

`MCPToolRisk.risk(for:)` (`Sources/NucleicCore/MCP/MCPBridgeProviding.swift:89-113`) maps a tool's
MCP annotations onto Nucleic's existing risk ladder (`unknown` / `readOnly` / `write` /
`destructive`):

- No annotations at all → `.unknown` (Auto approval mode still asks).
- `destructiveHint == true` is checked **before** `readOnlyHint` — a tool claiming both is treated as
  destructive.
- `readOnlyHint == true` (and not destructive) → `.readOnly`.
- Annotations present but every hint nil → `.unknown` (a title with no hints says nothing about
  effect).
- Anything else → `.write`.

`readOnlyHint` is supplied by the server being gated, so it is treated as a hint, not an authority:
it only ever buys a tool a skipped prompt under Auto approval mode, never broader access.
`MCPBridgedToolPolicy.preDecision` (`MCPBridgedToolApproval.swift:61-86`) is the single function
every backend calls to turn `(approvalMode, risk, rememberedDecision)` into a decision:

- `.autoAllow` server: allowed immediately, **except** `.destructive` calls, which are never
  auto-allowed and are never satisfied by a remembered "allow always" decision either.
- `.gated` server: `.readOnly`/`.write` calls may be satisfied by a remembered decision; `.unknown`
  and `.destructive` always prompt.

This is the one shared decision point across Claude, Codex, and Grok — see the per-harness table for
how each backend wires its own approval channel to it.

### Per-project process isolation

Host-bridged stdio instances are keyed by `(serverID, projectID)` at the bridge layer (above), so two
projects using the same server definition get independent processes. `MCPBridgeScope`
(`MCPLaunchSpec.swift:193-203`) carries `projectID`/`sessionID`/`worktree` through every bridge call.

That `projectID` is the **run's own** project, resolved with the launch spec and carried on it
(`MCPLaunchSpec.projectID`, set by `MCPServerRegistry.launchSpec(from:secrets:sandboxed:projectID:)`
and read by the backends at `ClaudeCodeBackend.swift:1224-1231`). It is deliberately not derived from
the servers in the list: only project-scoped imports set `MCPServerConfig.projectID`, so a run whose
servers are all global would otherwise hand the bridge a nil project and share one stdio child
process with every other project's session.

### Lifecycle summary

`idle → starting → running`, with `failed` (crashed, may auto-restart per the backoff above),
`stopped` (deliberately stopped, e.g. via Systems), and `missingRuntime` (container-local only — the
executable was confirmed absent inside the container) as terminal-ish states
(`MCPServerStatus.State`, `Sources/NucleicCore/MCP/MCPServerStatus.swift`).

## Per-harness behaviour

| | Claude Code | Codex app-server | Codex exec | Grok Build | Grok ACP / generic ACP |
|---|---|---|---|---|---|
| **How bridged servers are injected** | `--mcp-config` document lists `nucleic` first, then each bridged server pointed at its `/mcp/servers/<name>` virtual path, then container-local entries (`MCPApprovalServer.mcpConfigJSON`, `MCPApprovalServer.swift:1975-2009`) | `-c mcp_servers.<name>.*` TOML overrides from `CodexGateOwnership.mcpServerArgs` (`Sources/NucleicCore/Codex/CodexGateOwnership.swift:66-116`) | same `mcpServerArgs`, called with `exec: true` | written into a marker-delimited block in the worktree's `.grok/config.toml` (`GrokMCPConfig`, `Sources/NucleicCore/Grok/GrokMCPConfig.swift`) — `grok` has no CLI flag for MCP | ACP-native `mcpServers` array on `session/new`/`session/load` (`GrokACPBackend.mcpServers`, `Sources/NucleicCore/Grok/GrokACPBackend.swift:597-648`) |
| **How container-local servers are injected** | same `--mcp-config` document, literal env only (secrets travel via the harness process env, not the file) | same TOML overrides, `default_tools_approval_mode` left at Codex's default so Codex's own approval path applies | same overrides, but pre-approved (`exec: true`) because `codex exec` has no interactive approval channel at all | same `.grok/config.toml` block | same ACP `mcpServers` array, `env` as an array of `{name,value}` objects |
| **Avoiding a double prompt** | bridged server names are pre-allowed via `--allowedTools` (`mcp__<name>`) so Claude's own permission layer never intercepts the call — the prompt still happens, inside Nucleic's `handleBridgedMCP` dispatch | `-c mcp_servers.<name>.default_tools_approval_mode="approve"` for bridged servers, so Codex's own approval prompt is skipped and Nucleic is the sole gate; `concernsNucleicMCP`/`gateBridgedTool` also auto-allow requests that are actually about a Nucleic-gated server identity (`CodexAppServerBackend.swift:893-1192`) | same, plus `features.guardian_approval=false` disables Codex's own containerized review layer entirely (`ADAPTERS.md` §2.4.1) | Grok's `PreToolUse` hook is the single approval seam for every tool, bridged or not — no separate double-prompt risk | ACP's `session/request_permission` is the seam; bridged tool calls route through the same `MCPBridgedToolPolicy.preDecision` before Nucleic answers that request |
| **Where secrets travel** | never in the `--mcp-config` file; container-local secrets ride the harness process environment via `MCPContainerServer.shellLaunch(secretEnvPrefix:)` | same shell-wrapper mechanism, harness env merged into the Codex child process env | same | never written into `.grok/config.toml` (git-excluded anyway via `.git/info/exclude`, `GrokWorktreeExclude`); container-local secrets via the same shell wrapper | container-local secrets via the same wrapper; HTTP bridged secrets go into the `headers` array Nucleic already resolved server-side |
| **Resume handling** | bridged server group re-registers on resume; a generation guard (`isCurrentBridgedGroup`) rejects stale responses from a suspended approval after a long gap, and the bridge itself refuses to re-attach a session it has already detached (see The host bridge) so a late call cannot revive a released instance | same virtual-server wiring re-established per resumed thread | one-shot; no resume-time MCP concern | `.grok/config.toml` is rewritten (self-healing strip-and-replace) on every run, including resumes | ACP `session/load` re-sends the same `mcpServers` descriptor set |
| **Native passthrough interaction** | when `ExternalAgentIntegrationSettings.allows(.mcp, model:)` is on for the model, Nucleic drops `.claudeUser`/`.claudeProject`/`.mcpJSON` from what it manages (`MCPNativePassthrough.applying`) so Claude reads those itself instead of double-launching them, and emits a transcript note naming what was left to the harness | same opt-in drops `.codex`-sourced entries so Codex's own `~/.codex/config.toml` servers aren't also bridged | same as app-server | not applicable — Grok has no native MCP config of its own to defer to | not applicable |

Host (unsandboxed) Codex runs advertise no Nucleic MCP surface at all — the standing decision
described in `ADAPTERS.md` §2.4.2 — so user MCP servers on a host Codex run rely entirely on Codex's
own native config, not on Nucleic's bridge.

## Container-local servers

- **Preflight**: before a sandboxed session starts, `SessionController.preflightContainerMCP`
  (`Sources/NucleicCore/SessionController.swift:1653-1705`) probes `command -v <cmd>` for each
  container-local server's executable inside the actually-running container (10s timeout per probe,
  `probeContainerCommand`, `SessionController.swift:1707-1745`). Results are cached by
  `MCPContainerRuntimeProbeCache` with asymmetric TTLs — 300s for a resolved probe, 30s for a timed-out
  one, so a slow-but-eventually-fine container is re-checked far sooner than a confirmed-missing one.
  `MCPContainerPreflight.applying` (`Sources/NucleicCore/MCP/MCPLaunchResolver.swift:129-172`) is the
  pure policy: **confirmed missing** → dropped, reported `missingRuntime`; **timed out** → kept
  (treated as a soft signal, not a hard failure) and reported `idle`.
- **Status**: `MCPContainerStatusBoard` (`Sources/NucleicCore/MCP/MCPContainerStatusBoard.swift`) is a
  per-session actor that other components report container-local server state into; Systems merges
  this with host-bridged status for display (see below). Only Claude Code's harness currently reports
  container-local MCP state back into this board — Codex, Grok, and ACP runs launch their
  container-local servers without a status feed, which Systems' own copy calls out explicitly
  (`ControlPanelView.swift:292-294`, "reported by Claude Code").
- **`uv`/`uvx` in the image**: Astral's Python tool runner is installed, pinned, and checksum-verified
  in the agent container image (`hydrangea/os/images/agent/Dockerfile`), so a container-local server defined as
  `uvx <package>` (a common way to ship a Python-based MCP server without a pre-built environment)
  works out of the box.
- **Secrets**: exactly the same shell-wrapper mechanism as every other backend —
  `MCPContainerServer.shellLaunch(secretEnvPrefix:)` (`Sources/NucleicCore/MCP/MCPLaunchSpec.swift:71-101`)
  builds a `/bin/sh -c ... exec ...` script that re-exports each secret from a prefixed variable
  (`harnessKey(prefix:key:)`) read out of the launching process's own environment, so a resolved
  secret value is never written into argv, into a generated config file, or into a status record.
  Both halves of a holder name are collision-proofed, because a holder is just an environment
  variable and the last writer of a name wins: the per-server prefix folds the server name to
  `[A-Z0-9_]` **and appends the first 8 hex of SHA-256 of the unfolded name**
  (`harnessSecretEnvPrefix`, `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:42-47`), so
  `github-api` and `github_api` get distinct prefixes; and `harnessKey(prefix:key:)`
  (`MCPLaunchSpec.swift:113-121`) appends the same kind of suffix to the *key* half only when folding
  actually changed it, leaving the common `API_KEY` case readable. When several
  servers' `harnessEnv` dictionaries are merged into one process environment,
  `MCPHarnessEnvMerge` (`MCPLaunchSpec.swift:162-239`) is **first-claim-wins and loud**: a
  second server claiming a holder already held by another is skipped, not overwritten, and the
  collision is reported both as a caller-visible warning and on `mcpHarnessLog.error`. The warning
  names the holder and the two servers and never contains either value.

## Settings and Systems UI

- **Settings → MCP Servers** (`Sources/NucleicApp/MCPServersSettingsTab.swift`): three groups —
  "Nucleic servers" (defined directly, add/edit/remove via `MCPServerEditorSheet`), "From Claude
  Code"/"From Codex" (imported, non-repo sources, each row has an Enabled toggle plus Placement and
  Approval pickers that write a global `MCPServerOverride`), and one "Found in `<project>`" section
  per project that has repo-sourced entries, each shown with `MCPRepoSourced.reviewDetail` and an
  Enable toggle that also records the trust hash (`setTrust`, `MCPServersSettingsTab.swift:255-259`).
  A repo-sourced row has **no Placement picker** — the definition came from the repo, so the choice
  to run it outside the sandbox is not the repo's to offer; the row says it runs in the sandbox
  instead (`MCPPlacementCopy.repoSuppliedContainerOnly`), matching the registry, which pins these to
  `.container` and ignores a `.host` override.
  A status dot next to each row (green running / red failed / grey otherwise) merges every session's
  reported status for that server, biased toward whichever state is most informative right now —
  a live state always outranks a stale terminal one (`MCPStatusMerge.rank`,
  `MCPServersSettingsTab.swift:17-42`).
- **`MCPServerEditorSheet`**: stdio or HTTP transport, argument parsing with shell-style quoting
  (`MCPServerEditorLogic.parseArguments`), and per-row environment/header values that can be marked
  Secret. The keychain is the one store a failed save can leave litter in, so `save()` is ordered
  and transactional (`MCPServerEditorLogic.save(draft:secrets:commit:)`,
  `MCPServerEditorSheet.swift:49-89`): the draft is built and `config.validate()`d **first**, so a
  draft that was never going to save writes nothing; only then is each typed secret written to
  `store.mcpSecrets`; and if the commit (`upsert`) or a later write throws, every reference written
  during this save is removed before the error is rethrown. Secret writing goes through
  `MCPEditorSecretWriting` so the ordering is testable against an in-memory store.
- **Project sheet → MCP Servers card** (`ProjectMCPSettingsCard`, `Sources/NucleicApp/Sheets.swift:645-710`):
  per-project overrides only — Enabled is a three-way Inherit/On/Off picker, Placement and Approval
  are Inherit-or-override pickers, except that a repo-sourced row gets the same treatment as in
  Settings: no Placement picker, `MCPPlacementCopy.repoSuppliedContainerOnly` instead
  (`Sheets.swift:698`). These overrides are held in the sheet's own `@State` and only
  committed to the project record when the project sheet itself is saved
  (`Sheets.swift:231-233,613`).
- **Control Panel → Systems → MCP Servers** (`ControlPanelView.mcpServersSection`,
  `Sources/NucleicApp/ControlPanelView.swift:274-343`): host-placed servers are listed flat, each with
  Stop/Restart buttons that call `store.mcpStop`/`store.mcpRestart` against the bridge directly.
  Container-placed servers are grouped by the container they were reported from (falling back to a
  session-id-prefixed bucket if the container name isn't known yet), so unrelated sessions' servers
  never appear merged into one list. A row whose bridge instance has exhausted its restart budget
  reads "failed — gave up, Restart to retry" rather than a bare state name
  (`mcpStateLabel`, `ControlPanelView.swift:328-330`).

## Security model and threat notes

**What is protected:**

- Every host-bridged tool call, resource read, and prompt fetch passes through Nucleic's own
  approval gate (`handleBridgedMCP`) regardless of harness — a bridged server cannot act without
  Nucleic seeing and risk-classifying the call first.
- Repo-sourced server definitions (`.mcp.json`, Claude-project entries) are never auto-run; both
  sources import disabled and container-placed, enabling one pins the content hash of that entry's
  own canonical JSON, and any later change to the entry forces another review before the (possibly
  different) command runs again. A repo-sourced entry also cannot be moved to host placement: the
  registry ignores a `.host` override for one and neither UI offers the choice.
- Resolved secret values are never written to argv, to a generated MCP config file on disk, or into
  any status/log record — they travel only through the launching process's own environment, via the
  `shellLaunch`/`harnessKey` wrapper mechanism. Holder names are hash-disambiguated and merged
  first-claim-wins, so one server cannot capture another's secret by choosing a name that folds to
  the same variable.
- Files Nucleic writes that contain a credential are created with the restrictive mode rather than
  chmod'd afterwards, and a pre-existing one is tightened: `.grok/config.toml` ends up 0600 whether
  or not Nucleic created it, because the block Nucleic writes into it holds a bearer token.
- Names of files Nucleic writes are not derived from secrets: the Claude `--mcp-config` filename
  uses a random suffix, so the relay token cannot be read out of a process listing or a directory
  entry.
- Container placement without a sandboxed project is refused outright (dropped, not silently
  downgraded to host).
- Destructive-risk tool calls are never satisfied by an `.autoAllow` server setting or by a
  remembered "allow always" decision — they always prompt at least once.

**What is not fully protected:** the trust hash covers an entry's *definition*, not what the command
it names will do later — a trusted `npx some-server` re-runs whatever that package resolves to today.
Container placement is an isolation boundary for the server process, not for its secrets: a
container-placed server's environment, secrets included, is in the sandbox's process environment by
construction, which is what `MCPPlacementCopy.secretsCaveat` says beside every placement control.
And Nucleic's approval gate covers host-bridged calls only; a container-local server talks to its
harness directly, so it is governed by that harness's own permission model and by the sandbox, not by
`handleBridgedMCP`.

**Fail-closed rules to know:** a repo-sourced entry with no recorded hash, or a hash that no longer
matches, is treated as needing review — never as trusted by default. A container-local server whose
executable is confirmed missing is dropped, not silently retried forever. A host-bridged instance
that exhausts its restart budget stops retrying rather than looping.

## Troubleshooting

Status states shown in Settings and Systems (`MCPServerStatus.State`):

- **`failed`** — the bridge (host) or the container-local process attempt exited unexpectedly. Check
  `lastError` on the row. For a host-bridged server, `restartsExhausted` distinguishes "will retry
  automatically" from "gave up after 3 restarts in 5 minutes, use Restart."
- **`missingRuntime`** — container-local only: the preflight probe confirmed the server's command is
  not on `PATH` inside the running container. Install it in the project's environment or the agent
  image, or switch the server to host placement.
- **"needs review" / repo-sourced entry not running** — the source file's content hash no longer
  matches what was trusted (or it was never trusted). Open Settings (or the project's MCP card),
  review the command/args/env-var-names shown, and re-enable.
- **"gave up" (`restartsExhausted`)** — the host-bridged instance hit 3 restarts within 5 minutes and
  stopped retrying. Use the Restart button in Systems; if it keeps failing, use Test in Settings to
  see the raw handshake/tool-list error.
- **Test**: the "Test" button in Settings (`store.mcpTestConnection` → `MCPHostBridge.probe`) starts
  the server outside any session, reads its `initialize`/`tools/list` response, and reports the tool
  count — useful for checking a definition before attaching it to a real session.
- **Logs**: host-bridged server stdio/stderr and lifecycle events are wherever `MCPHostBridge`'s
  process logging lands (standard Nucleic app log); container-local server output is inside the
  container's own process tree and is visible however other container-local process output is
  (container logs / the session's own tool-call transcript once the harness calls it).

## Known limitations

- **`MCPLaunchResolver.resolve` does not forward its `environment:` to the registry.** The
  environment argument reaches the importer but not `registry.resolveDetailed`
  (`Sources/NucleicCore/MCP/MCPLaunchResolver.swift:71-75`), which therefore expands `${VAR}` against
  `MCPConfigImporter.defaultEnvironment()`. Identical for every current caller, since none passes a
  non-default environment — but a caller that did would see its overrides honoured at import and
  ignored at expansion.
- **Harness-env collisions are logged, not surfaced in the transcript.** `MCPHarnessEnvMerge` returns
  a warning per skipped holder and writes `mcpHarnessLog.error`. Every call site goes through the
  merge, but only some carry the warnings onward: the Codex backends
  (`CodexAppServerBackend`/`CodexExecBackend`) do not render `mcpServerArgs`' warnings into the
  session transcript, and `GrokACPBackend.mcpHarnessEnvironment(for:)` returns only the environment,
  so on those harnesses the log is the only place a collision is visible.
- **Two servers can still claim the same holder by claiming the same name.** The hash suffix
  disambiguates *folding*, not identity: two definitions that are genuinely both called `github` in
  one launch produce one holder, and the merge keeps the first and warns. That is the intended
  fail-closed choice (no silent overwrite), but the second server does launch without its secret.
- **Old `.claudeProject` trust records re-arm once.** Trust hashes are now per-entry canonical JSON
  rather than whole-file, so a `.claudeProject` entry trusted before this change has a stored hash
  that cannot match the new one and shows as "needs review" until it is re-enabled once.
- **Only Claude Code reports container-local MCP status.** Codex, Grok Build, and ACP runs launch
  container-local servers without feeding `MCPContainerStatusBoard`, so Systems has no live state for
  those servers on those harnesses — see the UI section above.

## Manual smoke recipe

1. In Settings → MCP Servers, add a Nucleic server (`+ Add MCP Server`): name it e.g. `fs-test`,
   stdio transport, command `npx` with arguments `-y @modelcontextprotocol/server-filesystem /tmp`
   (or any known-good stdio MCP server, e.g. a simple echo server), placement **Host**, approval
   **Gated**, Enabled on. Save.
2. Use **Test** on the new row — confirm it reports a tool count back (this exercises
   `MCPHostBridge.probe` without needing a session).
3. Start a sandboxed Claude Code session against any project. Confirm the tool shows up as
   `mcp__fs-test__<toolname>` when the model tries to use it or lists available tools.
4. Trigger a call to that tool from the session. Confirm Nucleic's approval prompt appears (unless
   the tool is read-only-annotated and the mode allowed it), and that approving it returns the real
   tool's output through to the transcript.
5. Flip the server's placement to **Container**, save, and start a new sandboxed session. Confirm the
   server now starts as a real MCP server inside the container (harness-native tool listing, not a
   `mcp__fs-test__` bridged name unless the harness's own naming convention happens to match) and
   still functions.
6. Check Control Panel → Systems → MCP Servers: the host run should show the server under the flat
   host list with Stop/Restart controls; the container run should show it grouped under its
   container's bucket.
