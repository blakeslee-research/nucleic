# Nucleic

**Where agents live.** A native macOS app for running a fleet of AI coding agents in parallel — each in its own git worktree, each sandboxed, each gated behind approvals you actually see.

---

## What is Nucleic

Nucleic runs coding agents — [Claude Code](Sources/NucleicCore/Claude/), [Codex](Sources/NucleicCore/Codex/), [Grok Build](Sources/NucleicCore/Grok/), and any [ACP](Sources/NucleicCore/ACP/)-compatible agent — as managed subprocesses under one roof. The app itself is Swift 6 and SwiftUI, top to bottom: no Electron, no web view, no bundled Chromium.

The problem it solves is concurrency. One agent in a terminal is easy. Ten agents editing the same repository is not: they collide on files, they run commands you never saw, and their output scrolls past faster than anyone can read. Nucleic's answer:

- **Isolation by default.** Every session gets its own git worktree and branch, so parallel sessions can't clobber each other's edits. Commands run inside Linux containers or disposable VMs rather than on your Mac.
- **Approvals you can trust.** Every risky action — a write, an exec, a network call, a host escape — is risk-classified and surfaced as a native prompt. Allow, deny, modify-and-allow, or always-allow. Prompts mirror to your iPhone; first responder wins.
- **A durable log.** Transcripts are append-only JSONL on disk. That file is the source of truth, not a database row and not a scrollback buffer.
- **A way back to `main`.** Finished work merges through a serialized merge queue, one branch at a time per target.

Nucleic requires **macOS 27 or later on Apple silicon** (the Apple containerization and Virtualization frameworks it builds on are not optional). Current version: see [`VERSION`](VERSION).

## Feature highlights

**Multiple backends, one event stream.** Each backend speaks its vendor's native protocol — Claude Code over `stream-json` with an in-process MCP server handling approvals and permissions, Codex over its JSON-RPC app-server (plus an unattended `exec` path), Grok Build and the generic ACP agents (OpenCode, OpenClaw, Hermes, Cursor Agent) over ACP. All of them normalize to a single `AgentEvent` stream behind the common [`AgentBackend`](Sources/NucleicCore/Backend.swift) protocol, with per-backend capabilities declared rather than assumed. See [docs/BACKEND_PROTOCOL.md](docs/BACKEND_PROTOCOL.md) and [docs/ADAPTERS.md](docs/ADAPTERS.md).

**Orchestra.** A supervisor session decomposes a plan and dispatches subtasks to parallel worker sessions, each with a declared file write scope enforced by the lock system — a worker's edit outside its scope is refused, not merely discouraged. Supervisor and workers talk over dedicated tools (`nucleic_delegate_plan`, `nucleic_supervise`, `nucleic_reply_to_worker`, …).

**Autoship and the merge queue.** When a session's turn is classified as *completed*, it can ship itself: squash-merge into the project's target branch, serialized per `(project, target)` so concurrent ships queue rather than race. See [`MergeQueue.swift`](Sources/NucleicCore/MergeQueue.swift).

**iPhone remote.** [NucleicRemote](ios/NucleicRemote/) pairs by QR code over a Noise XXpsk0/IK handshake and connects in *approve* or *control* scope, end-to-end encrypted. Distributed via TestFlight.

**nvrsion.** An opt-in alternative to per-session worktrees for Nucleic Control projects: path-scoped commits against a shared trunk, with a file locked only for the duration of a single edit. Beta, Control-only — [docs/NVRSION.md](docs/NVRSION.md).

**On-device intelligence.** Apple Foundation Models handle turn classification, session naming, and idea triage locally, with heuristic fallback when the model is unavailable, and mesh delegation so a peer with no local model — a headless runner, say — can borrow an AFM-capable Mac's. A bundled CoreML classifier (trained in [ml/purpose-classifier](ml/purpose-classifier/)) infers prompt purpose.

**The workspace.** Files tree, code editor, terminal, plan and subagent panels, VM monitor with picture-in-picture, Carbon viewer, mesh graph, saveable layouts, an idea inbox with AI triage, and GitHub integration for PRs, Actions, and releases. All five build channels install side by side.

**Headless and cloud.** [`nucleicd`](Sources/nucleicd/) runs sessions on a spare Mac or in Cloudflare Containers and joins the mesh as a peer. [`nucleic-hostd`](Sources/nucleic-hostd/) backs the in-progress Windows port.

## The three layers

