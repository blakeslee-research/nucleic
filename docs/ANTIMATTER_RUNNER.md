# Nucleic — Antimatter Runner

> **Status (2026-07-10): design + first implementation slice.** The Antimatter Runner is a
> headless Nucleic host a user can dispatch agents onto *as if it were a macOS host*. It joins
> the user's Antimatter mesh as `PeerKind.cloud`, speaks the existing Noise/CBOR sync protocol
> through the deployed relay, and provides the same backend functionality the macOS app's
> backend provides. First deployment target is the Cloudflare developer platform (Workers +
> Durable Objects + Containers); self-hosting (plain container, or a spare Mac running
> `nucleicd` directly) is a stated goal and shapes every seam below.
>
> Builds on [CLOUD_RUNTIME.md](CLOUD_RUNTIME.md) (the `nucleicd` port thesis) and
> [MESH_TRANSFER.md](MESH_TRANSFER.md) (the mesh the runner joins). Where CLOUD_RUNTIME is the
> business/platform plan, this doc is the runner's *product + integration* design: mesh
> membership, virtualization tiers, intelligence delegation, the credential mesh, and the
> load balancer + Settings surface.

## 0. What ships in this slice

| Piece | Where | State |
|---|---|---|
| Runner control plane (Worker + `RunnerPool` DO + container binding) | `cloud/nucleic-runner/` | Implemented + unit-tested (node:test, same conventions as `nucleic-edge`) |
| Wire protocol: intelligence delegation + sealed credential mesh | `Sources/NucleicProtocol/Sync/RunnerMessages.swift` (+ envelope/capability plumbing) | Implemented + tested; additive, capability-gated |
| Sealed-credential crypto (`SealedCredentialBox`) | `Sources/NucleicProtocol/Sync/SealedCredential.swift` | Implemented + tested (X25519 + HKDF + ChaChaPoly) |
| `nucleicd` headless host daemon | `Sources/nucleicd/` | Implemented for macOS AND Linux — the CLOUD_RUNTIME Phase-2 port landed: the full protocol suite (Noise vectors, enrollment PoP, sealed boxes) passes on Linux under swift-crypto; GRDB green; approval server on BSD sockets; 0600-file secret store; relay WebSocket on SwiftNIO. A booted Linux `nucleicd` enrolls with the deployed relay, listens on it, and mints pairing codes — verified on aarch64 (glibc) AND **x86_64** (fully-static musl cross-build via `scripts/build-nucleicd-linux.sh`, booted under qemu), since **Cloudflare Containers run linux/amd64 only** |
| Runner container image | `containers/nucleic-runner/` | Dockerfile extending `nucleic-sandbox`; ships the static amd64 `nucleicd` (see its README). Gates: the `nucleic-sandbox` base image needs its linux/amd64 CI variant (CLOUD_RUNTIME §3.2), then registry push + wrangler `containers` block enablement |
| Settings ▸ Antimatter ▸ Runner (max containers, balancer policy) | `Sources/NucleicApp/RemoteAccessView.swift` + `RunnerSettings` in NucleicCore | Implemented |

## 1. Thesis

A runner is **just another mesh host**. `PeerKind.cloud` already exists, `PeerCapabilities
{canHost, canRunAgents}` already describe it, the relay (live at
`relay.nucleic.blakeslee.xyz`) already routes to any host that enrolls with proof-of-possession
of its static key, and every dispatch verb a phone or sibling Mac uses against a Mac host
(`startChat`, approvals, `integrate`, session transfer, transcript fetch) works unchanged
against a host that happens to run in a container. So the runner is not a new protocol — it is:

1. **`nucleicd`** — the headless NucleicCore host (single `SessionController` writer,
   `TranscriptWriter` seq authority, `ApprovalCoordinator`, `WorktreeManager`, the three+
   adapters, `SyncHost` over a relay-only listener).
2. **A control plane** (`cloud/nucleic-runner`) that provisions, wakes, scales, and caps the
   containers `nucleicd` runs in — the part that is Cloudflare-specific and deliberately thin,
   so a self-hosted docker/podman driver can replace it behind the same HTTP surface.
3. **Three integration seams** that make a cloud host *feel* like a macOS host: sandbox tiering
   (§4), intelligence delegation (§5), and the credential mesh (§6).

