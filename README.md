# Nucleic

**Nucleic is where agents live.**

A native macOS cockpit for running many AI coding agents in parallel. Every session is a real
agent CLI running as a managed subprocess in its own git worktree and branch, with a live
streaming transcript, risk-classified native approval prompts, and merge-back through a
serialized merge queue.

Swift 6 + SwiftUI. Requires macOS 27 or later on Apple silicon.
Current version: see [`VERSION`](VERSION).

---

## What is Nucleic

Most agent tooling gives you one agent in one terminal. Nucleic gives you a fleet.

Each session Nucleic starts is an ordinary agent CLI — `claude`, `codex`, `grok`, or an
[ACP](https://agentclientprotocol.com)-speaking agent — launched as a subprocess and driven over
its native wire protocol. Nucleic owns everything around that process: it creates the worktree
and branch the agent works in, streams and persists the transcript, intercepts every tool call
that needs a human decision, classifies its risk, and shows a native approval prompt. When the
work is done, the branch can go back through a merge queue that serializes merges into the trunk
so parallel sessions don't collide.

Around that core sit three platform layers — **Carbon** (durability), **Covalence** (network),
and **Control** (managed execution) — plus a sandboxing stack of containers and VMs the agents
themselves can drive as tools.

## Feature highlights

- **Parallel sessions, real isolation.** Every session gets its own git worktree and branch.
  Sibling agents editing the same repo never share a checkout.
- **Five agent backends, one event stream.** Claude Code, Codex (app-server), Codex exec, Grok,
  and a generic ACP backend all normalize into a single `AgentEvent` stream, so the UI, the
  transcript log, and the mesh see one shape regardless of provider.
- **Risk-classified approvals.** Tool calls are classified before they reach you; destructive
  operations surface as native prompts with the actual command, diff, or target. Always-allow
  rules are in-memory and scoped to the session — they are not persisted across launches.
- **File locking with deadlock recovery.** The lock ledger lives in Carbon, so concurrent agents
  coordinate writes through a durable, replicated record rather than an in-process guess.
- **Merge queue + autoship.** Serialized merge-back with conflict coordination, gated to Control
  projects.
- **Orchestra.** Supervisor/worker fan-out: one agent decomposes a task and dispatches workers
  with path-enforced write scopes, each an ordinary observed session with its own transcript.
- **Sandboxed compute as agent tools.** Agents can spawn throwaway Linux containers, drive a
  disposable Linux or macOS VM headlessly, or operate its screen through computer-use — all
  served by Nucleic's in-app MCP server.
- **Mesh + remote.** Pair devices, transfer sessions, dispatch runs to any free machine, and
  approve or drive sessions from an iPhone or iPad.

## The three layers

### Carbon — the data layer

Mandatory durability and replication. Carbon takes content-addressed, encrypted, sharded
snapshots of worktree state, git history, and native agent transcripts — and holds the **file
lock ledger**, so locking is durable and replicated rather than process-local. Carbon runs even
in a mesh of one: with no peers, it still snapshots locally. A **Carbon Copy** is a durable
replica on another device, and the Carbon viewer window shows what each mesh device holds.

See [`docs/CARBON_SHARDING.md`](docs/CARBON_SHARDING.md) and [`docs/LOCKING.md`](docs/LOCKING.md).

### Covalence — the network fabric

Always on. Covalence handles device pairing, presence, iPhone/iPad sync, session transfer, Carbon
replication, the mesh dispatch queue ("run it on Covalence" — send the job to whichever machine is
free), and **Covalence Cloud** runners: headless `nucleicd` on a spare Mac or in a cloud
container. The wire is Noise-encrypted CBOR over LAN/Bonjour, a Tailscale tailnet, or a
ciphertext-only Cloudflare relay.

See [`docs/SYNC_PROTOCOL.md`](docs/SYNC_PROTOCOL.md),
[`docs/COVALENCE_QUEUE.md`](docs/COVALENCE_QUEUE.md), and
[`docs/COVALENCE_RUNNER.md`](docs/COVALENCE_RUNNER.md).

### Control — managed execution

A Control project is cloned under `~/.nucleic/control/` and runs inside Nucleic's managed sandbox
with `git`/`gh` interception, so version control goes through Nucleic rather than around it.
Control is on for every new project — the shipped UI has no opt-out. It gates autoship and the
merge queue, Orchestra, and nvrsion.

Containers and VMs are a separate **Systems** concern, available to agents as tools regardless of
Control. They are not part of Control.

## Agent backends

Nine `BackendID` cases resolve to five concrete backend implementations. The model picker doubles
as the backend selector.

| Backend | CLI + wire | Approvals | Notes |
| --- | --- | --- | --- |
| **Claude Code** (`ClaudeCodeBackend`) | `claude -p`, stream-json in both directions | In-process MCP `approve` permission tool | The only backend that can **modify** tool input. Native resume, containerized runs, graded effort ladder. |
| **Codex** (`CodexAppServerBackend`) | `codex app-server`, JSON-RPC over stdio | Native `requestApproval` + a `PreToolUse` hook as the lock-acquire gate | Native file-change events; sandbox modes. |
| **Codex exec** (`CodexExecBackend`) | `codex exec --json` | Unattended, fail-closed | Still gets the full Nucleic MCP tool surface. |
| **Grok** (`GrokBuildBackend`) | `grok -p --output-format streaming-json --reasoning-effort …`; NDJSON via `GrokStreamDecoder` | Ephemeral per-turn HTTP `PreToolUse` hook written into the worktree | Native resume; containerized runs on the vsock control plane. **Not** ACP. The one backend that gets **no** Nucleic MCP platform tools. |
| **ACP** (`ACPBackend`) | JSON-RPC 2.0 (Agent Client Protocol) over stdio | Native `session/request_permission` | Serves OpenCode, OpenClaw, Hermes, Cursor Agent, and a user-configured generic ACP agent. Resume via `session/load`. Host-only today — no built-in profile enables containerized runs. Full MCP tool surface via a shared tool runtime. |

The generic ACP backend still lives at `Sources/NucleicCore/Grok/GrokACPBackend.swift` — a legacy
filename from when Grok was the first ACP client. Grok no longer uses ACP.

**Models.** The picker offers Claude SKUs (Opus 5, Fable 5, Opus 4.8 including the 1M-context
variant, Sonnet 5 / 4.6, Haiku 4.5), GPT SKUs (5.6 sol/terra/luna, 5.5, 5.4, 5.4-mini), xAI SKUs
(`grok-4.5`, `grok-build`), and the ACP agent identities. Cross-provider failover pairs each SKU
with its nearest counterpart across the Claude ↔ GPT line, so when one provider posts an incident
the app offers a like-for-like default on the other. The canonical list is
[`Sources/NucleicApp/ModelCatalog.swift`](Sources/NucleicApp/ModelCatalog.swift).

## MCP tool surface

31 tools, served by the in-app MCP server. A host run reaches it over a bearer-token-gated
loopback HTTP port; a containerized run reaches it through an in-guest loopback bridge relayed
over vsock to a host unix socket, so no gateway TCP is involved. By group:

- **Approvals** — `approve` (Claude Code's permission tool).
- **Host escape hatch** — `host_exec` for macOS-only toolchain work, `copy_artifact` to pull a
  reviewed host file into the sandbox.
- **Containers** — `linux_container` (create / exec / stop / remove / list), the cheap default for
  builds and test suites.
- **macOS VM** — headless `mac_vm_exec`, computer-use (`mac_vm_computer`, `…_batch`),
  `mac_vm_clear_notifications`, `mac_vm_request_operator` for human-only GUI steps, and
  `mac_vm_control` for lifecycle.
- **Linux VM** — `linux_vm_exec`, `linux_vm_computer`, `…_batch`, `linux_vm_control`.
- **Orchestra** — 7 tools for delegation, supervision, and worker replies.
- **Mesh** — `nucleic_send_message`, `nucleic_subscribe_topic`, `nucleic_wait_for_message`.
- **Session** — `nucleic_monitor` (event-driven wakeups), `nucleic_ask_user`,
  `nucleic_review_plan`.
- **Project knowledge** — `nucleic_knowledge_search`, `nucleic_knowledge_get`,
  `nucleic_knowledge_add`, `nucleic_knowledge_edit`.

Every project gets a **knowledge graph**: typed entities with atomic observations, directed
relations, and file anchors, in a per-project SQLite file outside every worktree — so concurrent
sessions and worktrees share it instantly with no merge conflicts and no repo churn. Sessions are
told to query it before a repo-wide grep, and to write back what they learned when it misses; a
digest of it rides in the environment briefing. See
[`docs/KNOWLEDGE_GRAPH.md`](docs/KNOWLEDGE_GRAPH.md).

Handlers live in
[`Sources/NucleicCore/Claude/MCPApprovalServer.swift`](Sources/NucleicCore/Claude/MCPApprovalServer.swift);
the transport is described in [`docs/VSOCK_CONTROL_PLANE.md`](docs/VSOCK_CONTROL_PLANE.md).

## Orchestra

Supervisor/worker fan-out, gated to Control projects. It activates as a sentinel in the effort
menu — `orchestra`, or `orchestra:max` to qualify the supervisor's own effort.

The supervisor decomposes the task and dispatches with `nucleic_delegate_plan` /
`nucleic_subagent`, then supervises with `nucleic_supervise`, `nucleic_reply_to_worker`,
`nucleic_update_worker`, and `archive_subsession` (that last one has no `nucleic_` prefix).
Workers are ordinary observed sessions — own transcript, own approvals — with **path-enforced**
write scopes; the region text inside a scoped file is advisory, the file list is not. Native
subagent tools (`Task`/`Agent`, `multi_agent`, `--no-subagents`) are disabled at launch per
provider so all fan-out goes through Nucleic.

Supervisors run Fable 5 or `gpt-5.6-sol` at Deep or Max effort; workers default to an
`Intelligent` router sentinel that picks per task.

## How it works

A session is a single-writer pipeline:

1. **`SessionController`** owns the session. Every event from the backend adapter, every user
   message, every approval outcome funnels through it — one writer, no races.
2. **`TranscriptWriter`** stamps each event with a canonical session-wide `seq`. That sequence is
   what revert, context-switch seams, and incremental UI projection all key off.
3. **JSONL is the durable log; GRDB is the index.** The transcript is appended to a JSONL file
   that is the source of truth; a GRDB database indexes sessions and metadata for fast queries and
   list rendering.
4. **One `AgentEvent` stream.** Every adapter — stream-json, JSON-RPC app-server, NDJSON, ACP —
   normalizes into the same event type, so the UI, Carbon snapshots, the mesh, and the iOS remote
   all consume one shape.

Merge-back is serialized through [`MergeQueue`](Sources/NucleicCore/MergeQueue.swift), with
conflict coordination when two branches touch the same lines.

See [`docs/RUNTIME_ARCHITECTURE.md`](docs/RUNTIME_ARCHITECTURE.md),
[`docs/ADAPTERS.md`](docs/ADAPTERS.md), and
[`docs/BACKEND_PROTOCOL.md`](docs/BACKEND_PROTOCOL.md).

## Repository map

| Path | What's there |
| --- | --- |
| [`Sources/`](Sources) | 19 SwiftPM targets: `NucleicCore` (sessions, backends, Carbon, git, MCP), `NucleicApp` (the SwiftUI cockpit), `NucleicProtocol` (+ `NucleicProtocolC`) for the portable wire types, `NucleicMDM`, `NucleicTailnet`, `NucleicPowerHelper`/`NucleicPowerProtocol`, `NucleicExceptionGuard`, the `nucleicd` and `nucleic-hostd` daemons, `nucleic-smoke`, de-risking spikes, and the `fake-claude`/`fake-grok` test CLIs |
| [`Tests/`](Tests) | 7 Swift test targets |
| [`Plugins/EmbedGitCommit`](Plugins/EmbedGitCommit) | Build-tool plugin that stamps the git commit into the binary |
| [`ios/`](ios) | Nucleic Remote — the iPhone/iPad companion (deployment floor iOS 18.1); also the source of the host-testable `NucleicRemoteProjection` SwiftPM target |
| [`windows/`](windows) | The in-progress Windows port (C#/.NET) |
| [`cloud/`](cloud) | Four Cloudflare Workers: `nucleic-edge`, `nucleic-runner`, `nucleic-site`, `nucleic-updates` |
| [`containers/`](containers) | `nucleic-sandbox` and `nucleic-runner` container images |
| [`guest/`](guest) | In-VM agents: `NucleicVMAgent`, the Linux agent, the a11y agent, the Linux base image |
| [`os/`](os) | narOS — the minimal Linux guest OS |
| [`shell/`](shell) | nash — the Nucleic shell (Rust) |
| [`ml/purpose-classifier`](ml/purpose-classifier) | The on-device purpose classifier |
| [`third_party/`](third_party) | Vendored dependencies |
| [`scripts/`](scripts) | Packaging, signing, release, and version scripts |
| [`signing/`](signing) | Entitlements and signing configuration |
| [`fixtures/`](fixtures) | Recorded backend transcripts used by the tests |
| [`docs/`](docs) | Design and subsystem documentation |
| [`website/`](website) | nucleic.blakeslee.xyz |

## Getting started

Prerequisites: macOS 27+ on Apple silicon, and the Swift toolchain pinned in
[`.swift-version`](.swift-version) (`6.4.x-snapshot-2026-07-14`; the package declares
`swift-tools-version: 6.2`).

```sh
make run
```

That builds and launches the **dev** channel, which needs no TailscaleKit XCFramework — the
fastest path from a fresh clone to a running app. Other channels
(`make canary` / `beta` / `rc` / `stable`) build the TailscaleKit dependency first.

Runtime images — the VM kernel, `vminit`, and the sandbox image — are fetched from GHCR the first
time you need them, not vendored in the repo.

Full build instructions, including signing and the packaging pipeline, are in
[`BUILD.md`](BUILD.md).

## Testing

```sh
make test
```

Always use the wrapper, never a bare `swift test` — `make test` is deadline-bounded
(`NUCLEIC_TEST_TIMEOUT`, default 1200 seconds; `0` disables) and sets up the environment the
suites expect.

Tests use a tiered strategy: recorded fixtures for wire-protocol decoding, and fake agent CLIs
(`fake-claude`, `fake-grok`) for full session lifecycles without burning tokens or requiring
network access. See
[`docs/OBSERVABILITY_AND_TESTING.md`](docs/OBSERVABILITY_AND_TESTING.md).

CI builds the container images, narOS, nash, and the cloud runner. There is **no** macOS app CI —
the app builds and its tests run locally.

## Channels & releases

Five channels are selected by `NUCLEIC_CHANNEL` at manifest-evaluation time, each producing a
distinct product and bundle id:

| Channel | Product | App | Bundle id |
| --- | --- | --- | --- |
| `dev` | `nucleic-local` | Nucleic Dev.app | `xyz.blakeslee.nucleic.desktop.dev` |
| `canary` | `nucleic-canary` | Nucleic Canary.app | `xyz.blakeslee.nucleic.desktop.canary` |
| `beta` | `nucleic-beta` | Nucleic Beta.app | `xyz.blakeslee.nucleic.desktop.beta` |
| `rc` | `nucleic-rc` | Nucleic RC.app | `xyz.blakeslee.nucleic.desktop.rc` |
| `stable` | `nucleic` | Nucleic.app | `xyz.blakeslee.nucleic.desktop.release` |

Branch flow: `feature` → `dev` → `canary` → `staging` → `rc` → `main`.

Packaging is `make app-<channel>`, `make dmg-<channel>`, `make release-<channel>`. The dev channel
stops at `app-dev` — it is not packaged or shipped.

Shipped builds auto-update through Sparkle, with appcasts hosted on Cloudflare R2 at
`updates.nucleic.blakeslee.xyz`. Auto-update is disabled in dev builds.

## The wider platform

- **narOS** ([`os/`](os)) — the minimal Linux guest OS the VMs and containers boot.
- **nash** ([`shell/`](shell)) — the Nucleic shell, in Rust.
- **Nucleic Remote** ([`ios/`](ios)) — iPhone/iPad app reaching your Macs over three transports
  (LAN, Tailscale tailnet, or the Cloudflare relay), multi-host, with **view** / **approve** /
  **control** device scopes. Capability-gated features include creating projects, cast, composer
  streaming, agent-login brokering, and intelligence delegation. The relay ships as a Cloudflare
  Worker on `relay.nucleic.blakeslee.xyz`; wake-ups ride APNs.
- **Covalence Cloud** ([`cloud/`](cloud)) — headless `nucleicd` runners plus four Cloudflare
  Workers backing the site, updates feed, edge relay, and runner control.
- **nvrsion** — shared-trunk versioning for Control projects. Shipped as opt-in **Beta**. See
  [`docs/NVRSION.md`](docs/NVRSION.md).
- **Windows port** ([`windows/`](windows)) — in progress. See
  [`docs/WINDOWS_PORT.md`](docs/WINDOWS_PORT.md).

## Documentation

- [`BUILD.md`](BUILD.md) — toolchain, channels, signing, packaging, release.
- [`docs/`](docs) — subsystem design docs, refreshed 2026-08-07. Start with
  [`RUNTIME_ARCHITECTURE.md`](docs/RUNTIME_ARCHITECTURE.md),
  [`ADAPTERS.md`](docs/ADAPTERS.md), [`LOCKING.md`](docs/LOCKING.md),
  [`SYNC_PROTOCOL.md`](docs/SYNC_PROTOCOL.md), [`UX_MACOS.md`](docs/UX_MACOS.md), and
  [`UX_IOS.md`](docs/UX_IOS.md).

When a doc and the code disagree, the code wins.

## Status

Active development. The macOS app is the primary surface and ships on five channels; the iOS
remote, narOS, nash, and the Covalence Cloud runners ship alongside it. nvrsion is opt-in beta and
the Windows port is in progress.

© 2026 Andrew Blakeslee Moore.