Nucleic's subsystems are grouped into three named layers that show up in the code, in the settings tabs, and in the product itself.

| Layer | Concern | Lives in |
| --- | --- | --- |
| **Carbon** | Data — append-only JSONL transcripts as the durable log, a GRDB/SQLite index derived from them, a sharded encrypted content store, snapshots and restore, the lock ledger. | [`Sources/NucleicCore/Carbon/`](Sources/NucleicCore/Carbon/) |
| **Covalence** | Network — Noise-encrypted CBOR sync over LAN (Bonjour), a Tailscale tailnet, or a ciphertext-only Cloudflare relay; the mesh job queue; headless runners joining as cloud peers. | [`Sources/NucleicCore/Sync/`](Sources/NucleicCore/Sync/), [`Cast/`](Sources/NucleicCore/Cast/) |
| **Control** | System — Linux containers via Apple's containerization framework, macOS and Linux VMs via Virtualization.framework with vsock control planes and computer-use, managed "Nucleic Control" clones with git/gh interceptor shims, worktree isolation, file locks, and a policy-classified host escape hatch. | [`Sources/NucleicCore/Container/`](Sources/NucleicCore/Container/), [`MacVM/`](Sources/NucleicCore/MacVM/), [`Git/`](Sources/NucleicCore/Git/) |

> Carbon is what you have, Covalence is how it travels, Control is where it runs.

## How it works

```
      ┌─────────────┐   ┌─────────────┐   ┌─────────────┐   ┌─────────────┐
      │ Claude Code │   │    Codex    │   │ Grok Build  │   │  ACP agent  │
      │ stream-json │   │  JSON-RPC   │   │   ACP/hooks │   │     ACP     │
      └──────┬──────┘   └──────┬──────┘   └──────┬──────┘   └──────┬──────┘
             └─────────────────┴────────┬────────┴─────────────────┘
                                        │  AgentBackend → AgentEvent
                              ┌─────────▼──────────┐
                              │  SessionController │  one per session
                              └─────────┬──────────┘
                                        │  events (seq-ordered)
                              ┌─────────▼──────────┐
                              │      AppStore      │  single writer
                              └──┬──────────┬──────┘
                                 │          │
                 ┌───────────────▼──┐   ┌───▼────────────────┐
                 │ Carbon: JSONL log│   │ SwiftUI projection │
                 │  + SQLite index  │   │  (Mac, iPhone)     │
                 └──────────────────┘   └────────────────────┘

  Control  ──  worktree + branch per session; container / VM per run; locks; approvals
  Covalence ──  Noise-encrypted sync of the same event log to peers and runners
```

Each backend is an adapter: it owns its vendor's wire format and nothing else, emitting a normalized `AgentEvent` stream. `SessionController` drives one agent process; [`AppStore`](Sources/NucleicCore/AppStore.swift) is the single writer for application state, so every mutation is serialized and every observer sees the same ordering. Events append to the session's JSONL transcript — that file is the source of truth. The SQLite index, the UI projection, the remote projection sent to the iPhone, and the sync payload shipped to peers are all *derived*, and all rebuildable from the log.

Deeper: [docs/RUNTIME_ARCHITECTURE.md](docs/RUNTIME_ARCHITECTURE.md), [docs/LOCKING.md](docs/LOCKING.md), [docs/WORKTREE_MANAGER.md](docs/WORKTREE_MANAGER.md), [docs/SYNC_PROTOCOL.md](docs/SYNC_PROTOCOL.md).

## Repository map