## 2. Topology

```
 iPhone ─┐ Noise/CBOR (E2EE)          ┌────────────── Cloudflare ─────────────────┐
 Mac ────┼── WebSocket ───────────────►│ nucleic-edge Worker + Room DO (deployed)  │
 Mac #2 ─┘  (ciphertext only)         │        │ ciphertext frames                 │
                                      │        ▼                                   │
    Settings ▸ Runner ── REST ───────►│ nucleic-runner Worker + RunnerPool DO      │
    (pool credential)                 │   placement · maxContainers · fencing      │
                                      │        │ start/stop/exec                   │
                                      │        ▼                                   │
                                      │ ┌── runner container (host-of-record) ───┐ │
                                      │ │ nucleicd — SessionController,          │ │
                                      │ │ Transcript, Approvals, Worktrees,      │ │
                                      │ │ SyncHost ◄─ Noise terminates HERE      │ │
                                      │ │ claude/codex/grok + shims              │ │
                                      │ └───────────┬────────────────────────────┘ │
                                      │             │ acquire/release (pool API)    │
                                      │        ┌────▼─────┐  ┌──────────┐           │
                                      │        │ session  │  │ session  │  … ≤ N    │
                                      │        │ sandbox  │  │ sandbox  │ (Settings)│
                                      │        └──────────┘  └──────────┘           │
                                      └────────────────────────────────────────────┘
```

- **One mesh peer per runner.** The runner's `nucleicd` owns one `DeviceIdentity`; its
  `HostID`/relay `roomId` is `sha256(staticKey)` like any Mac. Devices see one "Cloud" peer in
  the mesh roster, not N containers. This mirrors the macOS model exactly: a Mac is one peer
  that *internally* fans sessions out across sandbox containers via `ContainerManager`.
- **Session sandboxes are the scaling unit**, not mesh peers. `nucleicd` acquires them from the
  `RunnerPool` DO (Cloudflare Containers instances) the way `ContainerManager` drives
  `ContainerEngine` locally. The pool enforces the **max containers** setting and runs the
  **load balancer** (§7).
- The **host-of-record container** is also a sandbox (`RunSpec.container = nil` — the
  CLOUD_RUNTIME insight), so a runner with `maxContainers = 1` still works: sessions simply
  share the host container, exactly like the shared `nucleic-control` container locally.

## 3. Mesh integration (how devices see the runner)

Pairing and dispatch reuse mesh mechanics verbatim:

- **Enrollment/pairing.** Provisioning happens from the Mac app (Settings ▸ Antimatter ▸
  Runner) or, later, iOS. The provisioning device calls the runner control plane, which boots
  the container; `nucleicd` generates its identity *inside* the container (the private key
  never leaves it), enrolls with the relay via the existing X25519 PoP flow, and returns a
  `PairingPayload` (host static key + fresh PSK + relay room fields — the QR payload, minus the
  QR) over the provisioning channel. The device completes Noise XXpsk0 through the relay and
  pins the runner like any host. Because the runner is a `MeshMember` with
  `kind: .cloud, capabilities: {canHost: true, canRunAgents: true}`, **roster gossip introduces
  it to every other mesh device automatically** — one device provisions, the whole mesh can
  dial it.
- **Dispatch.** `startChat` into a runner project, approvals (first-responder-wins), model/
  effort/auto/ship changes, `fetchDiff`, transcript fetch, and session transfer
  (`TransferOffer` → chunks → 2-phase commit) are the existing verbs; the runner advertises the
  matching `WireCapabilities` and the Mac sidebar's unified local/remote representation renders
  its projects and sessions like a sibling Mac's. "Move to Cloud" is the same "Move to Mac"
  flow gated on `canReceiveSessionTransfer` + `PeerKind.canOwnSessions` (already true for
  `.cloud`).
- **Presence/wake.** A device connecting to the runner's room signals the RunnerPool DO to wake
  the container if asleep (relay presence → pool wake hook), mirroring CLOUD_RUNTIME §3.3.

## 4. Virtualization tiers (mirroring the macOS desktop's concept)

The macOS host tiers work as: **lightweight containers** (Apple containerization) for ordinary
build/test/scripting, **desktop VMs** (Linux/macOS, Virtualization.framework) for GUI work,
with per-tier caps (`nucleic.macvm.maxConcurrent`, enforced in `MacVMManager.ensureRunning`).
The runner mirrors the concept on Linux infrastructure:

| Tier | Local (Mac) analogue | Runner implementation | Status |
|---|---|---|---|
| 0 — in-place | shared `nucleic-control` container | agent runs in the host-of-record container (`RunSpec.container = nil`) | now |
| 1 — lightweight session containers | per-session `ContainerEngine` containers | sibling Cloudflare Containers acquired from `RunnerPool` (`/v1/pool/sandbox/acquire`); on self-host, a docker/podman driver behind the same seam | now (pool side); nucleicd driver next |
| 2 — Linux desktop VMs (GUI orchestration) | `linux_vm_exec` / `linux_vm_computer` | **future** — Cloudflare Containers cannot nest KVM, so tier 2 lands with self-host (QEMU/KVM on the operator's box) or an alternate provider slotted behind the same `RunnerSandboxProvider` seam. The pool schema already carries `tier` so the wire/API doesn't churn when it lands | future, planned-for |

The seam that keeps tier 2 cheap later: `nucleicd` asks an abstract *sandbox provider* for
"a sandbox of tier T with resources R"; the Cloudflare provider maps T0/T1 today and rejects
T2 with a typed "unsupported on this provider" the UI can explain; a self-host provider maps
T2 to a desktop VM. Agent-facing tools stay identical (`linux_container` now; `linux_vm_*`
when tier 2 exists), so sessions are portable between a Mac host and a runner.

## 5. Intelligence: replacing Apple Foundation Models in the cloud

`IntelligenceProviding` (12 methods — summaries, naming, turn classification, triage, bash
map/reduce, trunk-summary folds, host-exec reason audits) is the seam; AFMs are app-side only.
The runner offers **the user's choice** of replacement (`nucleic.runner.intelligenceMode`):

1. **`agent`** — an `AgentIntelligenceProvider` backed by one of the user's authenticated
   agents (the credential mesh already puts Claude/Codex/Grok credentials on the runner): a
   small/cheap SKU, strict prompt templates, heuristics as validation guardrails (reusing
   `HeuristicSummary.echoesCommands` / `.isGrounded` the way `AppleIntelligenceProvider` does).
2. **`mesh`** — delegate to an Apple-Intelligence-capable device in the mesh. A Mac/iPhone
   advertising `WireClientCapabilities.canProvideIntelligence` receives
   `HostMsg.intelligenceRequest` (kind + inputs, content-minimal), runs it on its local
   `AFMRequestQueue` (background priority), replies `ClientMsg.intelligenceResult`. The runner
   applies per-kind timeouts and falls through when no capable device is connected. (Wire
   types land in this slice; the device-side executor rides the existing AFM queue.)
3. **`heuristic`** — `HeuristicIntelligence`, the same model-free fallback the Mac uses with
   AI off. Always the terminal fallback of modes 1–2; `auditHostExecReason` stays fail-closed
   (`.notChecked`) whenever no model path is available.

Delegation is capability-gated both directions: the host advertises
`WireCapabilities.canDelegateIntelligence` (so a client never sends an unsolicited result at a
host that would choke on the unknown `ClientMsg` tag), and only clients advertising
`canProvideIntelligence` are asked.

## 6. The credential mesh

Today, credentials live on the Mac (Keychain: Claude OAuth JSON, control API keys, GitHub
token; dot-dirs: `~/.codex/auth.json`, `~/.grok/config.toml`, …), get seeded into sandbox
containers per turn, and refreshed tokens are synced *back* (`syncClaudeLoginBack`,
`syncCodexLoginBack`). The runner generalizes exactly this, over the mesh's E2EE channel:

- **The vault.** Each client device keeps a `CredentialManifest` — the mirrored set of
  credential records `{kind, payload, updatedAt, provenance}` for agents + platforms (Claude
  OAuth, Anthropic/OpenAI/xAI API keys, Codex auth.json, agent home files, GitHub token). The
  manifest is **mirrored across all mesh devices** (macOS, iOS) via the existing roster-gossip
  discipline (idempotent, `updatedAt`-monotonic per kind), so any single mesh member can serve
  a runner and any single member can run refreshes for the whole group.
- **At rest / Secure Enclave.** The vault is encrypted at rest with a device-local key. Where
  Secure Enclave exists, the vault key is wrapped by an SE-resident **P-256** key
  (`kSecAttrTokenIDSecureEnclave`); honesty note per CLOUD_RUNTIME §5: Curve25519 keys cannot
  live in the SE, so the *sealing* keypair (below) is Keychain-held, and what the SE protects
  is the at-rest wrap. Never claim more.
- **Sealed injection (device → runner).** The runner's `nucleicd` generates an ephemeral
  X25519 *credential-sealing* keypair at provisioning (inside the container; distinct from the
  Noise identity so credentials can be re-sealed across identity rotation). When it lacks or
  loses a credential (fresh boot, expiry), it pushes `HostMsg.credentialNeeded {kinds,
  sealingPublicKey}` to connected clients; a holding device replies
  `ClientMsg.credentialProvision(SealedCredentialEnvelope)` — each record sealed directly *to
  the runner's key* with `SealedCredentialBox` (ephemeral X25519 → HKDF-SHA256 →
  ChaChaPoly-AEAD, context `nucleic-sealed-credential-v1`, recipient key + kind bound as AAD).
  The relay and control plane only ever carry ciphertext — same posture as sandboxed sessions
  today, where the host seeds credential files straight into the container.
