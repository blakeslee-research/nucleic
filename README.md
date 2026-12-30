# Nucleic

**Nucleic is where agents live.**

Nucleic is a macOS app for running many coding agents at once. Each agent works in its own git worktree and branch, asks before it does anything risky, and hands back a diff you can review and merge. A companion iPhone app lets you follow sessions and answer approvals when you are away from the Mac.

It drives the agent CLIs you already have, using your existing accounts: Claude Code, Codex, Grok, and any agent that speaks the [Agent Client Protocol](https://agentclientprotocol.com) (ACP).

Nucleic is pre-1.0 beta software. The Mac and iPhone apps are in active use; the Windows and Linux desktop apps are still being built.

## Contents

- [How it works](#how-it-works)
- [Features](#features)
- [Supported agents](#supported-agents)
- [Requirements](#requirements)
- [Getting started](#getting-started)
- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [Development](#development)
- [Branches and releases](#branches-and-releases)
- [Security and privacy](#security-and-privacy)
- [Documentation](#documentation)
- [License](#license)

## How it works

1. Add a git repository to Nucleic as a project.
2. Start a session: choose a model, a base branch and an effort level, then write a prompt.
3. Nucleic creates a worktree on a new `nucleic/<name>` branch, runs the project's setup script if there is one, and launches the agent there.
4. The transcript and diff update as the agent works. When it wants to run a gated command or edit, the session pauses until you answer.
5. When the work is done, merge, rebase or squash it, open a pull request, or discard it.

Because every session has its own checkout, several agents can work on one repository without overwriting each other's files. Sessions that need an answer are listed first.

## Features

### Sessions and review

- Streaming transcripts with collapsible reasoning and tool calls, stored locally and replayed when you reopen a session.
- Diffs measured from a fixed base commit, including uncommitted changes.
- File tree, editor and terminal panels beside the chat.
- A Build & Run panel that detects a project's build commands and streams their output.
- An idea inbox: press <kbd>⌘T</kbd> to save a task, then dispatch it as a session later.

### Approvals

Requests are classified by risk, such as read-only, write, network or destructive. You can allow or deny a request, allow a tool for the rest of the session, or edit the input before allowing it if the agent supports that. A request can be answered from the Mac or a paired iPhone, and the first answer applies everywhere.

### Nucleic Control

Control projects are repositories that Nucleic clones and manages under `~/.nucleic/control/`. New projects use Control by default. Their sessions run in a Linux container built on Apple's [`containerization`](https://github.com/apple/containerization) framework. Shims around `git` and `gh` report what each command did, so Nucleic does not have to infer it from the agent's output.

Three features depend on Control:

| Feature | What it does |
| --- | --- |
| Autoship | Merges a session's branch when its work is complete. A queue handles one merge at a time per target branch, and a conflict stops the merge and asks for help. |
| Orchestra | Lets one agent split a task among worker sessions. Each worker has its own transcript, approvals and file-lock scope. Most developed for Claude Code. |
| nvrsion (beta) | Replaces per-session worktrees with a shared trunk. Agents lock one file for one edit, and each edit is committed as it lands. Off by default. |

### Containers and virtual machines

Agents can request disposable Linux containers, Linux VMs and macOS VMs for work that should not run on your machine. The VMs have a screen the agent can see and control, which is useful for testing GUI apps. macOS VMs can run Xcode builds and the iOS Simulator. The tools available vary by agent.

### Hydrangea

Hydrangea is the storage and networking layer under Nucleic. It keeps encrypted snapshots of sessions and their working trees, replicates them between your devices, coordinates file locks, and moves sessions from one host to another. Devices connect over the local network, a tailnet, or an encrypted relay. It is a separate Swift package in [`hydrangea/`](hydrangea/README.md).

### Other integrations

- [Knowledge graph](docs/KNOWLEDGE_GRAPH.md): project notes and decisions that agents can search and update across sessions.
- [Obsidian](docs/OBSIDIAN_INTEGRATION.md): permission-gated access to a local vault.
- [MCP](docs/MCP.md): connect your own MCP servers to agents.

## Supported agents

| Agent | Connection |
| --- | --- |
| Claude Code | `claude`, using stream-json and an MCP approval server |
| Codex | `codex app-server`, with `codex exec` for unattended runs |
| Grok | `grok -p`, with approvals through a pre-tool hook |
| OpenCode | ACP |
| OpenClaw | ACP; requires a running OpenClaw Gateway |
| Hermes | ACP |
| Cursor Agent | ACP |
| Google Antigravity | ACP; runs Gemini models |
| Custom | Any ACP-compatible executable you configure |

Choosing a model also chooses the agent that runs it. Features vary between agents; [Backend adapters](docs/ADAPTERS.md) covers the differences.

## Requirements

To run Nucleic:

- An Apple silicon Mac with macOS 27
- At least one supported agent and an account for it
- For the companion app, an iPhone with iOS 18.1 or later
- Optionally, the [`gh`](https://cli.github.com) CLI for pull requests

To build it, you also need:

- Xcode with the macOS 27 SDK
- The Swift toolchain named in [`.swift-version`](.swift-version)
- Node.js and npm for the Cloudflare Workers and the Obsidian plugin
- Go, only if you build the optional Tailnet transport

## Getting started

```sh
git clone https://github.com/blakeslee-research/nucleic.git
cd nucleic
git switch dev
./scripts/install-git-hooks.sh
make run
```

`make run` builds and launches the development version, whose process is named `nucleic-local`. The first build takes longer because SwiftPM has to fetch and compile the dependencies.

To build an app bundle instead, run `make app-dev`. This also builds TailscaleKit, so it needs Xcode and Go. The result is `dist/Nucleic Dev.app`.

The container kernel and sandbox images are downloaded the first time they are needed. If those packages are private, Nucleic needs a GitHub token with the `read:packages` scope. See [Container runtime](BUILD.md#container-runtime-sandboxing).

### iPhone app

Open `ios/NucleicRemote/NucleicRemote.xcodeproj` in Xcode and run the `NucleicRemote` scheme. Pair it by scanning the QR code shown by the Mac app, or choose "Explore a demo" to try it without a Mac. The [iPhone app README](ios/NucleicRemote/README.md) has more detail.

## Architecture

```text
 Claude Code   Codex   Grok   ACP agents
       \         |       |        /
        +--------+-------+-------+
                     |
              backend adapters
                     |
             SessionController       one per session, sole writer
                     |
       +-------------+--------------+
       |             |              |
    Mac app     local storage    sync host
                JSONL, SQLite       |
                              iPhone and other hosts
```

Each adapter converts its agent's output into a shared event format. A `SessionController` actor gives those events a single order and is the only writer of session state. The Mac app, the database and remote clients all subscribe to it.

Transcripts are append-only JSONL files. Session metadata is stored in SQLite through [GRDB](https://github.com/groue/GRDB.swift).

`NucleicCore` holds the application logic and has no UI code. It is shared by the Mac app and two headless hosts: `nucleicd` on Linux and `nucleic-hostd` on Windows.

Start with [Runtime architecture](docs/RUNTIME_ARCHITECTURE.md) for the object graph, event pipeline and concurrency model.

## Repository layout

| Path | Contents |
| --- | --- |
| `Sources/NucleicApp` | SwiftUI Mac app |
| `Sources/NucleicCore` | Sessions, agents, git, approvals, containers, VMs and persistence |
| `Sources/nucleicd` | Headless Linux host |
| `Sources/nucleic-hostd` | Headless Windows host |
| `Tests` | Tests for the root Swift package |
| `hydrangea` | Hydrangea SDK, agent plugins, hydrangeaOS, the hydrashell shell and vendored dependencies |
| `ios` | iPhone app and widgets |
| `windows` | WinUI app, sandbox broker and Windows build script |
| `guest` | Agents and base images used inside VMs |
| `containers` | Sandbox and cloud runner images |
| `cloud` | Cloudflare Workers for the relay, runners, updates and website |
| `website` | Website source |
| `obsidian-bridge` | Obsidian plugin |
| `ml` | Training and evaluation for the on-device prompt classifier |
| `fixtures` | Recorded agent output and wire-format fixtures |
| `scripts`, `tools` | Build, release, diagnostic and repository tools |
| `docs` | Design documents, guides and incident reports |

## Development

### Common commands

| Command | Purpose |
| --- | --- |
| `make run` | Build and launch the development app |
| `make dev` | Build the development app |
| `make test` | Run the root package's tests |
| `make test-compile` | Compile every test target without running it |
| `make check-portability` | Run the Linux, iOS and package-boundary checks |
| `make tailscalekit` | Build the optional Tailnet dependency |
| `make edge-test` | Test the relay Worker |
| `make runner-test` | Test the runner Worker |
| `make clean` | Remove build products |

Use `make test` instead of `swift test`. It adds a time limit and reports which tests were still running if the suite hangs.

Hydrangea has its own tests:

```sh
cd hydrangea
swift test --disable-automatic-resolution
```

The files in `fixtures/protocol-abi` and `hydrangea/fixtures/protocol-abi` record the wire format shared by released apps. If one of those tests fails, treat it as a compatibility problem and do not regenerate the fixtures to make it pass.

### Linux

The Linux build produces the headless host. It does not include a desktop app.

```sh
swift build --product nucleicd
```

[`scripts/build-nucleicd-linux.sh`](scripts/build-nucleicd-linux.sh) creates the static x86-64 binary used by the cloud runner image. It requires the exact Swift version set at the top of the script.

### Windows

The Windows port is in progress. From PowerShell:

```powershell
.\windows\build.ps1 -Target all -Test
```

See the [Windows port plan](docs/WINDOWS_PORT.md) for its design and setup.

### Contributing changes

- Branch from `dev` and merge back into `dev`.
- Install the git hooks. They reject unusually large commits, which are usually build output added by mistake.
- Run `make test` before merging. Run `make check-portability` as well if you changed shared code.
- Update the relevant document in `docs/` when you change a protocol, a storage format or documented behavior.

## Branches and releases

Changes normally move through the branches in this order:

```text
feature -> dev -> canary -> staging -> rc -> main
```

| Branch | Channel | Build | Package |
| --- | --- | --- | --- |
| `dev` | Development | `make dev` | `make app-dev` |
| `canary` | Canary | `make canary` | `make app-canary` |
| `staging` | Beta | `make beta` | `make app-beta` |
| `rc` | Release candidate | `make rc` | `make app-rc` |
| `main` | Stable | `make stable` | `make app-stable` |

Each channel has its own bundle ID, so the apps can be installed side by side. The `make release-*` targets sign, notarize and publish a build. They need the credentials described in [`signing/README.md`](signing/README.md).

Version numbers live in [`VERSION`](VERSION) for the Mac app and [`ios/VERSION`](ios/VERSION) for the iPhone app. The release scripts update them. [BUILD.md](BUILD.md) documents the full process.

## Security and privacy

- Repositories, transcripts and metadata are stored on your own machines. Agents still send prompts and code to their model providers under the terms of your accounts with them.
- Connections between devices are end-to-end encrypted with the Noise protocol. The relay forwards ciphertext and cannot read session content.
- Nucleic stores its own secrets in the macOS Keychain.
- Control sessions run in a container by default, but some approved tools can run commands on the Mac itself. Read those requests carefully.
- Released Mac builds send at most one anonymous heartbeat a day to count active installs. It contains a random install ID, app and macOS versions, release channel, processor type and language. You can turn it off, and local development builds never send it.
- Problem reports are sent only when you submit one. A report includes the session transcript and the current git patch.

Do not put credentials, private transcripts or unreleased security details in a public issue.

## Documentation

| Topic | Documents |
| --- | --- |
| Product | [Product concept](NUCLEIC_CONCEPT.md), [Mac UX](docs/UX_MACOS.md), [iPhone UX](docs/UX_IOS.md) |
| Core design | [Runtime architecture](docs/RUNTIME_ARCHITECTURE.md), [Backend protocol](docs/BACKEND_PROTOCOL.md), [Backend adapters](docs/ADAPTERS.md) |
| Git and concurrency | [Worktrees](docs/WORKTREE_MANAGER.md), [File locking](docs/LOCKING.md), [nvrsion](docs/NVRSION.md) |
| Isolation | [Containers](docs/CONTAINER_ISOLATION.md), [macOS VMs](docs/MACOS_VM.md), [Linux VMs](docs/LINUX_VM.md) |
| Devices and sync | [Hydrangea](hydrangea/README.md), [Sync protocol](docs/SYNC_PROTOCOL.md), [Session transfer](docs/MESH_TRANSFER.md) |
| Cloud | [Infrastructure](docs/CLOUD_INFRA.md), [Cloud runners](docs/HYDRANGEA_RUNNER.md) |
| Building and testing | [Build and release guide](BUILD.md), [Observability and testing](docs/OBSERVABILITY_AND_TESTING.md) |

Some design documents describe planned work or an earlier state of the project. Check the status note at the top of each one, and rely on the code where the two disagree.

## License

This repository does not currently include a license for Nucleic as a whole. Some components have their own license files, including `hydrangea/os`, `hydrangea/shell` and the vendored code under `hydrangea/third_party`.