| Path | What's there |
| --- | --- |
| [`Sources/NucleicCore/`](Sources/NucleicCore/) | The engine: backends, session control, Carbon, Covalence, Control, git, intelligence. |
| [`Sources/NucleicApp/`](Sources/NucleicApp/) | The SwiftUI macOS app. |
| [`Sources/NucleicProtocol/`](Sources/NucleicProtocol/) | Wire types shared by app, daemon, remote, and guests. |
| [`Sources/nucleicd/`](Sources/nucleicd/) | Headless runner daemon — joins the mesh as a cloud peer. |
| [`Sources/nucleic-hostd/`](Sources/nucleic-hostd/) | Host daemon backing the Windows port. |
| [`Sources/fake-claude/`](Sources/fake-claude/), [`fake-grok/`](Sources/fake-grok/), [`nucleic-smoke/`](Sources/nucleic-smoke/) | Test doubles that replay [`fixtures/`](fixtures/), plus the live smoke runner. |
| [`os/`](os/README.md) | **narOS**, the Nucleic agent runtime OS: a Debian-trixie-derived rootfs built from scratch with `mmdebstrap`, a signed apt repo on R2, OCI images on GHCR. |
| [`shell/`](shell/README.md) | **nash**, the Nucleic agent shell: a Rust fork of [brush](third_party/brush/) that reports shell redirections back to the host, so a raw `>` in a command joins the same lock and arbitration path as a structured edit. Gated on a ≥99% bash-parity replay corpus. |
| [`ios/`](ios/NucleicRemote/README.md) | NucleicRemote — the iPhone companion app and its widgets. |
| [`windows/`](windows/) | C#/WinUI 3 port (`NucleicApp`, `NucleicBroker`, `NucleicProtocol.Interop`). In progress — see [docs/WINDOWS_PORT.md](docs/WINDOWS_PORT.md). |
| [`cloud/`](cloud/) | Four Cloudflare Workers: [`nucleic-edge`](cloud/nucleic-edge/) (relay + push), [`nucleic-runner`](cloud/nucleic-runner/) (runner pool control plane), [`nucleic-updates`](cloud/nucleic-updates/) (Sparkle appcast), [`nucleic-site`](cloud/nucleic-site/). |
| [`guest/`](guest/) | In-VM agents: [`NucleicVMAgent`](guest/NucleicVMAgent/) (macOS guest), [`nucleic-linux-agent`](guest/nucleic-linux-agent/) (static C), [`nucleic-a11y-agent`](guest/nucleic-a11y-agent/) (Rust, AT-SPI), plus Linux base provisioning. |
| [`containers/`](containers/) | Image definitions for [`nucleic-sandbox`](containers/nucleic-sandbox/) (Node 22 + git/gh/python/Playwright + the agent CLIs; deliberately no Swift or Xcode) and [`nucleic-runner`](containers/nucleic-runner/). |
| [`ml/purpose-classifier/`](ml/purpose-classifier/README.md) | MLX training and CoreML export for the bundled prompt-purpose classifier. |
| [`third_party/`](third_party/) | Vendored, patched: Apple's [containerization](third_party/containerization/) framework and [brush](third_party/brush/). |
| [`Plugins/EmbedGitCommit/`](Plugins/EmbedGitCommit/) | SwiftPM prebuild plugin that embeds the build's git commit. |
| [`docs/`](docs/) | Design docs — the depth behind everything above. |

## Getting started

**Requirements:** macOS 27+ on Apple silicon, Xcode, and the Swift toolchain pinned in [`.swift-version`](.swift-version) (`6.4.x-snapshot-2026-07-14`; the package declares `swift-tools-version: 6.2`).

```sh
git clone <this repo> && cd nucleic
make run        # build + launch the dev-channel app (nucleic-local)
```