- **On the runner.** Records land as 0600 files/env exactly where the local sandbox seeding
  puts them (`.credentials.json`, `~/.codex/auth.json`, agent homes, `GITHUB_TOKEN`), then flow
  into session sandboxes through the existing per-turn seeding.
- **Refresh, one member for the group.** OAuth refresh rotates refresh tokens, so concurrent
  refreshers revoke each other (the exact race `codexControlAuthMode == .apiKey` exists to
  dodge). The mesh elects **one refresher per credential kind** via a
  `CredentialRefreshLease {kind, holderDeviceID, expiresAt}` — gossiped like roster state,
  preferring a Mac (Keychain, usually awake), falling back to the runner itself. The lease
  holder refreshes; the rotated record propagates as a manifest update
  (`HostMsg.credentialUpdate` to devices, sealed per-device; ordinary mirror gossip between
  devices); everyone else only ever *reads*. A stale lease (holder offline past `expiresAt`)
  is simply re-acquired — monotonic `updatedAt` makes late writes harmless.

## 7. Load balancer + Settings

- **Placement.** `RunnerPool` DO owns the instance registry `{instanceId, state, sessions,
  epoch, lastSeenAt}` and places each `sandbox/acquire` by policy:
  `least-sessions` (default) or `round-robin`. Placement is a pure function
  (`placeSandbox()`), unit-tested, and returns the chosen instance + a **monotonic fencing
  epoch** (stale instances' writes are rejected — CLOUD_RUNTIME §3.3's zombie-writer answer).
