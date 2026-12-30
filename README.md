# Nucleic

**Nucleic is where agents live.**

Nucleic is a native macOS app for running many coding agents at once, across every machine you own. Each agent gets an isolated workspace, asks before it does anything risky, and keeps its work backed up on your other devices as it goes. An iPhone app lets you follow sessions and answer approvals from anywhere.

It works with Claude Code, Codex, Grok, Gemini through Google Antigravity, and any agent that speaks the [Agent Client Protocol](https://agentclientprotocol.com).

**[Download the latest canary for macOS](https://updates.nucleic.blakeslee.xyz/canary/latest)**

Requires macOS 27 on Apple silicon. Releases are signed with a Developer ID, notarized by Apple and updated in the app. Canary is the earliest public channel, so expect some rough edges.

## At a glance

- A Swift 6 codebase with strict concurrency, shared by the Mac app, the iPhone app and headless Linux and Windows hosts
- A peer-to-peer storage and sync layer with end-to-end encryption, content-addressed storage and distributed locks
- A custom Linux distribution, a Rust-based shell and a Linux security module, all built for agents
- Linux containers and full macOS and Linux virtual machines, run in-process on Apple's virtualization frameworks
- More than 4,000 automated tests, plus frozen wire-format fixtures that catch protocol breaks between releases

## Contents

- [Hydrangea](#hydrangea)
- [The agent runtime](#the-agent-runtime)
- [The app](#the-app)
- [Supported agents](#supported-agents)
- [Architecture](#architecture)
- [Security and privacy](#security-and-privacy)
- [Project status](#project-status)
- [Repository guide](#repository-guide)
- [License](#license)

## Hydrangea

A coding agent is normally one process on one computer. If the laptop closes, the work stops. If the disk fails, uncommitted work is gone.

Hydrangea is the layer that removes that dependency. It joins a person's devices into a private mesh, keeps encrypted copies of each session on several of them, and lets a session continue on a different machine. There is no central server holding the data. Hydrangea is its own Swift package, with a headless daemon, `hydrangead`, for machines that don't run the Mac app.

### Encrypted, content-addressed storage

Hydrangea captures each session's transcript, unpushed git history, uncommitted files and git index. It splits them into shards of up to 2 MB, encrypts them, and names each one by the SHA-256 hash of its ciphertext.

- Encryption is AES-256-GCM with HKDF-derived keys for each project. The nonce is derived from the plaintext with HMAC, so identical data encrypts to the same shard and is stored and sent only once.
- Any device can check a shard by hashing it, without having the key to read it. Shards are checked on every read and write, and damaged ones are quarantined.
- Replica placement uses rendezvous hashing. Every device works out the same placement from the same device list, so there is no placement map to keep in sync.

[Sharding design](docs/HYDRANGEA_SHARDING.md)

### Private networking

Devices connect over the local network, a tailnet or a relay. All three carry the same traffic, encrypted end to end with the [Noise protocol](https://noiseprotocol.org): `XXpsk0` for pairing and `IK` for reconnecting.

A relayed connection can upgrade to a direct one through UDP hole punching. The punched socket then carries a custom reliable, ordered transport written against POSIX sockets, so it works the same way on macOS and Linux. The relay is a Cloudflare Worker that only forwards ciphertext.

[Sync protocol](docs/SYNC_PROTOCOL.md)

### Distributed file locks

When several agents share a codebase, they need to agree on who may edit each file, even when they run on different machines. Hydrangea records locks in an append-only ledger, and every device rebuilds the same lock table by replaying it.

Releases are fenced. A device does not treat a file as unlocked until it has received the version written by the previous holder. This prevents an agent from taking a lock and then editing a stale copy.

[Locking design](docs/LOCKING.md)

### Continuity and failover

Sessions can be sent to another machine or queued for whichever one is free. Hydrangea can also elect a warm standby for a live session. The standby follows the session's files and transcript so that it can take over if the original host disappears.

Each session has an ownership generation that increases when it changes hands. If the old host comes back, it sees the newer generation and steps down, so two machines don't continue the same session. Automatic failover is opt-in.

[Session transfer](docs/MESH_TRANSFER.md) · [Failover design](docs/AGENT_RESUSCITATION.md)

## The agent runtime

Agents need an environment that is isolated, reproducible and observable. Nucleic provides most of that stack itself.

### hydrangeaOS

hydrangeaOS is a Debian-based Linux distribution for agent workloads. It is built from a pinned package snapshot and has its own packages, init process and image tiers. It is the default operating system inside Nucleic's agent containers.

[hydrangeaOS design](docs/HYDRANGEAOS.md)

### hydrashell

hydrashell is a Bash-compatible shell built on a fork of [brush](https://github.com/reubeno/brush), which is written in Rust. It replaces the system shell in hydrangeaOS and reports commands as structured events. Nucleic can then show what an agent ran without parsing terminal output. A differential test corpus compares its behavior with Bash.

[hydrashell design](docs/HYDRASHELL.md)

### Kernel gate

The kernel gate is a Linux security module that observes and controls file access by agents. It connects Hydrangea's file locks to the kernel, so a write to a file locked by another agent can be refused whichever program attempts it. It is tested under QEMU and is not yet enabled in shipped builds.

[Kernel gate design](docs/HYDRANGEAOS_KERNEL_GATE.md)

### Containers and virtual machines

Nucleic runs containers inside lightweight VMs using a patched copy of Apple's [`containerization`](https://github.com/apple/containerization) framework, with no background service. The patches add features such as process-group signals and a memory balloon that returns unused memory to the Mac. Approvals and git events travel over vsock, so the container's control plane needs no open network port.

Agents can also request full macOS and Linux VMs. A native agent inside each VM lets them read the accessibility tree, take screenshots, click and type. An agent can build a Mac app, launch it and check the result on screen in a disposable machine.

[Container isolation](docs/CONTAINER_ISOLATION.md) · [macOS VMs](docs/MACOS_VM.md) · [Linux VMs](docs/LINUX_VM.md)

## The app

### Parallel sessions

Each session normally has its own git worktree and branch, so agents can work on one repository without overwriting each other. The app streams each transcript, tracks the diff and lists the sessions that need an answer first. Finished work can be merged, rebased, squashed, opened as a pull request or discarded.

### Approvals

Requests are classified by risk, including network access, destructive commands and commands that run on the Mac itself. You can allow or deny a request, allow a tool for the rest of the session, or edit the input first if the agent supports it. You can answer on the Mac or the iPhone, and the first answer applies everywhere.

### Nucleic Control

New projects use Nucleic Control, where Nucleic manages the repository and runs its agents in containers. Three features build on it:

| Feature | What it does |
| --- | --- |
| Autoship | Merges a session's branch when the work is complete. A queue handles one merge at a time per target branch and stops for help on a conflict. |
| Orchestra | Lets one agent plan a task and split it among worker sessions, each with its own transcript, approvals and file locks. |
| nvrsion (beta) | Replaces separate branches with a shared trunk. Agents lock one file for one edit, and each edit is committed as it lands. |

### Shared context

- A [knowledge graph](docs/KNOWLEDGE_GRAPH.md) for each project stores decisions and lessons that agents can search and update across sessions.
- An [Obsidian integration](docs/OBSIDIAN_INTEGRATION.md) gives agents permission-gated access to a local vault.
- [MCP support](docs/MCP.md) connects agents to external tools.

## Supported agents

| Agent | Connection |
| --- | --- |
| Claude Code | Streaming JSON with an MCP approval server |
| Codex | JSON-RPC app server, with a separate mode for unattended runs |
| Grok | Streaming JSON with approvals through a pre-tool hook |
| Google Antigravity | ACP; runs Gemini models |
| OpenCode, OpenClaw, Hermes, Cursor Agent | ACP |
| Custom | Any ACP-compatible executable |

You use your own agent accounts. Features vary between agents; [Backend adapters](docs/ADAPTERS.md) covers the differences.

## Architecture

```text
      Claude Code, Codex, Grok, ACP agents
                       |
               backend adapters
                       |
               SessionController         one actor per session, sole writer
                       |
       +---------------+----------------+
       |               |                |
    Mac app      local storage      Hydrangea
                 JSONL, SQLite          |
                           +------------+------------+
                           |            |            |
                        iPhone     other Macs   Linux hosts
```

The agents have different protocols, approval models and session formats. An adapter for each one converts its output into a shared stream of events.

A `SessionController` actor gives those events a single order and is the only code that writes a session's state. The interface, database and remote devices all subscribe to the same stream. This keeps them consistent without locks spread through the app, and a slow phone connection cannot hold up an agent.

The core has no UI code. The same Swift code runs in the Mac app, in a static Linux binary for cloud runners and in the Windows host, where a WinUI interface is in development.

[Runtime architecture](docs/RUNTIME_ARCHITECTURE.md) · [Backend protocol](docs/BACKEND_PROTOCOL.md)

## Security and privacy

- Repositories, transcripts and metadata are stored on your own devices. Agents still send prompts and code to their model providers under the terms of your accounts with them.
- Traffic between devices is end-to-end encrypted. The relay cannot read session content.
- Nucleic keeps its own secrets in the macOS Keychain.
- Agents in Nucleic Control projects run in containers by default. Some approved tools can still run commands on the Mac, so read those requests carefully.
- The Mac app sends at most one anonymous heartbeat a day to count active installs. It contains a random install ID, app and macOS versions, release channel, processor type and language. You can turn it off.
- Problem reports are sent only when you submit one. A report includes the session transcript and the current git patch.

## Project status

Nucleic is pre-1.0 and changes quickly.

| Area | Status |
| --- | --- |
| Mac app | Available on the [canary channel](https://updates.nucleic.blakeslee.xyz/canary/latest) |
| iPhone app | Beta |
| Hydrangea storage, sync, locks and session transfer | In use |
| nvrsion | Beta, off by default |
| Kernel gate | In development |
| Credential vault, for signing agents in to sites without showing them the password | In development |
| Windows and Linux desktop apps | In development |

The notarized releases are the only supported way to run Nucleic.

## Repository guide

These are good places to start reading:

| Path | Contents |
| --- | --- |
| [`Sources/NucleicCore`](Sources/NucleicCore) | Sessions, agent adapters, git, approvals, containers and VMs |
| [`Sources/NucleicApp`](Sources/NucleicApp) | SwiftUI Mac app |
| [`hydrangea/Sources/HydrangeaCore`](hydrangea/Sources/HydrangeaCore) | Encryption, sharding, replica placement and the lock ledger |
| [`hydrangea/Sources/HydrangeaProtocol`](hydrangea/Sources/HydrangeaProtocol) | Wire format, Noise channel, hole punching and direct transport |
| [`hydrangea/Sources/HydrangeaNode`](hydrangea/Sources/HydrangeaNode) | Node lifecycle, dispatch, standbys and failover |
| [`hydrangea/shell`](hydrangea/shell) | hydrashell and the hydrangeaOS init process |
| [`hydrangea/os`](hydrangea/os) | hydrangeaOS packages, images and kernel gate |
| [`guest`](guest) | Automation agents that run inside VMs |
| [`cloud`](cloud) | Relay, cloud runner, update and website Workers |
| [`ios`](ios) | iPhone app and widgets |
| [`windows`](windows) | Windows interface and sandbox broker |
| [`docs`](docs) | Design documents and incident reports |

Some design documents describe planned work or an earlier state of the project. Each one has a status note near the top.

## License

This repository does not currently include a license for Nucleic as a whole. Some components have their own license files, including `hydrangea/os`, `hydrangea/shell` and the vendored code under `hydrangea/third_party`.