That works on a fresh clone with nothing else installed. Dev builds are ad-hoc signed — no Apple developer account needed — and Sparkle auto-update is disabled in them. TailscaleKit is *not* required for development; without it, everything builds and the transport picker simply reports Tailscale as not built in (run `make tailscalekit` once if you're working on that transport).

The Linux kernel, the vminit initfs, and the sandbox image are downloaded from GHCR on first use rather than bundled, so there is no separate setup step.

Full build, signing, notarization, and release reference: **[BUILD.md](BUILD.md)**.

## Testing

```sh
make test                              # the Swift suite, deadline-bounded
NUCLEIC_TEST_TIMEOUT=2400 make test    # raise the deadline (default 1200s; 0 disables)
```

**Never run bare `swift test`.** The wrapper ([`scripts/lib/run-tests.sh`](scripts/lib/run-tests.sh)) adds a deadline, a heartbeat that survives output filtering, and a `sample`-based post-mortem that names the hung test — without it a wedged run and a working run look identical.

Seven Swift test targets live in [`Tests/`](Tests/): `NucleicCoreTests` (the bulk), plus `NucleicProtocolTests`, `NucleicAppTests`, `NucleicCarbonTests`, `NucleicMDMTests`, `NucleicProtocolCTests`, and `NucleicRemoteProjectionTests`. The strategy is tiered — unit, component-with-fakes, adapter-contract tests where `fake-claude`/`fake-grok` replay captured native streams from [`fixtures/`](fixtures/), and live smoke runs via `nucleic-smoke`. The captured streams that help debug a real session are the same fixtures that pin the golden tests; see [docs/OBSERVABILITY_AND_TESTING.md](docs/OBSERVABILITY_AND_TESTING.md).

Beyond Swift: vitest for the Workers (`make edge-test`, `make runner-test`), Rust tests plus the bash-parity corpus for nash, and the C# and Python suites in `windows/` and `ml/`.

## Channels and releases

Five channels, each fed by one branch, with code flowing in one direction: `feature → dev → canary → staging → rc → main`.

| Channel | Branch | Process name | Build |
| --- | --- | --- | --- |
| dev | `dev` | `nucleic-local` | `make dev` / `make run` |
| canary | `canary` | `nucleic-canary` | `make canary` |
| beta | `staging` | `nucleic-beta` | `make beta` |
| rc | `rc` | `nucleic-rc` | `make rc` |
| stable | `main` | `nucleic` | `make stable` |

`NUCLEIC_CHANNEL` is read at manifest-evaluation time and sets both the product name and the bundle identifier, so all five app bundles install and run side by side. Each build's banner reports the exact commit it came from.

Packaging goes `make app-<channel>` → `make dmg-<channel>` → `make release-<channel>`. The DMG and release steps exist for canary, beta, rc, and stable; dev stops at `make app-dev`, which ad-hoc signs a locally launchable bundle. `make release-<channel>` signs, notarizes, staples, builds the DMG, generates the Sparkle appcast, and uploads to R2. That path needs a Developer ID certificate, a notary profile, provisioning profiles, and the Sparkle EdDSA signing key (its public half is committed at [`signing/sparkle_public_ed_key`](signing/sparkle_public_ed_key)). See [signing/README.md](signing/README.md).

## CI

GitHub Actions builds and publishes the sandbox image, kernels, narOS, nash, and the runner image and deployment. There is deliberately **no macOS app CI**: GitHub-hosted runners don't provide the Virtualization SDK the app requires, so Mac build, test, and release run locally through `make`.

## Documentation

- **[BUILD.md](BUILD.md)** — branches, channels, building, signing, notarization, release.
- **[NUCLEIC_CONCEPT.md](NUCLEIC_CONCEPT.md)** — the product brief.
- **[docs/](docs/)** — the design corpus. Start with:
  - [RUNTIME_ARCHITECTURE.md](docs/RUNTIME_ARCHITECTURE.md) · [BACKEND_PROTOCOL.md](docs/BACKEND_PROTOCOL.md) · [ADAPTERS.md](docs/ADAPTERS.md)
  - [LOCKING.md](docs/LOCKING.md) · [WORKTREE_MANAGER.md](docs/WORKTREE_MANAGER.md) · [NVRSION.md](docs/NVRSION.md)
  - [SYNC_PROTOCOL.md](docs/SYNC_PROTOCOL.md) · [COVALENCE_QUEUE.md](docs/COVALENCE_QUEUE.md) · [CLOUD_INFRA.md](docs/CLOUD_INFRA.md)
  - [CONTAINER_ISOLATION.md](docs/CONTAINER_ISOLATION.md) · [MACOS_VM.md](docs/MACOS_VM.md) · [LINUX_VM.md](docs/LINUX_VM.md) · [VSOCK_CONTROL_PLANE.md](docs/VSOCK_CONTROL_PLANE.md)
  - [NAROS.md](docs/NAROS.md) · [NASH.md](docs/NASH.md) · [PURPOSE_CLASSIFIER.md](docs/PURPOSE_CLASSIFIER.md)
  - [UX_MACOS.md](docs/UX_MACOS.md) · [UX_IOS.md](docs/UX_IOS.md) · [WINDOWS_PORT.md](docs/WINDOWS_PORT.md) · [OBSERVABILITY_AND_TESTING.md](docs/OBSERVABILITY_AND_TESTING.md)
- Per-subproject: [os/](os/README.md) · [shell/](shell/README.md) · [ios/](ios/NucleicRemote/README.md) · [cloud/nucleic-edge/](cloud/nucleic-edge/README.md) · [signing/](signing/README.md) · [ml/purpose-classifier/](ml/purpose-classifier/README.md)

## Status

Pre-1.0 and under active development. Several subsystems are explicitly in progress — the Windows port, nvrsion (Beta, Control-only), and parts of the mesh — and design docs in `docs/` describe intended behavior that may still be ahead of the code. Interfaces change between channels.

© 2026 Andrew Blakeslee Moore.