- **Max containers.** `Settings ▸ Antimatter ▸ Runner` gains a stepper
  (`nucleic.runner.maxContainers`, default 4, clamp 1…16 — mirroring
  `nucleic.macvm.maxConcurrent`'s pattern) plus a balancer-policy picker
  (`nucleic.runner.balancerPolicy`). The Mac pushes these to
  `PATCH /v1/pool/settings` with the pool credential; the DO clamps server-side too and
  enforces at acquire time (`pool_at_capacity` → nucleicd falls back to tier-0 in-place
  execution, never a failed dispatch).
- **Scale-to-zero.** DO alarms reap idle sandboxes (idle-timeout parity with
  `ContainerManager`'s idle timers) and sleep the host container per CLOUD_RUNTIME §3.6
  lifecycle economics; relay presence wakes it.

## 8. Control plane (`cloud/nucleic-runner`)

Follows `nucleic-edge` conventions exactly (strict TS, node:test, hash-only KV storage,
constant-time compares, HMAC `payload.signature` tokens).

- **Auth.** Two-tier, mirroring `relayToken`: a **pool credential** (`poolId.poolSecret`,
  minted at pool creation, hash-only in KV) and short-lived **instance tokens** the DO mints
  for container↔pool calls. Pool creation requires X25519 PoP of the *provisioning device's*
  static key (context `nucleic-runner-enroll-v1:` — same algorithm as `relayEnroll`, different
  context string so proofs can't be replayed across services); the pool credential is then
  shared to other mesh devices over the E2EE mesh channel, like relay memberships are today.
- **Routes.**
  - `POST /v1/runner/enroll/challenge` / `POST /v1/runner/enroll` — PoP → `{poolId, poolSecret}`
  - `GET /v1/pool/status` · `PATCH /v1/pool/settings` (pool credential) — Settings surface
  - `POST /v1/pool/provision` / `POST /v1/pool/wake` / `POST /v1/pool/stop` — host container
    lifecycle
  - `POST /v1/pool/sandbox/acquire` / `POST /v1/pool/sandbox/release` (instance token) —
    nucleicd's tier-1 sandbox seam
  - `POST /v1/pool/heartbeat` (instance token) — liveness + session counts for placement
- **Bindings.** `RUNNER_POOLS` DO namespace (`RunnerPool`), `RUNNER_CONTAINER` Containers
  binding (`RunnerContainer`, image `containers/nucleic-runner`), KV `NUCLEIC_RUNNER_TOKENS`,
  secrets `RUNNER_TOKEN_SECRET` / `RUNNER_ADMIN_SECRET`. Domain: `runner.nucleic.blakeslee.xyz`.
- **Self-hosting.** The Worker surface is deliberately plain HTTP + one DO; a self-host bundle
  is the same `nucleicd` image plus a small compose file where the "pool" is a local supervisor
  speaking the same routes (docker/podman). Nothing in `nucleicd` knows it's on Cloudflare.

## 9. `nucleicd`

The headless host daemon. It **runs on macOS and on Linux**: macOS for the spare-Mac self-host
rung, Linux for the runner container. The CLOUD_RUNTIME Phase-2 port is done — the seams landed
exactly where §3.1 predicted: CryptoKit→swift-crypto behind `canImport(CryptoKit)` (interop
pinned by the protocol suite passing on Linux), Keychain→0600-file `LinuxSecretStore`, the
approval server's TCP leg on BSD sockets (mirroring its AF_UNIX path), the relay WebSocket on
SwiftNIO (corelibs' URLSession WS rides libcurl's experimental WS, absent from distro builds),
`os.Logger`→a stderr shim, Apple containerization/Virtualization excluded with stub actors
(`LinuxSupport.swift`) so the shared object graph compiles unchanged. Design rules:

- **Relay-first, LAN-optional.** The runner listens on the relay (`RelayListener`) always; LAN
  and tailnet only when configured (a self-hosted Mac mini on your LAN wants both).
- **Config via env** (`NUCLEIC_RUNNER_*`): control-plane URL + instance token, relay URL,
  data dir, transports, display name. No interactive setup; `nucleicd --print-pairing` emits
  the pairing payload for the provisioning channel.
- **Same single-writer runtime.** It drives the same `AppStore`-rooted object graph headlessly
  (the CLOUD_RUNTIME "no TS twin / no fork" commitment) — identical semantics local and cloud.

## 10. Risks / honesty notes

- **Trust tier.** A runner container holds plaintext code, transcripts, and injected
  credentials while running — it is a *trusted endpoint like your Mac* on operated
  infrastructure, **never** "E2EE execution." Publish the CLOUD_RUNTIME §5 three-tier table
  wherever runner marketing appears; the credential mesh's sealed injection means Nucleic's
  edge code never sees plaintext credentials, which is the honest, strong claim.
- **Linux port has landed its go/no-go** (CLOUD_RUNTIME §11.1's tail risk is now bounded): the
  protocol vectors pass on Linux and a booted Linux `nucleicd` enrolls + listens on the deployed
  relay. Remaining Linux follow-ups are operational, not existential: run the *NucleicCore* test
  suite on Linux (only the protocol suite runs there today), verify a full agent turn in-container
  (`claude` on the BSD-socket approval server), image push + weekly rebuild CI, and the
  checkpoint/restore choreography (CLOUD_RUNTIME §3.5).
- **Anthropic ToS flux** on BYO subscription tokens: unchanged mitigation — API-key/Console
  fallback first-class (`controlAuthMode == .apiKey` already exists end-to-end).
- **SE overclaim hazard:** the SE wraps the vault at rest; sealing keys are Curve25519 in the
  Keychain. Copy must not blur this (see §6).
