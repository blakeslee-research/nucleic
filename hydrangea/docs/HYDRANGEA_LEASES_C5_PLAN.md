# Hydrangea C5: cross-host workspace leases

Status: IN PROGRESS, 2026-10-18. Item C5 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md#track-c-workspaces-and-tracing-second-priority-c2-can-start-now)
("L, then XL"; blocked on B5 lanes, which have since landed). The owner decided carriage (§6
decision 1) and phase-2 scope (decision 2) on 2026-10-16; the other §6 items take their
recommendations. P1 (wire vocabulary), P2 (lease model), P3 (the grantor service, with the
node's borrower client), P4 (the borrower's wiring: relay presence probe, summary re-stamp,
`.lease` lane role, ack batching, reconnect and restart tests) and P5 (lanes both ways: the grantor
follows the session lane and serves the write-back lane, the exit held for the owner's applied
cursor, the host's presence probe source) are built, Linux green, Darwin not run (P1 and P2 committed in 4e51c7142, P3 in a59a63070; P4 committed in 05992e114, P5 in d58292093); §8
records them as built, with the corrections to the design below (§8.3, §8.5, §8.7, §8.9).
P6's runtime bridges, mounts, exact cursor and completion note, and P7's placement are built,
committed in 92eab9d5e0, in §8.11; §8.12 records the prepared-checkout/adoption/parking/trace work for P8.
P8's first half (the adopt-as-baseline replica option, write-back conflict parking with provenance,
the prepared checkout) is built, 2026-10-19, uncommitted, Linux green, Darwin not run: §8.13.
P9 and P10 are built, 2026-10-20, uncommitted, Linux green, Darwin not run (§8.15): the causal
stamp that closes the cross-connection reorder race, fenced-lease adoption, the completion note
that says what parked, the four lease drills, and the app's borrower composition with the parked-edit
provenance display. What remains before C5 is done is §8.16.

Inputs:

- The 2026-10-08 owner decision: container/VM engines, **cross-host workspace leases** and
  shell-to-kernel tracing move **into the SDK**. Leases come after continuity, tracing and the daemon.
- [HYDRANGEA_RUNNER.md §4.1](HYDRANGEA_RUNNER.md) (mesh remote environments) and work-queue item 9,
  as re-phased on 2026-10-03 by the owner (KG `MeshEnvironmentBalancing`):
  - v1 leases are **exec-only**, and computer use is phase 3;
  - their worktree visibility **waits for B5's per-chat lanes**, not a bespoke delta push;
  - serving defaults **on** for the same account's paired devices, with a per-class opt-out;
  - spill-over is automatic, with a transcript note;
  - a lease shares only the session's checkout into the guest, at the owner's absolute worktree
    path, and never the grantor's own project root.
- [HYDRANGEA_WORKSPACES_C1_PLAN.md](HYDRANGEA_WORKSPACES_C1_PLAN.md) §1.6 and D5 as built:
  - `WorkspaceLease` is `Codable` and carries `ownerGeneration` "so C5 can wrap it";
  - `WorkspaceExecProvider: WorkspaceLeasing`, `WorkspaceExecAdapter`, `WorkspaceEndpointBinder`;
  - `PreparedWorkspace.leaseID` and `WorkspaceRunAttachment.leaseID`;
  - `VMEngineExecProvider` and the `.vm` placement;
  - L3's `WorkspaceHostProfile`/`LinuxHostProbe`.
- [HYDRANGEA_CONVERGENCE_B5_PLAN.md](HYDRANGEA_CONVERGENCE_B5_PLAN.md) §3–§5 and §9–§11: lanes, the
  `.lease` follower role, `laneLeaseHolders`, lock vocabulary and implicit locks, parked edits,
  standby election (B6), the trace tail on the lane.
- [HYDRANGEA_SDK_DESIGN.md](HYDRANGEA_SDK_DESIGN.md) §7.3: the v2 corpus freeze, and the 2026-10-14
  reviewed exception for the three lane discriminators (both corpora now 270 files per tree).
- [docs/REMOTE_LIVE_VIEWS.md](../../docs/REMOTE_LIVE_VIEWS.md) §4: the SDK's generic live-view
  primitive (`viewOpen`/`viewInput`/`viewFrames`/`viewClose`, `LiveViewMux`).
- `HydrangeaTransfer` (the 2PC `TransferOffer`/`Accept`/`Reject`/`Commit`) and
  `HydrangeaProtocol`'s lock messages (`hydrangeaLockAcquire`/`Release`, `HydrangeaLockDecisionMsg`).

---

## 0. What already exists (survey, HEAD `8fcdab6ec`)

C5 needs very little new machinery. Most of it is already in the tree, waiting:

| Piece | Where | What C5 uses it for |
|---|---|---|
| `WorkspaceLease` (`id`, `workspace`, `physicalName`, `generation`, `owner`, `ownerGeneration`, `kind`, `isFenced(by:)`) | `HydrangeaWorkspaces/Lease/WorkspaceLease.swift` | the grantor's local hold, wrapped unchanged (§1.3) |
| `WorkspaceExecProvider` (`acquire(…endpoint:)`, `exec`, `attach(onLost:)`, `detach`, `diagnoseExit`) | `HydrangeaWorkspaces/Lease/WorkspaceExecProvider.swift` | the borrower's remote provider conforms to it; the grantor drives its own local ones |
| `WorkspaceExecAdapter` (`Providers { containers, vms }`, lease table keyed by `leaseID`) | `HydrangeaWorkspaceRuntime/WorkspaceExecAdapter.swift` | gains a remote fallback provider; no port signature changes |
| `WorkspaceEndpointBinder`, `WorkspaceControlPlane.bindAfterStart` | `HydrangeaWorkspaces/Host/WorkspaceEndpointBinder.swift` | the run lease's endpoint stays bound on the borrower (§1.7) |
| `LaneFollowRole.lease` ("ops only, for a borrowed environment (C5)") | `HydrangeaProtocol/Convergence/LaneMessages.swift` | the grantor follows the session's lane |
| `HydrangeaConvergenceHostDelegate.laneLeaseHolders(_:)` and the `.lease` authorization arm | `HydrangeaNode/Convergence/{HydrangeaConvergenceHostDelegate,HydrangeaNodeLanes}.swift` | the owner serves its lane to its grantors |
| Live views: namespaced, credit-windowed, resumable (`epoch`/`afterSeq`), control-scope input, path-aware budgets, `PeerClient.openView` | `HydrangeaMesh/LiveViewMux.swift`, `HydrangeaProtocol/Sync/LiveViewMessages.swift`, `HydrangeaMesh/PeerClient.swift` | the lease channel (§2.1) |
| `RunnerPresence.environmentProfile` (`classes[{class, nativeArches, emulatedArches, capacity, inUse, queued}]`, `hostPressure`) | `HydrangeaProtocol/Sync/MeshCastChannels.swift` | grantor capacity (§3.2) |
| `MeshDispatchScorer.effectiveLoad`/`classesShort` | `HydrangeaProtocol/Sync/MeshDispatch.swift` | the "less loaded" rank and the spill trigger |
| `HydrangeaStandbyElection.misses` (direct path, steady power, strain, departing, project and key held) | `HydrangeaNode/Resuscitation/HydrangeaStandbyElection.swift` | the grantor's hard filters (§3.2) |
| `HydrangeaSessionFence` (`observe`, `claim`, `mayRun`) | `HydrangeaNode/Resuscitation/HydrangeaSessionFence.swift` | the grantor's view of the owner generation (§1.6) |
| Gate projection from the lock ledger (lock identity → `GateRule`) | `HydrangeaWorkspaces/Gate/` (W3) | the leased workspace's gate policy, computed on the grantor (§1.8) |
| Parked edits (B5 §10) | `HydrangeaConvergence` `ImplicitPathLocks`, the app panel | write-back conflicts (§1.5) |
| The drill harness and the lane fake mesh | `Tests/HydrangeaNodeTests/Drills/`, `…/Convergence/HydrangeaNodeLanes*Tests.swift` | every slice's Linux validation (§5) |

Two gaps found:
- `WorkspaceExecAdapter.acquire` passes `ownerGeneration: nil`. The port's `prepare` has no
  generation, so C5 adds a host-supplied `ownerGeneration(for:)` closure to the adapter (defaulted
  to nil, so no call site changes).
- `HydrangeaNode` does not depend on `HydrangeaWorkspaces`. That target is Foundation +
  `HydrangeaProtocol` only, so adding the edge costs the node nothing in portability (§4, decision 9).

In flight in sibling work at the time of writing (uncommitted, not yet reviewed here):
- D1's `HydrangeaToolServer` target, whose `Binding/` is the SDK's `WorkspaceEndpointBinder` over a
  token-multiplexed MCP server on loopback TCP and unix sockets. That is the binder §1.7's run lease
  uses on the borrower.
- A run-loss surface on the adapter: `attachRun(onLoss:)` with `WorkspaceRunLoss`, and a
  `WorkspaceRunSupervisingProvider` refinement. The remote provider should conform to it, so a lost
  lease reaches the run as a typed loss with its revoke reason (§1.4 "Revoke"), not as the generic
  message.

---

## 1. Vocabulary

### 1.1 What a cross-host workspace lease is

A **cross-host workspace lease** lets a session's work execute in a workspace that **another
host** provides, while the session, its transcript, its approvals and its fence stay with the
owner. Three hosts are named in this plan:

- the **owner** (borrower): the host that owns the session at fence generation `G`;
- the **grantor**: the host whose engine runs the workspace;
- the **standby** (B6): the host that would take the session over.

The motivating cases:

| Case | Borrower | Grantor | Class |
|---|---|---|---|
| A Linux container for a host that cannot run one (a shell-only `hydrangead`, a Windows host without wslc, a laptop at its container ceiling) | any | an always-on Mac (Apple containerization) or a KVM Linux host (L2 microVM) | `sessionContainer`/`scratchContainer` (wire `linuxContainer`) |
| A macOS VM for Xcode or simulators | a Linux, Windows or cloud host, or a Mac at its VM ceiling | a Mac with a free VM slot | `macOSVM` (wire `macVM`) |
| A Linux VM, or a native-arch guest | an arm64 Mac that needs x86_64, or a host at capacity | a KVM Linux host (cloud-hypervisor microVM, L1/L2) or another Mac | `linuxVM` |

A lease **never moves ownership**. It is not a transfer, and no Hydrangea-queue invariant applies
(RUNNER §4.1 "Leases, not sessions"). If the session should run beside its workspace, the existing
between-turn transfer moves it; that is a placement decision, not part of the lease.

**`host` is not leasable** (decision 10). Lending a host shell is remote code execution as the
grantor's user, with no workspace boundary and no gate. The classes leased are exactly the
guest classes.

### 1.2 Two lease kinds

| Kind | What runs in the remote workspace | Tool endpoint | Phase |
|---|---|---|---|
| **Exec lease** | the commands a platform tool issues (`linux_container`, `linux_vm_exec`, `mac_vm_exec`, a `.vm` placement's execs). The agent CLI stays on the owner | none (exec-only, like C1's `.vm` arm) | 2 (this plan's slices) |
| **Run lease** | the agent CLI itself (a containerized run placed remotely) | tunnelled back to the owner (§1.7) | 2b, after D1 (decision 2) |

The run lease needs more than a tool endpoint: it needs the agent home staging, the credentials
proxy and the native resume file, all of which live on the owner today. Moving the *session* to the
grantor does the same job with machinery that already exists (B2 handoff, co-location). So this
plan recommends shipping exec leases first, and answering "this run cannot be placed here" with a
move until run leases have a demonstrated need.

### 1.3 The types: a remote lease wraps a local lease by `leaseID`

```swift
/// HydrangeaWorkspaces/Lease. A grant: the grantor's local lease plus where it lives.
/// `local.id` is the lease id on every host; the borrower's adapter records `local` in its own
/// lease table, so `PreparedWorkspace.leaseID` and `WorkspaceRunAttachment.leaseID` name the
/// remote lease with no new field.
public struct MeshWorkspaceLease: Sendable, Hashable, Codable {
    public let local: WorkspaceLease           // as the grantor holds it (owner, ownerGeneration, generation)
    public let grantorDeviceID: String
    public let borrowerDeviceID: String
    public let grantorEpoch: String            // the grantor node's boot instance; a restart ends every lease
    public let architecture: String            // what the guest runs at ("arm64", "x86_64")
    public let emulated: Bool                  // encoded only when true
    public let guestWorktreePath: String?      // the owner's absolute worktree path, as mounted in the guest
    public let grantedAt: Date
    public var id: UUID { local.id }
}
```

- The **borrower** never constructs a `WorkspaceLease` for a remote workspace. It takes the
  grantor's `local` verbatim, so `owner`, `ownerGeneration`, `generation` and `physicalName` all
  mean what they mean on the grantor.
- `WorkspaceLease.generation` stays the grantor engine's generation. A restart there invalidates
  the lease exactly as it would locally (`isCurrent(atGeneration:)`).
- `WorkspaceLease.isFenced(by:)` is the takeover test, unchanged (§1.6).
- The **request** is portable. It names no host path, because none would exist on the grantor:

```swift
/// HydrangeaWorkspaces/Lease. What a borrower asks for. The grantor's host resolves it into a real
/// WorkspaceSpec (its own image cache, storage roots and mounts) through WorkspaceLeaseSpecResolver.
public struct WorkspaceLeaseSpec: Sendable, Hashable, Codable {
    public let workspaceClass: WorkspaceClass
    public let architectures: [String]          // acceptable, in preference order
    public let allowsEmulation: Bool            // encoded only when true
    public let logicalName: String              // WorkspaceID.name: the same name across leases, so a warm guest is reused
    public let image: String?                   // container image reference / VM base reference; nil = the grantor's default for the class
    public let cpus: Int?, memoryGiB: Int?, diskGiB: Int?
    public let workdir: String?                 // guest path
    public let env: [String: String]
    public let guestUser: WorkspaceUser?
    public let worktree: LeaseWorktree?         // {sessionID, projectUUID, guestPath}: mount the session's lane at guestPath
}
```

Host-only `ContainerSpec` fields (`relayedSockets`, `agentHome*`, `extensions`) are not sent. The
grantor's resolver applies its own provisioner, so its product shims (git/gh, cloudflared) are its
own business. An exec lease has no control socket, so the git and gh shims that need one are
absent: `git push` from a leased workspace has no credentials in phase 2 (§7).

### 1.4 Lifecycle

```
           offer ──► granted ──► attached ──► (execs) ──► released
             │          │           │  ▲                     ▲
   refused ◄─┘          │           ▼  │ resume              │
                        │       orphaned ──(grace)──► reaped ┘
                        └──────────── revoked(reason) ◄──── any state
```

| Step | Who | What happens | Reuses |
|---|---|---|---|
| **Offer** | borrower → grantor | `offer{leaseID, sessionID, ownerGeneration, lockIdentity, spec, gatePolicy, adopt?}`. `leaseID` is chosen by the borrower, so a re-sent offer after a reconnect is idempotent | transfer's offer idempotence by id |
| **Grant / refuse** | grantor | Admission against the grantor's own caps (`MacVMAdmission`, container caps), the fence check (§1.6) and the serving opt-in (§3.3). Grant returns a `MeshWorkspaceLease`. Refuse returns a raw-string `WorkspaceLeaseRefusal`. There is no "queued" state: a full grantor refuses with `capacity`, and the borrower tries the next candidate | `TransferRejectReason`'s raw-string-struct shape; the lock decision's typed outcome |
| **Attach** | both | The grantor follows the session's lane as `.lease` and gets a reset. The workspace mounts the lane checkout at `guestWorktreePath`. The borrower follows the grantor's write-back lane (§1.5). The borrower's adapter records the lease, and `attach(onLost:)` registers the run | B5 lanes; `WorkspaceLeasing.attach` |
| **Exec** | borrower → grantor | `exec{leaseID, execID, argv, env, workdir, user, stdin, laneOpSeq}`. The grantor waits until its lane checkout has applied `laneOpSeq` (the owner's lane cursor when the tool call started), bounded at 5 s, then runs the exec through its local provider. Output streams back. The exit is reported only after the write-back fence for that exec has been applied on the owner (§1.5) | `WorkspaceExecProvider.exec` |
| **Heartbeat** | grantor ↔ borrower | The grantor emits a `heartbeat` event every 5 s idle (the lane keepalive cadence). The borrower's liveness is its own `ack` input (output positions; an empty one is the idle keepalive), sent at least every 5 s: a live-view producer never sees the mux's credit acks (§8.3). "Renewed by use": any input renews | lane keepalive; the `ack` input |
| **Orphan** | grantor | No ack from the borrower for 15 s. Running execs continue, with output buffered to the ring cap and then back-pressured on the pipe. The borrower may re-open the channel with `resume{epoch, afterSeq}` within the 120 s grace | the lane server's 30 s linger; live-view resume |
| **Release** | borrower → grantor | `release{leaseID}` from the adapter's `release` (run end, or the `.pin` dropped). The grantor releases its local lease, and the class's own idle timer decides when the guest stops or suspends. Idempotent | `WorkspaceLeasing.release` |
| **Revoke** | grantor | `ended{leaseID, reason}`, with reason one of: `fenced`, `departing`, `servingDisabled`, `projectKeyLost`, `capacityReclaimed` (idle leases only), `orphaned`, `workspaceLost`, `grantorRestarted`. The borrower fires the attachment's `onLost` | `WorkspaceLeasing.attach(onLost:)` |

**Timers** (decision 13; drills run them on the node clock): heartbeat 5 s; borrower silence to
orphan 15 s; orphan grace 120 s. The borrower suspects the grantor after 15 s without a frame, then
confirms through B4's relay presence probe before declaring the lease lost, so a Wi-Fi blip does not
fail a build.

### 1.5 Worktree visibility and write-back

Phase 2 shares files through lanes in both directions. No mesh file service and no FUSE are
involved; those are phase 3.

- **Forward (owner → grantor).** The grantor follows the owner's `.session(sessionID)` lane with
  role `.lease`. The owner's `laneLeaseHolders(sessionID)` names the grantor, which is how
  authorization already works. The lane checkout is a git worktree of the grantor's own clone (B5
  wave 3), placed under the grantor's lease root rather than `.lanes/`, so it never collides with a
  standby lane of the same session. The guest mounts it at the owner's absolute worktree path. The
  exec barrier (`laneOpSeq`) makes the remote command see the edit the agent made just before it.
- **Back (grantor → owner).** The grantor serves a new lane subject, **`LaneSubject.lease(leaseID)`**,
  whose writer is the grantor. It reuses the same capturer, publisher and chunk dedup. The owner
  follows it and applies ops into the session's real worktree with phase 4's rule: a path the owner
  changed since the exec's base cursor is **parked** (B5 §10's surface), never overwritten. Each
  exec ends with a fence on that lane. The grantor reports `exit` carrying `writeBackOpSeq`, and the
  owner's provider returns the exit to the tool only after its follower has applied through that
  opSeq. Remote writes therefore look local to the agent.
- **Echo suppression.** An op the owner applied from the write-back lane is tagged with its origin,
  so the owner's own session lane does not stream it back to the grantor as new. The grantor's
  checkout already holds it. This reuses the lane's existing echo suppression (B5 phase 3).
- **Scope.** Lane scope excludes gitignored paths. Build outputs (`node_modules`, `.build`,
  `DerivedData`) therefore stay in the leased workspace and persist there while the warm guest
  lives, and do not come back. That is the same visibility a standby has, and usually what a build
  wants. Phase 3's live mount closes the gap if a need appears.
- **Direct path.** Lanes never ride the relay, so a grant needs a live direct path. If the path
  drops mid-lease, execs keep streaming over whatever connection the channel has, and the
  write-back fence waits for the path. After 30 s the exec's exit is reported with
  `writeBackPending`, which the tool result surfaces.

### 1.6 The owner fence and the standby election

- **The offer carries the stamp.** `ownerGeneration` comes from the owner's `HydrangeaSessionFence`.
  The grantor folds it into its own fence store with `observe`, so it never needs a separate
  message. It refuses an offer whose generation is below a stamp it has already stored (refusal
  `fenced`).
- **A newer stamp revokes.** When the grantor observes a newer stamp for a leased session (by
  gossip, a summary, or a newer owner's offer), every lease at the old generation is revoked with
  `fenced`, and its running execs are killed. This is AGENT_RESUSCITATION decision 7 applied to a
  borrowed workspace: a superseded owner's post-claim output is discarded. Write-back frames carry
  `ownerGeneration`, and an owner drops frames for a generation that is not its own.
- **Owner dies → the lease ends with the takeover, or is adopted.** The standby claims `G+1`. The
  dead owner's lease is fenced the moment the grantor sees `G+1`. Then:
  - *Adoption (decision 6, recommended).* The grantor keeps the fenced lease's guest warm for
    120 s. The new owner's offer carries `adopt{priorLeaseID, workspace}` at `G+1`, and the grantor
    issues a fresh lease over the same physical guest. Its forward lane re-attaches to the new
    owner with `ownerChanged`, which resets the checkout to the promoted worktree (the checkpoint
    rollback B5 wave 3 already does). Unreturned write-back from the interrupted step is discarded
    with it.
  - The grant also returns the fenced lease's **undelivered trace events** (§1.8), so B7's redo
    decision reads the interrupted remote step by its evidence instead of `unknown`.
  - Without adoption, the lease simply ends with the session's takeover, and the guest's state is
    lost.
- **How the new owner finds the grantor.** The owner stamps
  **`SessionSummary.leaseGrantorIDs: [String]?`** (encoded only when non-empty), exactly as it
  stamps `standbyDeviceID`. The resuscitation ledger keeps the last stamped summary, so after the
  owner's death the standby reads the same list with no extra message, and phones can show
  "running on Desk Mac's VM" (decision 8).
- **The election.** B6's scorer gains one preference: a peer that grants a live lease for this
  session ranks after "outside the owner's failure domain" and before RTT (decision 7). A standby
  that is also the grantor promotes with the workspace local, and the lease degenerates to a local
  lease. This is RUNNER §4.1's co-location, reached through the failover path.
- **Grantor dies → the fence is the lease epoch.** `grantorEpoch` is the grantor node's boot
  instance. The borrower marks the lease lost, fires `onLost`, and fails in-flight execs with
  `WorkspaceExecError.leaseLost`. When the grantor returns, its reaper finds leases from its previous
  epoch and tears down their guests, never resuming one. A late frame from an old epoch is refused
  by the borrower. The session itself is unaffected: the next tool call places again.

### 1.7 How a remote exec's tool endpoint reaches back

- **Exec leases need none.** The agent and its endpoint are on the owner, and the remote commands
  are plain processes, exactly C1's exec-only `.vm` arm. `WorkspaceControlPlane.bindAfterStart` is
  not called for a remote acquisition.
- **Run leases (2b) tunnel the relayed sockets by name.** The borrower binds the run's endpoint
  **locally**, through the same `WorkspaceEndpointBinder`, to a fresh borrower-side unix socket. The
  grantor's resolver relays a socket of the same `RelayedSocket.name` (`control`, and `proxy` for
  the credentials proxy) into the guest. Each connection the guest opens on it is piped over the
  lease channel as a multiplexed stream (`streamOpen`/data/`streamClose`) to the borrower, which
  connects it to its local socket.
  - **The binder does not change.** `isListening` is checked locally, plus one end-to-end probe
    through the tunnel.
  - **D1 still swaps only the binder.** After D1, the SDK's MCP server core
    (`HydrangeaToolServer`'s binder, in flight) is the binder's implementation, still on the
    borrower. Its unix-socket listener multiplexes by the lease's bearer token, so the tunnel's
    borrower end is just another connection to it. Neither the agent's tools nor the approval round trip
    ever execute on the grantor.

### 1.8 Gate policy and trace

- **Gate.** The offer carries the owner's `WorkspaceGatePolicy` (mode and static rules) and the
  session's **lock identity**; Orchestra workers share their supervisor's identity. The grantor
  holds the project, so it already replicates the project's lock ledger. It projects lock events
  into gate rules locally with the W3 core, so the owner never needs a policy-push message. The
  grantor's own policy can only **tighten** the mode (`enforce` beats `observe`): the owner of the
  metal decides the floor.
- **Trace.** Gate events, exec records and DNS answers from a leased guest are attributed to the
  lease's `owner` and carry `environment = lease(grantorDeviceID, class)`. The grantor sends them on
  the lease channel as `trace` frames with a cursor, and the owner ingests them into its own
  `HydrangeaNode.trace` producer under its fence. They then reach the standby on the lane's trace
  tail like any other event. The grantor keeps a bounded ring of un-acked events per lease (256
  events / 256 KiB, the tail's bounds) for resume and adoption. It stores none of them durably: the
  session's trace is the owner's chain.

---

## 2. The wire

### 2.1 Carriage: one live view per borrower→grantor pair (recommended)

Leases ride the existing live-view primitive under an **SDK-owned namespace,
`org.hydrangea.workspace.lease`**. The lease's lifecycle maps onto a view's:

| Lease concept | Live-view mechanism |
|---|---|
| The lease channel (one per borrower→grantor connection, all leases between them multiplexed by `leaseID`, so the 8-views-per-connection cap is never reached) | `viewOpen{namespace, sessionID: nil, params: {channelVersion}}`, opened over `PeerClient.openView` |
| offer (adopt is a field of it), exec, stdin, signal, release, ack (output positions and liveness) | `viewInput{inputSeq, body, blob}`, at **control scope**: the mux already drops input from a view-scope peer, which is the lease's scope floor |
| grant, refuse, exec output, exit, heartbeat, trace, revoke | `viewFrames`: `append` frames for output (body `{leaseID, execID, stream, offset}`, bytes in `blob`); `event` frames for the rest |
| reconnect | `viewOpen.resume{epoch: grantorEpoch, afterSeq}`. A different epoch means the grantor restarted, and every lease on the channel is lost |
| flow control, batching, byte budget, relay cap, path class | `LiveViewMux`'s credit window, 50/200 ms tick, token bucket and `pathChanged`, unchanged |

**Lossless output on a lossy-by-design primitive.**
- The mux discards queued `append` runs past its cap and asks for a `resync`. That is right for a
  panel and wrong for a build log.
- So the lease producer **never lets the mux queue**. It emits only while `!sink.isCongested`
  (awaiting `sink.waitForCredit()` otherwise), and holds output in its own per-exec ring (8 MiB). When the ring is full it stops reading the child's
  pipe, so the process itself is back-pressured.
- On `resync` it sends a `replace` carrying the ring from the borrower's last acked offset. The
  borrower deduplicates by `offset`.
- The acked offset is the borrower's own report: the producer never sees the mux's credit acks, so
  the borrower sends `ack{outputs: [{leaseID, execID, stdout, stderr}]}` inputs (§8.3).
- A queued `replace` drops every queued non-event frame of the view, other commands' appends
  included, so on a resync **every** ring rewinds, the first output frame after it is the
  `replace` (zero bytes when nothing is buffered), and the rest follow as `append`.
- This contract is the namespace's, and the drills test it with a forced overflow (§5, P9).

**Why not the alternatives.**
- **`appRequest`/`appEvent`** were rejected for lanes (B5 §8: "core SDK state inside an app-message
  channel"), and they have no per-subscription flow control (REMOTE_LIVE_VIEWS §1).
- **Transfer 2PC** fits a move, not a lease. A lease commits nothing on two sides: one idempotent
  offer/grant replaces it, and the write-back's "landed" signal is the lane fence. C5 reuses only
  transfer's typed raw-string refusal shape.
- **The lock domain** fits arbitration of paths in a replicated ledger owned by the project's
  authority. A lease is ephemeral, and its authority is the grantor, so leases are not entries in
  that ledger. C5 uses the lock domain for what it is: the gate projection (§1.8) and parked
  write-back.
- **Lane frames** are the file stream, and C5 reuses them for exactly that (§1.5). Exec output is
  not file state.

### 2.2 Every addition, classified

"Additive-optional" means no `protocol-abi` corpus file changes or is added. A defaulted value is
encoded only when it differs from the default, so existing vectors stay byte-identical, which
`ProtocolABIFixtureTests` pins (corpora stay **270/270** per tree). "New kind" means a new
`ClientMsg`/`HostMsg` discriminator: corpus growth, plus an owner-approved reviewed exception like
the lane messages.

| # | Addition | Where | Class | Corpus | Notes |
|---|---|---|---|---|---|
| 1 | `WireCapabilities.canServeWorkspaceLeases: Bool` | `Sync/WireMessages.swift` | additive-optional (encoded only when true) | none | A borrower opens the lease namespace only toward a host advertising it. The node sets it when a lease-serving delegate is supplied, and forces `canServeLiveViews` on with it (as it forces `canFollowLanes`) |
| 2 | `EnvironmentClassCapacity.leasable: Bool` | `Sync/MeshCastChannels.swift` | additive-optional in the `RunnerPresence` cast (encoded only when true) | none | The grantor's per-class serving opt-in. `inUse`/`queued` already count leased-out guests. Pinned by `defaultRunnerPresenceIsByteIdenticalToItsPreSliceThreeEncoding` |
| 3 | `SessionSummary.leaseGrantorIDs: [String]?` | `Sync/WireMessages.swift` | additive-optional (encoded only when non-empty) | none | The `standbyDeviceID` precedent. `WireMessageTests.withStatusReplacesOnlyTheStatus` pins the field count (40 → 41) |
| 4 | `LaneSubject.lease(leaseID:)` (`kind: "lease"`) | `Convergence/LaneMessages.swift` | **new value in an existing payload**, capability-gated | none | An older decoder throws on an unknown subject kind, but it never receives one: it is sent only to a host advertising both `canFollowLanes` and #1. The corpus's `laneFollow` representative stays `.session`. Round-trip vectors go in `LaneMessagesTests` |
| 5 | Lease channel DTOs (as built, §8.1): `WorkspaceLeaseInput`/`WorkspaceLeaseEvent` envelopes over `WorkspaceLeaseOffer`, `WorkspaceLeaseSpec`, `LeaseExecRequest`, `LeaseExecStdin`, `LeaseExecSignal`, `WorkspaceLeaseRelease`, `LeaseChannelAck`; `WorkspaceLeaseGrant` (with `WorkspaceLeaseHold`, the wire twin of the local lease), `WorkspaceLeaseRefused`, `LeaseExecOutputHeader`, `LeaseExecExit`, `LeaseHeartbeat`, `LeaseTraceBatch`, `WorkspaceLeaseEnd`. `LeaseStreamControl` waits for run leases (2b) | new `HydrangeaProtocol/Workspace/WorkspaceLeaseMessages.swift` | **namespace payloads** inside `viewInput`/`viewFrames`; not discriminators | none in `protocol-abi`; a **new own corpus** `hydrangea/fixtures/workspace-lease/v1/` | Same pattern as `trace/v1` and `runtime-checkpoint/v1`. Raw-string enums decode unknown values as themselves; `channelVersion` gates future shapes |
| 6 | The namespace prefix `org.hydrangea.` reserved for SDK views | node live-view routing | policy, no bytes | none | The node serves SDK namespaces before the host's `HydrangeaLiveViewDelegate` is asked, so the app never sees them |

**Nothing in the recommended set is a new message kind.** Every §11.4 step that a discriminator
forces disappears: the `MessageEnvelope` cases, `SyncClient.Event` arms, `ConnectionHandler`
dispatch, iOS handle-or-inert, and the exhaustive switches KG `ProtocolABIv2LaneException` lists.
iOS needs nothing: it never opens the namespace, and an unknown namespace already closes
`unsupported`.

### 2.3 If the owner prefers dedicated discriminators

| Option | New kinds | Corpus files added (v1 + v2, both trees) | Trade |
|---|---|---|---|
| **A (recommended)**: live-view namespace | 0 | 0 (plus the own `workspace-lease/v1` corpus) | Reuses tested flow control and resume. The lossless contract lives in the namespace rule, and lease traffic shares the mux's per-connection byte budget with panels |
| **B**: `ClientMsg.workspaceLease(WorkspaceLeaseCommand)` and `HostMsg.workspaceLeaseEvent(WorkspaceLeaseEvent)`, with exec output still on a live view | 2 | 2 tags × 2 files × 2 dialects × 2 trees = **8** (270 → 272 per tree) | The control plane is explicit in the ABI. Needs a reviewed exception and every §11.4 step |
| **C**: RUNNER §4.1's family (`envOpen`/`envExec`/`envAction`/`envRelease`, `envOpened`/`envOutput`/`envFrame`/`envClosed`) | 8 | **32** (270 → 278) | Re-implements flow control that live views already have. Not recommended |

### 2.4 Fixtures and tests

- **`protocol-abi`**: untouched. `ProtocolABIFixtureTests` and the convergence checker (root and
  `hydrangea/` corpora byte-identical) are the guard.
- **`hydrangea/fixtures/workspace-lease/v1/`**: one `.json` per DTO, minimal values. The
  regeneration variable is `HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1` (no brand stem in a gated
  test directory, the M1 precedent).
- **Separate round-trip vectors**: an offer with `adopt`; a grant with `emulated`; unknown refusal
  and end reasons; `LaneSubject.lease`; a presence card with `leasable`; a summary with
  `leaseGrantorIDs`.

---

## 3. Placement

### 3.1 When a borrower leases

Leasing is the **mid-turn** answer. Between turns, moving the session is preferred (RUNNER §4.1
"move the agent, not the bytes"). The borrower's remote provider is consulted only when the local
answer is no:
1. **unsupported here**: the adapter has no provider for the class (`noProvider`), or the host
   profile lists it under `unavailable` (no Apple silicon, no `/dev/kvm`, `linuxVM` exec-only on
   Linux hosts and computer use asked);
2. **full here**: local admission would queue with nothing evictable (the MacVMEngine admission hook
   MeshEnvironmentBalancing phase 2 named), or `classesShort` is non-empty for the class;
3. **wrong arch**: the spec asks for an architecture the local engine only emulates, and a native
   grantor exists.

Each spill writes a transcript note ("ran on Desk Mac's Linux VM: no free slot here"), per the
2026-10-03 decision.

### 3.2 Who grants: qualification, then rank

A pure `HydrangeaLeasePlacement.rank(spec:session:peers:)` in `HydrangeaNode/Leases/`, beside the
standby election, whose filters it reuses.

**Hard filters** (a grantor must pass all of them):
- `HydrangeaStandbyElection.misses` with `.cannotOwnSessions` dropped: a grantor need not run
  agents (a serve-only `hydrangead`). The rest stay: not the owner, a live direct path, not
  departing, on steady power (always on or AC), no known strain, holds the project, and holds the
  lane key (`decryptableProjectKeyGenerations`).
- `canServeWorkspaceLeases` and `canFollowLanes`.
- The class is in its `environmentProfile` with `leasable`, and has `freeSlots > 0`. A class with
  no fixed count needs `hostPressure` below high.
- A native architecture is in `spec.architectures`; an emulated one only when `allowsEmulation`.

**Rank**, in order:
1. already granting a lease on this `logicalName` for this session (a warm guest; the stickiness
   MeshEnvironmentBalancing gives held VM state);
2. native architecture over emulated;
3. lower path RTT (`HydrangeaPathQualifier.medianRTTMilliseconds`; unmeasured ranks last);
4. always on, before AC alone;
5. lower `MeshDispatchScorer.effectiveLoad` for the demanded class;
6. device ID.

The borrower offers to the top candidate and falls to the next on a refusal. The grantor's own
admission is authoritative, because presence may be up to the 2 s debounce stale.

### 3.3 Opt-in

| Side | Setting | Default | Home |
|---|---|---|---|
| Grantor | serve environments to the mesh, **per class** | **on** for the same account's paired devices (2026-10-03), off for any other trust tier | node configuration (`leaseServing: [WorkspaceClass]`), published as `leasable`; app Settings ▸ Hydrangea |
| Borrower | let this project's sessions use other devices' workspaces, **per project** | on | the project's settings, beside the standby opt-out; the host's policy closure |
| Both | the kill switch | — | an off-word on either side, read per decision |

Per device per class, not per project, is the grantor's granularity: the grantor's consent is about
its metal and its caps, which do not depend on the project. Per project is the borrower's: some
repositories must not be built on another machine.

### 3.4 Capacity and consent

- **Caps.** A leased-out guest counts against the grantor's local caps exactly like local work
  (`nucleic.macvm.maxConcurrent`, the container caps) and shows in its profile's `inUse`.
- **Local work comes first, but never evicts.** Local demand may revoke an **idle** lease (no exec
  running) with `capacityReclaimed`. A lease with a running exec is never revoked for capacity
  ("never evicting live work").
- **Approvals.** These are unchanged. A tool call surfaces on the owning session's approval
  pipeline before anything reaches the grantor, because the tool runs on the owner.

### 3.5 Failure modes

| Failure | Detected by | Outcome |
|---|---|---|
| Grantor dies or restarts | borrower: 15 s silence plus the relay presence probe; on resume, `grantorEpoch` differs | lease lost; `onLost`; in-flight execs fail `leaseLost`; un-applied write-back lost; the grantor's reaper tears down old-epoch guests on return |
| Borrower (owner) dies | grantor: 15 s without acks, then the takeover's `G+1` stamp | orphaned, then fenced at `G+1`; adoption within 120 s, else reaped |
| False-positive takeover (owner alive) | the returning owner sees `G+1` and self-tombstones | the grantor fenced the old lease at `G+1`, and the old owner's late frames are refused at both ends |
| Partition: direct path lost, relay alive | both | execs continue over the channel; the write-back fence waits; exit after 30 s with `writeBackPending`; the lease is orphaned only if the channel dies too |
| Grantor departing (B1) | `departing` on the grantor's card | `revoke(departing)` at the next exec boundary, never mid-exec unless the departure deadline forces it; the borrower re-places |
| Guest crashed or the engine restarted | the grantor's provider (`changes()`, generation bump) | `revoke(workspaceLost)` with `diagnoseExit` attached |
| Project key lost on the grantor | key custody | `revoke(projectKeyLost)`: the lane can no longer be opened |
| Write-back conflict | the owner's follower | the path is parked (B5 §10); the exit carries `parkedPaths` |

---

## 4. SDK/app split

| Home | Holds |
|---|---|
| `HydrangeaProtocol/Workspace/` (new dir) | the §2.2 DTOs, the namespace constant, `WorkspaceLeaseRefusal`/`WorkspaceLeaseEnd` raw-string reasons; plus the additive fields #1–#4 in their existing files |
| `HydrangeaWorkspaces/Lease/` | `MeshWorkspaceLease`, `WorkspaceLeaseSpec`, `LeaseWorktree`; `WorkspaceLeaseTable` (the pure §1.4 state machine on an injected clock: offer/grant/attach/orphan/fence/adopt/reap); `LeaseExecRing` (offset-addressed output ring with back-pressure); the two port protocols: **`WorkspaceLeaseServing`** (grantor side: resolve, acquire, exec, release a lease over local providers) and **`WorkspaceLeaseClient`** (borrower side: offer, exec, release, lease events), and `WorkspaceLeaseSpecResolver` (host port: portable spec → real `WorkspaceSpec` with the lane mounted at `guestPath`) |
| `HydrangeaNode/Leases/` (new dir; the node gains a `HydrangeaWorkspaces` dependency) | the grantor service: namespace routing ahead of the host's live-view delegate, the channel producer, the lease table on the node clock, reaper and grantor epoch, fence observation and revoke, lane follow as `.lease`, serving `LaneSubject.lease`, the trace ring. The borrower client `HydrangeaNode.workspaceLeases` (conforms to `WorkspaceLeaseClient`): channel per grantor over `PeerClient.openView`, the registry that answers `laneLeaseHolders` and feeds `leaseGrantorIDs`, loss detection, write-back follower and exec fence. `HydrangeaLeasePlacement`. A `Delegates.workspaceLeases: (any WorkspaceLeaseServing)?` slot and `Configuration.leaseServing` |
| `HydrangeaConvergence` | `LaneSubject.lease` handling in the publisher and replica (writer = grantor); origin tagging for echo suppression of applied write-back |
| `HydrangeaWorkspaceRuntime` | `MeshWorkspaceExecProvider: WorkspaceExecProvider` over a `WorkspaceLeaseClient` (borrower); `WorkspaceLeaseServer: WorkspaceLeaseServing` over the host's `WorkspaceExecAdapter.Providers` and a resolver (grantor); the adapter's `Providers.remote` fallback and `ownerGeneration(for:)` closure; `WorkspaceExecError.leaseLost`/`.writeBackPending` (additive cases, with the exhaustive-switch arms they need) |
| `HydrangeaTrace` / `HydrangeaNode/Trace` | `environment = lease(…)` attribution (additive), ingest of `LeaseTraceBatch` into the owner's producer |
| `HydrangeaWorkspacesLinux` (L2) / Darwin engines | nothing lease-specific: the grantor drives them through the same providers. Linux guest `guestPath` mounts (MeshEnvironmentBalancing obs 3427) land with the engine slice that first serves a leased Linux VM |
| **App (Nucleic)** | Settings ▸ Hydrangea ▸ "Serve environments to the mesh" per class, and the project opt-out; the transcript spill note; the VM Monitor and the Mesh Viewer showing leased-out guests and their borrower; the chat row's "running on X" from `leaseGrantorIDs`; the `WorkspaceLeaseSpecResolver` conformance (product images, guest contract, `NucleicWorkspaceProvisioner`); passing the lease server into `Delegates`; routing the platform tools' VM/container execs through the adapter so the fallback applies |

`hydrangead` (D1) links the same node and runtime pieces, so a Linux host serves leases with no
Nucleic process as soon as L2 gives it a guest class.

---

## 5. Slice checklist

Each slice validates on Linux in a scratch container (`--scratch-path hydrangea/.build/<dir>`) with
fake engines and the lane fake mesh. No slice needs a VM except P10. Gates on every slice:
- purity (`tools/hydrangea-purity`) unchanged;
- convergence (`python3 tools/hydrangea-convergence/check.py`) green with the corpora at 270/270;
- `ProtocolABIFixtureTests` unchanged.

| Slice | Scope (files; disjoint across slices) | Validation (Linux) | Size |
|---|---|---|---|
| **P1 — Wire vocabulary** (first; **built 2026-10-16**, §8.1) | `hydrangea/Sources/HydrangeaProtocol/Workspace/WorkspaceLeaseMessages.swift` (new); field-only edits: `WireCapabilities.canServeWorkspaceLeases` and `SessionSummary.leaseGrantorIDs` in `…/Sync/WireMessages.swift`, `EnvironmentClassCapacity.leasable` in `…/Sync/MeshCastChannels.swift`, the `.lease` case in `…/Convergence/LaneMessages.swift`; `hydrangea/fixtures/workspace-lease/v1/**` (new); `hydrangea/Tests/HydrangeaProtocolTests/WorkspaceLeaseMessagesTests.swift` (new); `LaneMessagesTests` (new vectors only); `WireMessageTests` (field count 41) | `HydrangeaProtocolTests` green; the new corpus pinned; every existing vector byte-identical (presence default, summary, welcome); purity 0 new | S |
| **P2 — Lease model** (**built 2026-10-16**, §8.2; files as built there) | `hydrangea/Sources/HydrangeaWorkspaces/Lease/{MeshWorkspaceLease,WorkspaceLeaseSpec,WorkspaceLeaseTable,LeaseExecRing,WorkspaceLeasePorts}.swift` (new); `hydrangea/Tests/HydrangeaWorkspacesTests/WorkspaceLeaseTableTests.swift` (new). Needs P1's DTOs | the state machine on a virtual clock: idempotent offer, fence revoke, orphan → resume, orphan → reap, adopt at `G+1`, epoch mismatch; the ring's back-pressure and replace-from-offset | M |
| **P3 — Grantor service** (**built 2026-10-16**, §8.5; the directory is `HydrangeaNode/Lease/`, and the node's borrower client landed with it) | `hydrangea/Sources/HydrangeaNode/Leases/{HydrangeaLeaseGrantor,HydrangeaLeaseChannelProducer}.swift` (new); node wiring: the `Delegates.workspaceLeases` slot and `Configuration.leaseServing` in `HydrangeaNodeConfiguration.swift`, namespace routing in `Server/HydrangeaServerBridgeAdapter.swift`, the capability overlay; `hydrangea/Package.swift` (the node → `HydrangeaWorkspaces` edge only) | a `FakeLeaseServing` over the fake mesh: grant/refuse/exec/exit/heartbeat; a forced mux overflow loses no byte; a newer stamp revokes and kills | M |
| **P4 — Borrower client** (**built 2026-10-17**, §8.7; the client itself shipped in P3 as `HydrangeaLeaseBorrower`; P4 is its wiring, §8.6) | `hydrangea/Sources/HydrangeaNode/Leases/{HydrangeaLeaseClient,HydrangeaLeaseRegistry}.swift` (new); the `laneLeaseHolders` answer and the `leaseGrantorIDs` stamp source (node side only) | two nodes in-process: open, offer, exec round trip, reconnect with resume, grantor silence → lost, epoch change → lost | M |
| **P5 — Lanes both ways** (**built 2026-10-18**, §8.9; it needed no `HydrangeaConvergence` change: the publisher and replica already served any subject, and the existing apply-echo suppression covers both directions) | `HydrangeaNode/Convergence/HydrangeaNodeLanes.swift` (the `.lease(id)` serve arm, the grantor's `.lease` follow and the owner's write-back follow), `HydrangeaNode/Lease/HydrangeaLeaseLanePort.swift` (new) | lane fake mesh: the forward exec barrier, the write-back fence before exit, no echo, grantor restart mid write-back; conflict parking and the relay-only path → `writeBackPending` stay open (§8.9) | L |
| **P6 — Runtime providers (built 2026-10-18, §8.11)** | `HydrangeaWorkspaceRuntime/{MeshWorkspaceExecProvider,WorkspaceLeaseServer}.swift`; `WorkspaceExecAdapter` remote routing; `WorkspaceExecCompletionNote` and Runtime completion wrapper; node checkout/client/capture seams; app note rendering | remote fallback on no provider/capacity; grant ID and owner generation; exact cursor; fake provider sees guest mount; checkout absence refuses; held-exit note on relay/LAN and no note after fence lands; revoke and idempotent release | M |
| **P7 — Placement (built 2026-10-18, §8.11)** | `HydrangeaNode/Lease/HydrangeaLeasePlacement.swift`; host presence/policy composition remains P10 | literal scoring table and permutations; capability/policy/capacity/direct-path filters; refusal → next candidate | S |
| **P8 — Fence, adoption, trace** | `HydrangeaNode/Leases/HydrangeaLeaseAdoption.swift` (new); `HydrangeaNode/Trace` (ingest `LeaseTraceBatch`, `environment = lease`); `HydrangeaStandbyElection.swift` (the one preference, decision 7) | owner death → `G+1` adopts the warm guest, the checkout resets to the promoted tree, the trace ring reaches B7 and the redo reads evidence; false positive → old frames refused | M |
| **P9 — Drills** (**built 2026-10-20**, §8.15; four scenarios, not the five first listed: the exec round trip, overflow and fence drills are the P3/P5/P8 mesh tests) | `Tests/HydrangeaNodeTests/Drills/Scenarios/{lease-grantor-power-loss,lease-relay-only-write-back-pending,lease-owner-restart-held-exit,lease-partition-during-parking}.json`, `HydrangeaLeaseDrillRunner`, `HydrangeaLeaseDrillTests`; the causal stamp and fenced-lease adoption | on virtual time over the lane fake mesh: a dead grantor fails at most the in-flight exec, a held exit reports `writeBackPending` after 30 s, a restarted owner's old lease is released, a collision across a partition parks and the exit names it | M |
| **P10 — App** (Darwin, owner; **borrower composition built 2026-10-20**, §8.15, Darwin not run; Settings, the grantor's resolver and the Mesh Viewer rows remain) | the platform tools' leased exec hook, `NucleicLeasedWorkspaces`, the node's `leaseGrantorCandidates`, the parked-edit provenance rows, the completion note | Darwin CI: root `--build-tests`, `nucleic-local`; owner: two Macs, one leases the other's Linux VM, then a Linux `hydrangead` leases a Mac's container | M |
| **P11 — Run leases** (2b; decision 2; after D1) | **Built 2026-10-21 (§8.21):** optional run payload on exec; framed event/endpoint/approval tunnel over the existing byte streams; backend-host factory and owner entry | fake mesh backend, tools, approvals, ordered reconnect, restart/B7, write-back; Unix listener probe; Linux validation below | M |
| *Phase 3 (a later item)* | the mesh file service plus the FUSE→virtiofs live mount (only what lanes do not cover, e.g. gitignored state); remote screen control over the existing `vm-screen` view | — | XL |

**Order.** P1 ∥ P2 → (P3 ∥ P4 ∥ P7) → P5 → P6 → P8 → P9 → P10; P11 after D1. P3 and P4 share no
file. P3 owns every node wiring file, and P4 adds only new files plus the delegate answer.

---

## 6. Owner decisions

**Decided 2026-10-16** by the owner: 1 and 2. The rest take their recommendations as written (the
same day's instruction: adopt a recommendation unless it changes bytes); none of them changes a
protocol-abi byte, and decision 8's field is P1's additive-optional `leaseGrantorIDs`.

| # | Decision | Recommendation |
|---|---|---|
| 1 | **Carriage**: live-view namespace (0 new kinds), two new discriminators (8 corpus files), or RUNNER's `env*` family (32) | **DECIDED 2026-10-16: the live-view namespace** `org.hydrangea.workspace.lease`, with its own corpus (`fixtures/workspace-lease/v1`) and no new protocol-abi message kinds (corpora stay 270 per tree). The lossless contract is pinned by the P2 loopback tests now and the P9 drills later |
| 2 | **Lease kinds in phase 2** | **DECIDED 2026-10-16: phase 2 is command-only** (exec leases). Run leases (the agent CLI in a remote workspace, the endpoint tunnel, agent home and credentials proxy) stay P11, after D1, and only if a session move does not already cover the need |
| 3 | **Write-back** | **A reverse lane (`LaneSubject.lease`) with an exec-end fence.** Gitignored state stays in the leased workspace; conflicts park. Not a snapshot copy at exit, and not waiting for phase 3's mount |
| 4 | **Opt-in** | Serving per device per class, **on** for the same account's paired devices (re-confirming 2026-10-03 under the SDK); borrowing per project, on; automatic spill-over with a transcript note |
| 5 | **Grantor qualification** | B6's hard filters minus "can own sessions", plus class, free slot and native arch; **steady power is a hard filter** (a laptop on battery never grants) |
| 6 | **Owner death** | **Adoption**: the fenced lease's guest stays warm 120 s for the new owner at `G+1`, reset to the promoted checkpoint through the lane. The alternative ends the lease with the session |
| 7 | **Standby election** | Add one preference: a peer granting a live lease for the session, after failure domain and before RTT |
| 8 | **`SessionSummary.leaseGrantorIDs`** | Add it (additive-optional), as `standbyDeviceID` was added |
| 9 | **Node dependency** | `HydrangeaNode` depends on `HydrangeaWorkspaces` (pure), so the node uses `WorkspaceLease` rather than a twin |
| 10 | **`host` class** | Not leasable |
| 11 | **Namespace prefix** | Reserve `org.hydrangea.` for SDK live views; the app's delegate never sees them |
| 12 | **Capacity revocation** | Local demand may revoke **idle** leases with notice; never one with an exec running |
| 13 | **Timers** | heartbeat 5 s; orphan after 15 s; grace 120 s; borrower loss after 15 s confirmed by the relay probe; exec barrier 5 s; write-back wait 30 s |
| 14 | **P11 run leases** | **DECIDED 2026-10-21: build after D1** — run the agent CLI in a remote workspace through the endpoint tunnel, with agent home and credentials proxy |

## 7. Risks and open points

- **Live views were designed for ephemeral panels.** Leaning on them for a lossless stream makes
  the producer's discipline (never let the mux queue; replace from the acked offset) load-bearing.
  Mitigations: the overflow drill (P9), and the 8 MiB ring back-pressuring the child.
- **Lease traffic shares the mux's per-connection byte budget with panels** (8 MB/s direct). A big
  build log while the VM Monitor streams can slow both. Measure it in P10; a per-namespace share is
  a mux change if needed.
- **No credentials inside an exec-leased guest** (no control socket, so no git/gh shims): `git
  push` or a private package fetch fails there. Agents normally push from the owner; run leases
  (P11) or a credential-mesh delegation fix it later.
- **Gitignored state does not round-trip.** A tool that writes generated sources into a gitignored
  path the owner then reads will not see them. This is documented in the tool result's `leased`
  note.
- **The grantor runs the guest with the owner's code on its own metal.** The trust tier is that of
  dispatching to that member (RUNNER §10), and the gate is computed by the grantor from the
  replicated lock ledger, so a grantor that lags the ledger enforces stale locks for up to one
  ledger round.
- **Two-sided lanes on one session** (the forward `.lease` follow and the reverse `LaneSubject.lease`)
  are new for `HydrangeaConvergence`. P5 is the largest slice for that reason.
- **Darwin is unverified for every SDK slice** until the owner's VM or CI legs run. Only P10 needs
  it by construction.
- *Open:* whether a lane checkout placed under the grantor's lease root can share objects with the
  grantor's own clone when the grantor also holds a standby lane of the same session (two worktrees
  of one branch are fine in detached mode, but this is unverified); the Linux guest `guestPath`
  mount for leased Linux VMs on Macs (MeshEnvironmentBalancing obs 3427); Windows grantors wait for
  N1 (wslc behind the SDK).

---

## 8. As built: P1 and P2 (2026-10-16, uncommitted)

Linux only, in a scratch container. HydrangeaProtocolTests 571 (557 + 14), HydrangeaWorkspacesTests
133 (38 new), and the node lane suites (61) are green; `protocol-abi` is byte-identical between the
trees (541/541, 270 per dialect directory); convergence 549 PASS / 0 DRIFT, with no checker mapping
needed (the new file is not twinned); the purity scan finds nothing in any file these slices touch.
Darwin was not run.

### 8.1 P1: the wire

Additive-optional fields, each encoded only when it differs from its default, so every existing
vector stays byte-identical:

| Field | Where | Pin |
|---|---|---|
| `WireCapabilities.canServeWorkspaceLeases` | `Sync/WireMessages.swift` | `WireMessageTests.canServeWorkspaceLeasesIsOmittedUntilSet`; the Welcome vectors unchanged |
| `SessionSummary.leaseGrantorIDs: [String]?` (an empty list is stored and encoded as nil; `withStatus` carries it) | `Sync/WireMessages.swift` | the field-count pin in `withStatusReplacesOnlyTheStatus` moved **40 → 41** deliberately; `leaseGrantorIDsAreEncodedOnlyWhenNonEmpty` |
| `EnvironmentClassCapacity.leasable` | `Sync/MeshCastChannels.swift` | `WorkspaceLeaseMessagesTests.leasableIsEncodedOnlyWhenTrue`; `defaultRunnerPresenceIsByteIdenticalToItsPreSliceThreeEncoding` unchanged |
| `LaneSubject.lease(leaseID:)` (`{"kind":"lease","leaseID":…}`) | `Convergence/LaneMessages.swift` | `LaneMessagesTests.theLeaseSubjectRoundTripsInEveryMessage` (follow, frame, ack, both dialects, JSON and CBOR) and `aLeaseSubjectWithoutItsIDIsRefused`; the corpus representatives stay `.session` |

The node's three exhaustive switches over `LaneSubject` (`HydrangeaNodeLanes.resolve`, `open`,
`describe`) gained inert `.lease` arms: refused `notDesignated` and not followed until P5.

The channel (`HydrangeaProtocol/Workspace/WorkspaceLeaseMessages.swift`):
- `WorkspaceLeaseChannel`: the namespace, `currentVersion = 1`, scope floor `control`; the open's
  params are `WorkspaceLeaseChannelParams{channelVersion}`.
- Two envelopes, flattened with a `type` key beside the payload's keys, each keeping an unknown
  `type` verbatim (`.unknown(type:raw:)`), with `body()`/`init(body:)` for the live-view `JSONValue`:
  - `WorkspaceLeaseInput` (borrower → grantor): `offer`, `exec`, `stdin` (bytes in `blob`),
    `signal`, `release`, `ack`.
  - `WorkspaceLeaseEvent` (grantor → borrower): `grant`, `refuse`, `output` (bytes in `blob`; the
    only `append`-mode event, via `frameMode`), `exit`, `heartbeat`, `trace`, `revoke`.
- The portable request `WorkspaceLeaseSpec` names its class as a raw string (HydrangeaProtocol
  cannot see `WorkspaceClass`); `WorkspaceLeaseHold` is the local lease's wire twin with exactly its
  `Codable` keys (a P2 test pins the two encodings equal).
- Raw-string vocabularies: `WorkspaceLeaseRefusal` (capacity, fenced, servingDisabled,
  unsupportedClass, unsupportedArchitecture, projectNotHeld, noDirectPath, departing,
  adoptionExpired, workspaceFailed, duplicateLease), `WorkspaceLeaseEndReason` (fenced, departing,
  servingDisabled, projectKeyLost, capacityReclaimed, orphaned, workspaceLost, grantorRestarted,
  released), `LeaseExecStream` (stdout, stderr).
- The corpus `fixtures/workspace-lease/v1`: 14 vectors (`channel-params`, six `input-*`, seven
  `event-*`, mostly every field set) and a README. `WorkspaceLeaseMessagesTests` pins the bytes and
  the file set, regenerating only under `HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1`, and also
  checks default omission, unknown reasons and types, and each payload through a `JSONValue` body
  over CBOR inside `LiveViewInput`/`LiveViewFrame`.

### 8.2 P2: the lease model (`HydrangeaWorkspaces/Lease/`)

| File | What |
|---|---|
| `MeshWorkspaceLease.swift` | `MeshWorkspaceLease` (`local` + grantor, borrower, epoch, arch, emulated, guest worktree path; `init(grant:)`/`grant`); `WorkspaceLease.hold`/`init(hold:)`; typed `WorkspaceLeaseSpec` helpers (`requestedClass`, `isLeasable`, `workspaceUser`); `WorkspaceClass.isLeasable` (never `host`); `WorkspaceLeaseConfiguration` with the decision-13 timers: heartbeat 5 s, orphan 15 s, orphan grace 120 s, adoption grace 120 s, grantor silence 15 s, exec barrier 5 s, write-back wait 30 s, ring 8 MiB |
| `WorkspaceLeaseGrantorTable.swift` | the grantor's pure state machine: `admit` (idempotent re-offer → `regrant`; id reuse → `duplicateLease`; `host` → `unsupportedClass`; a stale generation → `fenced`; a newer one fences older leases in the same step; `adopt` within the grace), `record`, `observeOwnerGeneration` (kills running commands, keeps the guest warm), `heard`/`resume(epoch:)`, `admitExec` with the lane barrier and `laneApplied`, `execFinished`, `release`, `revoke` (`capacityReclaimed` only when idle, `departing` at the exec boundary), `tick` (orphan, reap, adoption expiry, heartbeats, barrier timeouts), `nextDeadline`, `staleLeases(currentEpoch:)` for the reaper, tombstones for ended leases |
| `WorkspaceLeaseBorrowerTable.swift` | the borrower's: `offered`, `receive` (grant, refuse → next candidate, revoke → lost with in-flight commands, heartbeat epoch change → `grantorRestarted`, a lease missing from a heartbeat → `forgotten`, trace accepted only at the lease's generation), `channelEpoch`, silence → `suspect` once → `confirmLost` (`grantorUnreachable`), the write-back fence (`writeBackApplied`; after 30 s the exit is delivered `writeBackPending`), `grantorIDs(for:)` (the `leaseGrantorIDs` stamp source), `release` |
| `LeaseExecRing.swift` | `LeaseExecRing` (both streams under one budget; a short `append` is the back-pressure signal; `nextChunk` on credit; `acknowledge`; `rewind` marks re-sends), `LeaseOutputAssembler` (borrower: dedupe by offset, refuse a gap, report positions), `LeaseOutputPump` (one channel's rings, the replace-first resync rule) |
| `WorkspaceLeasePorts.swift` | `WorkspaceLeaseSpecResolver`, `WorkspaceLeaseServing` (grantor, implemented in P6), `WorkspaceLeaseClient` (borrower, P4), `WorkspaceLeaseResolution`, `WorkspaceLeaseRefusalError`, `WorkspaceLeaseLoss` (in the borrower table file) |
| `WorkspaceLeaseLoopback.swift` | the fake transport: one view with the mux's rules (window, append cap → resync, appends dropped until a `replace`, a queued `replace` drops queued non-events, events never dropped), inputs, `forceOverflow`, `reopen(epoch:)` |

Tests in `Tests/HydrangeaWorkspacesTests/Lease/`: idempotent offer, fence revoke, adoption at G+1
and its expiry, orphan → resume, orphan → reap, epoch mismatch and the reaper, the exec barrier,
capacity and departure, release tombstones, heartbeat cadence; the borrower's grant, refusal,
revoke, restart, forgotten, silence, write-back fence and trace filter; the ring's back-pressure,
interleaving, re-send and the assembler; and over the loopback, two commands with forced overflows
delivered byte-exact with no duplicates, a full ring stalling the producer until acknowledged, and a
reopened epoch losing the leases.

### 8.3 Corrections to the design above

- **The borrower acknowledges explicitly.** §1.4 and §2.1 had the borrower's credit acks as the
  grantor's liveness and the source of the acked offset. A `SyncLiveViewProducer` never sees the
  mux's acks (only `emit`, `isCongested`, `waitForCredit`, `resync`). So the borrower sends
  `ack{outputs}` inputs: positions free the grantor's rings and anchor a resync's re-send, and an
  empty ack every heartbeat interval is the borrower's keepalive.
- **The lease id is the borrower's, not the provider's.** A local provider mints its own
  `WorkspaceLease.id`. `record` keeps the provider's hold (`Entry.localHold`, used for exec and
  release) and grants the same hold re-identified under the offer's `leaseID`, so the id still names
  the lease on both hosts and `PreparedWorkspace.leaseID` needs no new field. P6's
  `WorkspaceLeaseServer` must exec and release through `localHold`, never through the granted id.
- The lifecycle's separate `attached` state is folded into `active`: attachment is the lane follow
  (P5), which the table does not see.

### 8.4 What P3 needs

- The node → `HydrangeaWorkspaces` package edge (decision 9).
- Namespace routing ahead of the host's live-view delegate (`org.hydrangea.` prefix, decision 11),
  scope floor `WorkspaceLeaseChannel.scopeFloor`, and the capability overlay: the bridge adapter
  rebuilds `WireCapabilities` field by field (`HydrangeaServerBridgeAdapter.swift`, beside
  `canFollowLanes: lanesServed`), so it must pass `canServeWorkspaceLeases` and force
  `canServeLiveViews` with it.
- A channel producer that owns one `WorkspaceLeaseGrantorTable` and one `LeaseOutputPump` per
  channel, emits `pump.nextFrame()` only while `!sink.isCongested`, calls `pump.resync()` from
  `SyncLiveViewProducer.resync()`, applies `ack` inputs, calls `heard` on every input, runs `tick` at
  `nextDeadline` on the node clock, uses the grantor epoch as the frame epoch, and reads command
  pipes only while `pump.canRead`.
- A `FakeLeaseServing: WorkspaceLeaseServing` for its tests; `Delegates.workspaceLeases` and
  `Configuration.leaseServing`.

### 8.5 As built: P3 (2026-10-16, uncommitted)

Linux only, in a scratch container, on a container-local copy of HEAD's `hydrangea/` plus this
slice's files (a sibling's in-flight `HydrangeaMesh/NIOLANTransport.swift` did not build in the shared
tree). No new wire kind; every corpus byte-identical.

**The package edge.** `HydrangeaNode` depends on `HydrangeaWorkspaces` (decision 9). That target is
Foundation + `HydrangeaProtocol`, so the node gains no platform dependency.

**The routing rule** (`HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift`, reached from three
lines at the top of `HydrangeaServerBridgeAdapter.openLiveView`):
- a namespace under `org.hydrangea.` is the node's: it is decided before the host's
  `HydrangeaLiveViewDelegate` or the host bridge is asked, so the app never sees one and an app
  namespace cannot shadow an SDK one;
- control scope is the floor for every SDK view (`.forbidden` below it), and a namespace may only
  raise it;
- `org.hydrangea.workspace.lease` opens the lease channel; any other SDK namespace, or a node that
  serves no leases, is `.unsupported`;
- anything else falls through to the host exactly as before.

**The capability gating.** `Configuration.leaseServing: Set<WorkspaceClass>` (default empty, omitted
when encoded while empty, an unknown class dropped on decode; `host` never counts) plus
`Delegates.workspaceLeases: (any WorkspaceLeaseServing)?`. The node serves leases only with both.
The bridge adapter's capability overlay then forces `canServeWorkspaceLeases` from the node (like
`canFollowLanes`; false keeps the key off the Welcome) and forces `canServeLiveViews` on with it,
since the lease channel is a live view and the app usually injects itself as the host bridge.

**The grantor service** (`HydrangeaNode/Lease/HydrangeaLeaseGrantor.swift`, an actor; the producer
`HydrangeaLeaseChannelProducer.swift` holds no state). It differs from §8.4 in one point, on purpose:
- **One `WorkspaceLeaseGrantorTable` per node, one `LeaseOutputPump` per borrower**, not per channel.
  The fence view, tombstones and orphaned leases must outlive a borrower's connection, since a
  borrower that re-opens within the orphan grace keeps its leases and its commands' unacknowledged
  output. A re-opened view replaces the previous one (whose late `cancel` detaches nothing), rewinds
  every ring with `pump.resync()` and leads with a heartbeat, so the borrower learns the epoch first.
- Output is emitted only while `!sink.isCongested`; the drain task awaits `waitForCredit()` and
  flushes again. Events are emitted regardless of credit (the mux never drops them), except an
  `exit`, which waits until its command's ring holds nothing unsent.
- `resync()` from the mux calls `pump.resync()`; the next output frame is the `replace`.
- Every input calls `heard`; `ack` inputs free the rings, wake readers waiting for room, and retire
  a ring once its exit went out and it is drained.
- `tick` runs at `nextDeadline` on the node clock (`serverDependencies.clock`, so drills run it on
  virtual time): held commands past the barrier start, orphans past the grace are revoked and their
  holds released, fenced leases past adoption are reaped, and heartbeats go to attached borrowers.
- The frame epoch is the grantor epoch (a fresh id per service instance, i.e. per node start).
- A command's pipes are read only while `pump.canRead`: each line is appended to the ring, and a
  short append parks the reader until an ack frees room.
- Commands exec and release through the provider's own hold (`Entry.localHold`), with
  `WorkspaceExecAttribution(sessionID: owner)`; stdin and signals that arrive before the handle
  exists are queued; stdin is deduplicated by offset.
- An admitted offer is refused `servingDisabled` unless its class is in `leaseServing` and in the
  serving port's `leasableClasses`; a re-sent offer while the first is still acquiring is answered by
  that grant. `observeOwnerGeneration`, `revoke` and `laneApplied(through:session:)` are the entry
  points P8, P7 and P5 call.

**The node client** (`HydrangeaNode/Lease/HydrangeaLeaseBorrower.swift`, an actor conforming to
`WorkspaceLeaseClient`; `HydrangeaNode.workspaceLeaseBorrower()` builds it over the committed
client's `openLiveView`). One view per grantor; every frame renews the grantor and feeds
`channelEpoch`; output is reassembled per command by offset and acknowledged; an empty `ack` every
heartbeat interval is the keepalive; a command's exit completes its handle only once both streams
reached the exit's lengths; a silent grantor is suspected and probed through a host-supplied probe;
a closed view re-opens with `resume` while any lease is held. `HydrangeaLeaseGrantorStamps` is the
`SessionSummary.leaseGrantorIDs` source, read without awaiting through
`HydrangeaNode.leaseGrantorIDs(for:)`.

**Corrections found.**
- **Frame size against the real mux.** `isCongested` counts frames only against the credit window,
  so up to a window (at most 8) of appends queue in the mux between its 50/200 ms flush ticks, and
  the mux discards them all past its per-view append cap (256 KiB local, 64 KiB relayed). P2's
  256 KiB default frame overflows on its own, and since an overflow also drops the queued `replace`,
  every resync re-overflows: a livelock with no progress (the P2 loopback's 1 MiB cap hid it). The
  channel now sizes frames to the path, `cap / (8 + 2)` (26 KiB local, 6.5 KiB relayed), through an
  additive `LeaseOutputPump.nextFrame(maxBytes:)`.
- **`ProcessHandle` is line-oriented.** The grantor appends a newline to every line it reads, so
  output without a trailing newline gains one; stdin is written a line at a time, an unterminated
  tail at EOF. Byte-exact output needs a byte-stream port, which is P6's to add to
  `WorkspaceLeaseServing.exec`.
- **Streams before the exit.** The grantor waits for both streams to end before `wait()`. A
  container handle whose streams outlive the process would hold the exit; P6 should
  `forceCloseStreams()` a grace after `wait()` returns.
- **Swift exclusivity.** Reading `borrowers` inside its own optional-chained assignment traps at
  run time (`borrowers[b]?.x = borrowers[b]?.x.filter …`); compute first, then mutate.

**Tests** (Linux, `HydrangeaNodeTests/Lease/` on the fake mesh: a grantor `HydrangeaNode` behind
its real `HydrangeaServerBridgeAdapter` and `SyncHost`, a borrower `SyncClient` over an in-memory
Noise + CBOR pipe, the real `LiveViewMux` between them, `FakeLeaseServing`, and a virtual node
clock):
- an exec round trip: the grant carries the borrower's lease id while the provider minted its own,
  the command runs in the provider's hold, stdin and EOF arrive, stdout and stderr and the exit code
  come back, the final ack drains the ring, release frees the hold, and the stamps follow;
- 2,000 lines (about 1.4 MB) with five forced resyncs mid-stream: every line exactly once;
- a newer owner generation revokes `fenced`, kills the running command (SIGKILL), fails the handle,
  clears the stamps, keeps the guest warm (nothing released), and refuses the old owner's next offer;
- refusals: `host` → `unsupportedClass`, an unserved class → `servingDisabled`, the provider's own
  `capacity`; a re-sent offer gets the same grant;
- routing: a view-scope peer is `.forbidden`, an unknown SDK namespace is `.unsupported`, and the
  host delegate sees only the app's namespace;
- leasing forces live views on with no host live-view delegate;
- virtual time: keepalive acks hold a lease active through six heartbeat intervals; a silent
  borrower is orphaned at 15 s and reaped (hold released) 120 s later; a silent grantor is suspected
  at 15 s, probed once, and lost `grantorUnreachable`;
- the capability (`Server/HydrangeaLeaseCapabilityTests`): on only with a served class and a delegate;
  `host` alone, no class or no delegate advertise neither bit; the Welcome key stays off while false;
- the configuration's encoding, the stamps, and the frame-size invariant; in
  `HydrangeaWorkspacesTests/Lease`, `nextFrame(maxBytes:)` only ever lowers the frame.

Gates: the node lease suites 15 (stable over three runs), HydrangeaWorkspacesTests 134,
HydrangeaNodeTests 741 of 742 (the one failure, `HydrangeaPersistenceStartupGateTests`, reads the
root app tree the hydrangea-only copy lacks), the protocol suites incl. `ProtocolABIFixtureTests`
and `WorkspaceLeaseMessagesTests` 120; convergence 549 PASS / 0 DRIFT; purity 180 hits, 8
unclassified, all pre-existing in `HydrangeaProtocol`. Darwin was not run.

### 8.6 What P4 needs

- **The probe.** Wire `HydrangeaLeaseBorrower`'s probe to B4's relay presence probe
  (`HydrangeaRelayPresenceProbe`); until then the node's default probe answers "gone", so 15 s of
  grantor silence loses the lease.
- **The stamps on summaries.** The host stamps `SessionSummary.leaseGrantorIDs` from
  `HydrangeaNode.leaseGrantorIDs(for:)`; it needs a change callback (as `standbyAssignmentsChanged`
  does) to republish a summary when `HydrangeaLeaseGrantorStamps.replace` reports a change.
- **`laneLeaseHolders`.** The owner's answer should include the devices the stamps name, so a
  grantor's `.lease` follow is authorized (P5 consumes it).
- **Reconnect and restart on the wire.** Tests for a dropped connection re-opened with `resume`
  (the leases continue; the rings re-send from the acknowledged offsets), and for a grantor restart
  (a new epoch on the first frame loses every lease, `grantorRestarted`).
- **Ack coalescing.** The client sends an `ack` per frame that delivered new bytes; batching to the
  frame batch would halve input traffic on a busy command.
- **A caller.** Nothing builds the borrower yet in production; P6's `MeshWorkspaceExecProvider` takes
  `HydrangeaNode.workspaceLeaseBorrower()` as its `WorkspaceLeaseClient`.

(All but the caller are built: §8.7.)

### 8.7 As built: P4 (2026-10-17, committed in 05992e114)

Linux only, in scratch containers. No new wire kind; every corpus byte-identical (protocol-abi
541/541). The wiring only; the production caller is still P6's.

**The probe.** `HydrangeaLeaseBorrower` takes a probe returning B4's
`HydrangeaRelayPresenceProbeResult` (default: unreachable). The node supplies
`HydrangeaNode.leaseGrantorPresence(_:)`, which asks the resuscitation monitor through the new
additive `HydrangeaResuscitationMonitor.relayPresence(of:)`, the very probe its second-path
confirmation uses (the app's `confirmOwnerGone`). `WorkspaceLeaseBorrowerTable` now keeps a
suspicion per grantor: 15 s of silence suspects it and asks; only `hostAbsent` calls `confirmLost`.
`hostPresent` or `unreachable` leaves the lease held and suspected, asked again every silence window
(15 s), until the new `WorkspaceLeaseConfiguration.grantorSuspectGrace` (120 s, matching the
grantor's `orphanAfter + orphanGrace`) gives the grantor's leases and unanswered offers up as
`grantorUnreachable`. Any frame clears the suspicion; a probe that answers `hostAbsent` after a
frame arrived while it was out is ignored. Offers pending on a given-up grantor now fail their
waiters (they used to hang). A node with no resuscitation monitor (automatic failover is opt-in)
cannot ask, so its silent-grantor loss comes only at the grace; see §8.8.

**The re-stamp path.** `HydrangeaLeaseGrantorStamps.onChange` fires after `replace` with the sessions
whose grantors changed (granted, released, lost, grantor restart, node stop). The node installs it in
`workspaceLeaseBorrower()` and `startWorkspaceLeases()`; it calls
`delegates.convergence.standbyAssignmentsChanged(_:)`, the delegate the standby election already
uses, and **that is the one delivery path (P5 adds no second)**. The app's implementation already
broadcasts a session facet change; `wireSummary` now passes
`leaseGrantorIDs: publishedLeaseGrantorIDs(for:)` (new in `AppStore+HydrangeaNode.swift`; nil when
the chat borrows nothing, so every summary today is byte-identical).
`HydrangeaNode.leaseGrantorIDs(for:)` is now `public`.

**The lane role.** `HydrangeaNodeLanesEnvironment.leaseGrantorIDs` (defaulted `{ _ in [] }`, set to
the node's stamps in `makeLanesEnvironment`) feeds the `.lease` arm of lane resolution: a follow with
`role: .lease` is authorized for a device the stamps name for that session, else for the host's
`laneLeaseHolders`. The stamp opens `.lease` only (not `.standby`/`.follower`), only for its own
session, and closes when the lease ends. Serving `LaneSubject.lease(leaseID)` is still P5's.

**Ack batching.** `ackBatchInterval` (50 ms) and `ackBatchBytes` (64 KiB) in
`WorkspaceLeaseConfiguration`: the first owed byte arms a timer on the node clock, which flushes one
`ack` with every command's position; owed bytes reaching 64 KiB flush at once; a command's completion
still acks at once; the empty 5 s keepalive is unchanged; interval 0 restores the per-frame ack.
Measured: a 500,500-byte burst arrived in 22 to 23 frames and was acknowledged by 5 to 6 acks
(about 4x fewer than one per frame); three small lines took no ack until the 50 ms elapsed, then one.

**Seams added for P5/P8.** `HydrangeaLeaseGrantor.setWriteBackCursor(_:)`: when set, each `exit`
carries `writeBackOpSeq` from it (nil today, so no exit waits).
`HydrangeaLeaseBorrower.writeBackApplied(leaseID:through:)` releases exits held for that op. Both
are exercised by the wire tests.

**Tests** (Linux; `HydrangeaNodeTests/Lease/` on the fake mesh, `HydrangeaWorkspacesTests/Lease/`):
- probe: present, then unreachable, then absent loses the lease on the third ask; with no answer the
  grace ends it unasked, and a pending offer fails; the monitor exposes its probe; a node without one
  cannot ask;
- re-stamp: grant, release and fence each republish the session through the convergence delegate;
  the stamps tell their handler only what changed;
- batching: the numbers above, plus interval 0;
- reconnect with resume (a second connection of the same paired device, in IK reconnect mode): the
  view re-opens with the grantor epoch as `resume`; 100 lines (50 before the drop, 50 written while
  it was down) arrive once each in order; stdin continues byte-exact; the same lease stays active
  (one acquire, no release); an exit carrying `writeBackOpSeq 5` is held until
  `writeBackApplied(4)` then `(5)` completes it with its exit code;
- grantor restart (service stopped, connection dropped, a new grantor boots): the re-opened view's
  epoch differs, the lease is lost `grantorRestarted`, the 30 delivered lines stay exactly once, the
  exit held for the write-back is never delivered (`wait()` is -1), the old process released its
  guest, and a new offer is granted under the new epoch with output from offset 0;
- lanes: a stamped grantor is served `.lease`, nobody else and no other role; the host's holders
  still count; clearing the stamps or stamping another session refuses again;
- table: suspicion, re-ask cadence, grace, hearing clears it, the knobs and their clamps.

Gates: HydrangeaWorkspacesTests, HydrangeaNodeTests and HydrangeaProtocolTests 1478 tests in 173
suites, all green (the lease suites 27 tests, stable over three runs); convergence 549 PASS / 0
DRIFT; purity 180 hits, 8 unclassified, unchanged; the root `NucleicCore` builds on Linux
(swift:6.3-noble) from a HEAD snapshot with only these hunks laid over it. The shared tree's plugin
test targets did not compile (a sibling in flight), so the suites ran from a container-local copy
without them. Darwin not run.

### 8.8 What P5 needs (all built: §8.9)

- Serve `LaneSubject.lease(leaseID)` on the grantor side and the grantor's `.lease` follow of the
  session lane (the authorization is in place); call `HydrangeaLeaseGrantor.laneApplied(through:session:)`
  from the lane follower and `setWriteBackCursor` from the reverse lane's publisher.
- Feed `HydrangeaLeaseBorrower.writeBackApplied(leaseID:through:)` from the owner's applied
  reverse-lane cursor; after `writeBackWait` (30 s) the table already reports the exit
  `writeBackPending`.
- Re-stamp is `standbyAssignmentsChanged`; do not add a second callback.
- Give the borrower's probe a host-supplied source for a node without a resuscitation monitor
  (`AppStore.confirmOwnerGone` is the ready one).
- P6: build the borrower from `HydrangeaNode.workspaceLeaseBorrower()`; byte-exact output and stdin.

### 8.9 As built: P5 (2026-10-18, committed in d58292093)

Linux only, in scratch containers. No new wire kind (`laneFollow`, `laneAck`, `laneFrame` and the
lease live view only); every corpus byte-identical (protocol-abi 541/541). No `HydrangeaConvergence`
change: the publisher and replica already carry any `LaneSubject`, and the existing apply-echo
suppression (`noteApplied` on the served lane that shares a tree) covers both directions.

**The seam.** `HydrangeaLeaseLanePort` (new, `Lease/`) is the lane service's whole view of leases:
`grants()` and `laneApplied` for the grantor, `borrowed()` and `writeBackApplied` for the owner.
`HydrangeaNodeLanesEnvironment.leaseLanes` holds it (nil by default), and `makeLanesEnvironment`
sets it from `HydrangeaNode.leaseLanePort()` with one line. The grantor records, for each lease
whose offer carries `spec.worktree`, the session, project, generation and borrower
(`HydrangeaLeaseGrantor.laneGrants()`, ended leases dropped); the borrower does the same for the
write-back lanes it follows (`laneBorrows()`). A lease without a worktree has no lanes.

**Lane serving and follow (grantor).** `desiredFollows` adds each grant as a follow of
`.session(sessionID)` from the borrower with the new per-follow `role: .lease` (the owner already
authorizes it, P4). A follow now carries its role (`.standby`, `.lease` or `.follower`): the request
asks for checkpoints and the transcript only as a standby; a lease-role follow is never standby
coverage (`laneCoverage`, `coverageState`), is never promoted, and is dropped, with its checkout,
when the lease ends. When the grantor is also the session's standby, its one follow is the
standby's and the lease shares that checkout (a role change re-attaches from the cursor). The
checkout is the lane's usual place (`laneCheckoutPath`), a git worktree of the grantor's clone when
it has one; `HydrangeaNode.leaseCheckout(of:)` names it for P6's guest mount.

**`laneApplied`.** `receive` reports the replica's cursor after frames applied (`noteLeaseApplied`),
and every tick re-reports (`reportLeaseProgress`), so a command held at the exec barrier runs the
moment the checkout reaches `laneOpSeq`, not at the 5 s deadline (measured: well inside 5 s of
virtual time). The pull side (`leaseCheckoutApplied`) answers nil while the checkout has no cursor
or is mid-reset, which holds the command.

**`LaneSubject.lease(leaseID)` (serve).** `resolve` serves it to the lease's borrower alone, at
control scope, over the checkout of the owner's session lane and only once that lane's first reset
has completed (a partial copy is never a baseline); a generation mismatch ends `ownerChanged`, a
missing lease `notDesignated`, a checkout not ready `stopped`. `serve` shares its capture start with
the new `leaseWriteBackFence`, and `serveTick` ends a write-back lane whose lease or checkout is
gone. `HydrangeaLeaseGrantor`'s write-back cursor is now per lease (`(SessionID, UUID)`, with the
old per-session setter kept); the node installs `leaseWriteBackFence(leaseID)`, which captures the
checkout (the debounce flush, then a full scan), starts the lane if no owner has followed yet, and
returns the lane's op seq, or nil when nothing was ever written (no exit waits).

**`writeBackApplied` (owner).** The borrower's held leases become follows of `.lease(leaseID)` from
the grantor, writing into the session's own worktree (`sessionWorktree`) with the root lane's
protection: a replaced local version is backed up first (`lease-backups/<leaseID>`, outside the
lane state that goes with the lease). The first attach waits until the owner's own session lane
shows the grantor caught up (`resetOpSeq == nil && ackedOpSeq >= tip`), because a lane's first reset
makes the tree equal to the grantor's. Each applied frame and each tick reports the replica's
cursor to `HydrangeaLeaseBorrower.writeBackApplied`, which releases exactly the exits whose
`writeBackOpSeq` it has reached; what the owner applied is an apply echo of its own session lane,
so it is not streamed back, and what the forward lane applied is one of the reverse lane's.

**The presence probe source.** `HydrangeaNode.Delegates.leasePresenceProbe` (additive, default nil):
`leaseGrantorPresence` asks the resuscitation monitor when there is one, else this source, else
reports `unreachable`. The app wires it to `AppStore.confirmOwnerGone` (`AppStore+HydrangeaNode.swift`),
so a borrower on a node with no automatic failover gets the relay's answer for a silent grantor
and loses it on `hostAbsent` at the first probe past the silence window, not at the grace.
No second re-stamp callback exists: `standbyAssignmentsChanged` is still the one path.

**Tests** (`HydrangeaNodeTests/Lease/HydrangeaLeaseP5MeshTests.swift`, 9, on the lease fake mesh
plus `HydrangeaLeaseLaneTestSupport.swift`, which puts the owner's and the grantor's lane services
on the mesh's virtual clock behind a lane wire that can be severed):
- the grantor follows the session lane into a checkout and applies later edits, new directories and
  removals included; it holds no standby coverage and cannot promote the lane;
- the exec barrier: the lane severed, the owner's cursor moves on, a command naming it is held (no
  process starts); healed, the grantor re-attaches from its cursor and the command runs inside the
  5 s window with the edit in the checkout;
- a standby grantor shares its checkout with the lease and still releases the barrier;
- the write-back fence: a command that wrote nothing is not held; with the lane severed a command
  that wrote `out/result.txt` exits with a position the owner has not reached, and `wait()` stays
  pending (the owner's worktree lacks the file) until the lane returns; the file is in the owner's
  worktree before the exit is released; then no echo moves either lane's cursor over six ticks;
- an owner edit made while the command ran survives the write-back and reaches the checkout;
- a grantor restart with a write-back owed: the lease is lost `grantorRestarted`, the held exit is
  never delivered (`wait()` is -1), the owner's follow of the lane ends, and nothing half-applied
  is in its worktree;
- the host probe source answers absent/present/unreachable through the node, and a borrower
  without a monitor loses a silent grantor at 30 s on the second probe's `hostAbsent` (90 s before
  the grace); with neither source the node cannot ask.
Mutation check: with the owner's feed to `writeBackApplied` disabled, the fence test and the
owner-edit test fail and the rest pass.

**Gates.** The node, workspaces, protocol and convergence suites: 1548 tests in 182 suites, all
green (the P5 suite stable over three runs); convergence 549 PASS / 0 DRIFT; purity 180 hits, 8
unclassified, unchanged; the root `NucleicCore` builds on Linux (swift:6.3-noble) from a HEAD
snapshot with only these hunks. The shared tree's four plugin test targets did not compile (a
sibling in flight), so the suites ran from a container-local copy without them. Darwin not run.

**Not done, by design (open).**
- *Conflict parking.* The owner's first reset of a write-back lane, and any later reset, makes its
  worktree equal to the grantor's checkout. The attach gate shrinks the window to the guest's own
  writes plus an owner edit made in the same tick, and a local version a write replaces is backed up
  (not lost, but not parked). B5 §10's parked-edit surface needs a replica option to adopt a reset as
  a baseline without writing; that is a `HydrangeaConvergence` change and goes with P8.
- *Relay-only path.* The write-back lane never rides the relay, so a grant with no direct path holds
  every exit until `writeBackWait` (30 s, already in the borrower table) reports it
  `writeBackPending`; the tool-result note is P6's.
- *A lane torn down after 30 s with no follower* (the owner away) restarts with a new epoch, so the
  owner's next attach is a reset.
- *Native-file ops and the owner's trace tail* ride the session lane's ops to a lease follower
  like to any follower (the transcript and trace tail do not: they are standby-only).

### 8.10 What P6 and P7 need

- **P6 (`MeshWorkspaceExecProvider`, `WorkspaceLeaseServer`).**
  - Offer with `WorkspaceLeaseSpec.worktree` (`WorkspaceLeaseWorktree(sessionID, projectUUID,
    guestPath: <the owner's worktree path>)`): without it a lease has no lanes. Send the owner's
    session-lane cursor in `LeaseExecRequest.laneOpSeq` (the owner's `servedCursor(.session)` after a
    capture flush).
  - Grantor: mount `HydrangeaNode.leaseCheckout(of: session)` (nil until the first reset
    completes) at the guest path. The checkout is a real directory under the lane's state, the one
    the write-back lane captures from, so the guest's writes need no other copy.
  - Surface the borrower's `writeBackPending` (30 s) and the byte-exact output/stdin items of §8.8.
  - Build the borrower from `workspaceLeaseBorrower()`; `laneBorrows()` and the lane follows then
    start by themselves (they read `table.held`).
- **P7 (placement).** `HydrangeaLeaseLaneGrant`/`Borrow` carry no capacity or rank data; placement
  stays where §3 puts it. A grantor must have a direct path to the owner (lanes never ride the
  relay) and a convergence delegate (a node with no lane service holds each command the full
  barrier and never serves a write-back lane): `servesWorkspaceLeases` does not yet require
  `servesLanes`, and placement should filter on the canFollowLanes capability.
- **P8.** Adoption re-attaches the forward lane to the new owner with `ownerChanged` (the follow
  already stops and discards on an owner or generation change); parking (above); the trace ring.

### 8.11 As built: P6/P7 (2026-10-18, committed in 92eab9d5e0)

**Completion note.** `WorkspaceExecCompletionNoting` in `HydrangeaWorkspaces/Lease` exposes
structured `.writeBackPending(host:)` metadata after a held exit completes. Runtime's additive
`WorkspaceCommandCompletion` carries exit code and optional note. `NucleicWorkspaceExec` renders
`Write-back pending on <host>.`; `NucleicPlatformTools.runContainerExec` appends it once to the
tool result, separate from child output. No note is added when the fence lands. P5's fence and
the 30 s deadline are unchanged.

**Borrower.** `MeshWorkspaceExecProvider` takes the node's client port, a portable-offer builder,
ranked candidate IDs and a capture-flushing cursor closure. It tries the next candidate on a
refusal, keeps the grant's lease ID, sends exact `laneOpSeq`, supervises attachment loss and
releases idempotently. A worktree lease cannot execute with an unavailable cursor.
`WorkspaceExecAdapter.Providers.remote` handles `noProvider` and typed lease `.capacity` refusals;
other local errors propagate. Per-lease routing and the additive `ownerGeneration` closure keep
local paths intact. Remote run endpoints remain P11. The node exposes `workspaceLeaseClient()`,
`leaseCheckout(of:)` and `leaseExecCursor(for:)`; the last flushes the session lane before reading
its cursor, capturing edits made in the current tick.
The cursor call starts a served session lane when needed, so the first command need not race the
grantor's first follow; the later follow reuses that publisher. An explicit exec cursor, even zero,
waits for a real applied cursor: absence of the first reset is not applied zero. The existing
5 s barrier timeout remains unchanged.

**Grantor mount.** `WorkspaceLeaseServer` resolves portable offers. A worktree lease first reserves
a logical hold: publishing the grant starts the lane follow/reset. At first exec, after the existing
barrier, it acquires the provider with the lane checkout mounted read/write at the owner's guest
worktree path (container bind mount or explicit VM virtiofs path). Missing checkout produces typed
`checkoutUnavailable`, never a command in another directory. Concurrent first execs share one
acquisition; release waits for in-flight acquisition and releases the provider hold once. Exec
and release use the actual provider hold. Non-worktree acquisition is immediate. No engine changed.

This reservation is a deliberate lifecycle compromise: the wire hold has logical name/generation
0 before first acquisition, and first-exec admission can fail after a grant. P8 must replace this
with an admitted prepared-checkout seam before relying on physical generation/adoption. The server
refuses adoption today.

**Placement.** Pure `HydrangeaLeasePlacement` in `HydrangeaNode/Lease` reuses standby qualification
except `cannotOwnSessions`, then requires both lease and lane-follow capabilities, policy opt-in,
`leasable` capacity, room (or pressure below high), and an acceptable architecture. A new lease
needs a direct path. Rank: warm logical name for this session, native architecture, RTT (unmeasured
last), always-on, demanded-class effective load, device ID. A literal scoring table pins order
under permutations, including a candidate without `canFollowLanes` being skipped. The host folds
presence/capabilities and held leases into these inputs; no wire kind was added.

**Validation.** SDK build green; 336 tests in 63 suites green (including the existing grantor-table
tests unmodified and the new P6/P7 tests). Both edited app files pass Swift parsing; the full root
type-check is assigned to the integrated wave verifier. Protocol ABI 541/541 byte-identical; workspace-lease/v1
unchanged (`laneOpSeq` already existed; no regeneration); convergence 549/0; purity 180 / 8.
Linux build/tests use a scratch container, container-local TMPDIR, `-j 2`, `--no-parallel` and the
zlib/bzip2/lzma/archive/OpenSSL development packages. Concurrent sibling builds exhausted the shared
filesystem's open-file table; the supervisor authorized a container-local source/dependency/build
copy. Its disposable manifest retains the requested Node, Workspaces, WorkspaceRuntime and
Protocol test targets only; unrelated CoreTests compilation consumed minutes and gigabytes,
and Plugin*Tests also have the known Linux HTTPURLResponse error.
The source manifests are unchanged. Darwin was not run; VMs were forbidden.
The supervisor assigned the root `NucleicCore` type-check to the integrated wave verifier;
this worker reviewed the two app note-rendering regions but did not duplicate the root build.
SwiftPM 6.3 test discovery still demanded index records with `--disable-index-store`; the
disposable manifest enables an index-store path on these four test targets only.

### 8.12 What P8 needs after P6/P7

- Replace the logical reservation with an admitted prepared checkout once the replica can adopt
  a reset as a baseline without writing; preserve the real physical name and engine generation.
  *(Built in §8.13 where the checkout is already there; the logical hold stays the fallback.)*
- Fence/adoption: validate the new owner's generation, reset/rebind the warm guest's checkout,
  reattach lanes and return trace evidence. P6's server refuses adoption until this exists.
- Park owner edits racing the first reverse reset (P5 currently backs up and overwrites).
  *(Built in §8.13; `lease-backups/` is retired.)*
- Implement trace rings and owner ingestion. Byte-exact stdin/output still needs §8.8's separate
  byte-stream port; ProcessHandle remains line-oriented.
- P9 drills/P10 app composition supply the resolver, node client/checkout/cursor closures,
  policy-filtered placement and local capacity-refusal translation. Engines that queue internally
  must expose admission before the adapter can spill on `.capacity`.
- Darwin CI: in hydrangea/, `swift build -j 2` and
  `swift test -j 2 --no-parallel --filter 'Lease|Lane|Placement|HydrangeaWorkspacesTests|HydrangeaWorkspaceRuntimeTests'`;
  at root, `swift build --target NucleicCore -j 2`.

### 8.13 As built: P8, adoption, parking, the prepared checkout (2026-10-19, uncommitted)

Linux only, in a scratch container. No new wire kind and no new wire field: every corpus is
byte-identical (protocol-abi 541/541; `workspace-lease/v1` unchanged, not regenerated).

**The engine option (`HydrangeaConvergence`).** `LaneReplicaOptions.parkRoot` (nil, the default,
is off; additive, so the B5 engine and its tests are untouched) makes a replica *adopt* what it
receives into a tree its owner also edits. It never overwrites, removes or renames over the tree's
own version of a path when that version is neither the replica's baseline (what it last knew
there) nor what the lane puts there now. Such a path is parked: the tree keeps its version, the
lane's entry becomes the baseline as if applied (the cursor moves on, so a parked path holds no
exit), and the lane's version is set aside whole (temp file and rename) under
`<parkRoot>/<stamp>/<path>`. The receipt reports each one (`LaneReceipt.parked`: path, the lane's
entry or nil for a removal, the op seq or the reset's position, the aside path). A reset is adopted
the same way, path by path, so a first reset writes only what the lane changed against the
baseline. `LaneReplica.adoptBaseline(_:replacing:)` sets the baseline from outside without
touching the tree: the caller gives its own published state, which makes the comparison
three-way. A rename over a colliding destination (or from a gone or colliding source) becomes a
removal plus a write, each parked on its own; its bytes come from the source while it is still
the lane's version, else from the cache, else the chunks are asked for before anything changes.

**Parking (`HydrangeaNode`).** The owner's write-back replica now uses `parkRoot`
(`<convergence>/lease-parked/<leaseID>/`) instead of P5's `backupRoot`; `lease-backups/` is
retired.
- *Baseline.* Before the first attach (and before any attach after a reset-required re-attach,
  which now waits for the same gate instead of attaching at once) the lane service sets the
  baseline to the owner's session-lane capturer entries, i.e. what the owner has published, which
  the gate guarantees the grantor's checkout holds. It deliberately does not capture first: an
  owner edit not yet published is exactly what differs from the baseline and must be kept.
  After that, every tick and before every write-back frame, a version the owner publishes joins
  the baseline once the grantor has acked the session-lane op that carried it (per path, stamped
  with the owner's cursor when seen). So a guest write based on the owner's edit (the agent edits,
  then runs a formatter remotely) applies, and a guest write concurrent with it parks.
- *Grantor ordering.* Before the grantor applies forward ops (or a reset) to a lease checkout, it
  captures that checkout's write-back lane and waits until those frames have been handed to the
  owner's sink (new per-outbox counters). The owner thus sees a guest write that an owner op is
  about to replace before it can see the forward ack, and a guest write is never lost unseen under
  an owner op. When the owner has followed the write-back lane in its current epoch but not acked
  all of it (re-attaching after a partition), the forward frame is held, unapplied and unacked, and
  replayed from the cursor on the next pass, for at most 5 s (`writeBackHoldLimit`, the barrier's
  deadline) so a write-back follower that never returns cannot wedge the checkout.
- *Records.* `HydrangeaLeaseParkedEdits` (`Lease/`) keeps `parked.json` beside the aside copies,
  per lease, outside the lane state that goes with the lease: a record outlives the lease and a
  restart. Provenance is `HydrangeaParkedEditLease` (lease id, grantor device, session, write-back
  op seq). It is recorded before the frame is acked.
- *B5 §10's surface.* `HydrangeaNode.parkedEdits()` also lists write-back conflicts, whatever
  the implicit-lock setting, one entry per path with the newest provenance in the new
  `HydrangeaParkedEdit.lease` (`holder` is the grantor; `copies` counts aside copies).
  `discardParkedEdit` falls back to them: for a write-back conflict the owner's version is the one
  already in the worktree and stays, and the parked guest versions and their copies go.
  `retryParkedEdits` is implicit-lock only.

**The prepared checkout.** `WorkspaceLeaseServing.prepare(_:)` (additive, default no-op):
- `WorkspaceLeaseServer.acquire` acquires at once, with the checkout mounted, when the grantor
  already holds the session's checkout (it follows the lane as the standby, or for an earlier
  lease): no logical hold, so the grant carries the provider's physical name and generation.
- Otherwise it defers as in P6 (logical hold, generation 0), and the grantor calls `prepare` once
  per lease the first time the lane reports the checkout applied (`laneApplied`), off its actor:
  the guest is acquired before the first command, which finds it held. A failed prepare leaves
  the first command to acquire and report as before (`checkoutUnavailable`).
- B6's read-only query is the same seam, extended rather than duplicated:
  `HydrangeaNode.preparedLaneMaterial(for:)` now reads the checkout in one actor step
  (`HydrangeaNodeLanes.preparedCheckout`) and adds `laneEpoch`, `ownerDeviceID` and
  `ownerGeneration` to the path and op seq, so a caller can revalidate exactly what it staged.
  `nativeFilesStaged` stays false and `workspaceGeneration` nil: those are B6 slice 2's.
`leaseExecCursor` was not changed.

**Tests.**
- `HydrangeaConvergenceTests/LaneAdoptAsBaselineTests.swift` (4): a first reset adopted three
  ways (the lane's changes written, the owner's kept, a both-changed path and an owner removal
  parked with their aside copies, `filesWritten` exact, no temp file); later ops park only what
  collides and the rest applies, a parked removal keeps nothing aside, a baseline moved to the
  owner's version lets the next guest write apply; a rename over the owner's file parks the
  destination; off by default.
- `HydrangeaNodeTests/Lease/HydrangeaLeaseP8MeshTests.swift` (6) on the lease fake mesh:
  adoption leaves a differing owner file untouched and parks the guest's (the harness's new
  `holdWriteBack` lets both sides write before the first reset); a guest write colliding with an
  owner edit parks with provenance (lease, grantor, session, op seq within the fence) while a
  non-colliding write and an edit-then-format both apply, the exit is not held, the node surface
  lists and discards it; after a partition a collision parks and the held forward frame lands
  after; a prepared checkout is prepared once and the first command naming the owner's exact
  cursor starts with no virtual time passing; a grantor restart mid-parking leaves the owner's
  versions, no guest output and no temp file, drops the lane state and keeps the parked record,
  which a fresh registry reads back.
- `HydrangeaWorkspaceRuntimeTests/WorkspaceLeaseRuntimeTests.swift` (3 new, 1 changed): a staged
  checkout is acquired at the grant; `prepare` acquires a deferred lease before the first
  command; a failed prepare leaves the command to report. `guestMountAndProviderHold` now gets a
  checkout that appears after the grant, so it still pins the deferral and the mount.
- Mutation checks: with parking off in the engine, the three parking mesh tests and two engine
  tests fail and the rest pass; with the baseline refresh off, the edit-then-format step parks;
  with `prepareCheckouts` off, the prepared test fails; with the forward hold off, the partition
  test fails. The P8 suite (before the partition test joined it) was stable over three runs.

**Gates.** SDK build green. `HydrangeaConvergenceTests`, `HydrangeaWorkspacesTests` and
`HydrangeaWorkspaceRuntimeTests`: 247 tests in 40 suites; `HydrangeaNodeTests` filtered
`Lease|Lane|Parked|Convergence`: 119 tests in 27 suites; all green, rerun on a fresh copy of the
final tree. Convergence 549 PASS / 0 DRIFT.
Purity: no hit in any file P8 touched; 180 hits, 8 unclassified with the in-flight
`Plugins/HydrangeaPluginClaude/ClaudeCodeBackend.swift` (a sibling's, 87 unclassified) set aside.
No app file changed and the node API change is additive, so `NucleicCore` was not rebuilt.
Linux run from a container-local copy (swift:6.3-noble, the archive/compression/SSL/SQLite
development packages, `-j 2`, `--no-parallel`) whose disposable manifest keeps only the four
test targets. Darwin not run: in hydrangea/, `swift build -j 2` and
`swift test -j 2 --no-parallel --filter 'LaneAdoptAsBaseline|Lease|Lane|Parked|Convergence|HydrangeaWorkspacesTests|HydrangeaWorkspaceRuntimeTests'`;
at root, `swift build --target NucleicCore -j 2`.

### 8.14 What remained after P8's first half (2026-10-19; what is still open is §8.16)

- **P8, second half.** Fence/adoption of a fenced lease: validate the new owner's generation,
  re-attach the forward lane to the new owner (the follow already stops on `ownerChanged`),
  reset and rebind the warm guest's checkout (`WorkspaceLeaseServer` still refuses `adopting`),
  and return the undelivered trace ring for B7's redo. Trace rings and owner ingestion.
- **Residual ordering race.** On a real wire the grantor's frames (its server connection) and
  its acks (its client connection) can still reorder after the grantor has handed a write-back
  frame off: an owner edit and a concurrent guest write to the same path could then be applied
  guest-wins with no park. Closing it needs a causal stamp on write-back ops (the forward cursor
  the checkout had applied, or the op's base digest): a lane wire field, a reviewed exception.
- **Grantor-side protection when no owner follows.** A guest write the write-back lane never
  captured before a forward op replaced it is lost if the write-back lane is not served at all
  then (the owner has not followed yet and no command finished); P8 covers it only once the lane
  is served. The forward hold also costs up to one pass (1 s) after a fresh guest write on a slow
  ack path.
- **App display.** The parked-edit panel shows a write-back conflict as "held by <grantor>" with
  a working Discard; showing the provenance (lease, op, "guest version") needs `ParkedEdit` in
  `Sources/NucleicCore/ParkedEditsModel.swift` to carry `HydrangeaParkedEditLease` (P10).
- **The completion note** does not say that a command's write-back parked something.
- **Byte-exact stdin/output** (§8.8's byte-stream port; `ProcessHandle` is line-oriented).
- **P9 drills, P10 app composition** (resolver, client/checkout/cursor closures, policy-filtered
  placement, capacity refusal), **P11 run leases**, and Darwin CI for P1 to P8.

### 8.15 As built: P9 and P10 (2026-10-20, uncommitted)

Linux only, in a scratch container (`swift:6.3-noble`, `-j 1`, a container-local copy with the
plugin, MDM, Linux/Darwin-engine, ToolServer and `hydrangead` targets and the runtime tests left
out: 3 GB of RAM, and a sibling's in-flight `AgentPrewarmPolicyTests.swift` crashes the 6.3.3
compiler with "Invalid conformance in type-checked AST"). The only wire change is one additive
optional key; no new message kind.

**The reorder race and the causal stamp.** The grantor's write-back frames (its server connection)
and its forward acks (its client connection) can reach the owner in either order. P8 held a forward
frame until the owner acked the write-back it had been handed, but only for 5 s
(`writeBackHoldLimit`): past that the frame is applied and acked, the ack overtakes the held
write-back frame, the owner's baseline moves to its own edit on the ack, and the guest's write,
arriving after, then looked based on it and was applied over the edit with no park. The drill
reproduces it (`HydrangeaLeaseP9MeshTests.theRaceIsReproducedWithoutTheStamp`: the owner's file
ends as the guest's). The fix does not depend on arrival order:
- *The stamp.* When the grantor's checkout applies the owner's lane through `forward`, it records
  where each write-back lane of that session stood *before* it did (`writeBack`: the lane service
  flushes and hands off the guest's writes first, `flushWriteBackBeforeApply`, and keeps the
  positions). `HydrangeaLeaseLanePort.forwardApplied` carries them to `HydrangeaLeaseGrantor`, which
  rides them on the lease channel as `LeaseHeartbeat.writeBackCausal` (new optional key, a list of
  `LeaseWriteBackCausal{leaseID, forward, writeBack}`, the last 16 per lease; every heartbeat repeats
  them, so a lost one is repaired by the next). Present, even empty, the key says the grantor
  stamps; absent, the owner keeps the P8 rule.
- *The rule.* `refreshWriteBackBaseline` moves an owner edit into the write-back baseline only when
  the grantor acked its session-lane op **and** the first stamp at or past that op says the guest's
  earlier writes are at or below a write-back position the owner has applied (or parked).
  `WorkspaceLeaseBorrowerTable.causalCoverage` is the lookup; the port answers `.unstamped` (old
  rule), `.awaiting` (a stamping grantor, no covering stamp yet) or `.requires(cursor)`.
- *Mux batching.* The lease channel's events ride the live-view mux's flush ticks, while lane frames
  go at once, so a guest write based on an edit can arrive before the stamp for that edit. Parking it
  would be safe but wrong (edit-then-format must apply), so an owner holds a write-back frame, unapplied
  and unacked (the grantor resends it from the cursor), while an acked edit waits only for its stamp,
  at most 3 s (`writeBackStampHoldLimit`).
- *Tests.* The race with the stamp parks the guest's write with provenance and keeps the owner's
  edit; the P8 edit-then-format test still applies; the harness reorders on purpose
  (`LeaseLaneLink.holdWriteBackFrames`) and `stampsOff` restores the old rule.
- *Corpus.* `workspace-lease/v1` gained one vector, `event-heartbeat-causal.json`, regenerated
  deliberately with `HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1`; the 14 earlier vectors are
  byte-identical, as are `protocol-abi` (541 of 541) and the convergence mapping (549/0).

**Fenced-lease adoption.** The P2 state machine already fenced a lease at a newer owner generation,
kept its hold warm for `adoptionGrace` (120 s) and admitted an `adopt` offer; what refused it was
the server and the lanes.
- `WorkspaceLeaseServer.acquire(_, adopting:)` takes the fenced lease's workspace: the prior hold must
  be one this server holds, for the same session, logical name and class, else `adoptionExpired`. The
  new lease is a new provider hold on the same guest, with the same checkout mounted at the same guest
  path (a deferred lease stays deferred); the grantor retires the prior hold once the new one holds.
- The checkout survives the fence. `HydrangeaLeaseGrantor.warmLaneGrants()` keeps a fenced lease's
  forward follow (no write-back lane, no commands), `addLeaseFollows` follows with it, and an
  adopting grant re-points the follow **in place** (`retargetLeaseFollow`): the replica's baseline is
  the tree as the guest left it, its cursor is dropped, and the reset to the new owner's lane
  rewrites the files, removing whatever the interrupted step wrote, in the same directory (the guest's
  mount stays valid; the test compares the inode). Until the reset completes the checkout reports
  no cursor, so a command waits at the exec barrier. The grantor makes the call before it sends the
  grant.
- A fenced lease nobody adopts is reaped at the grace: the hold is released and the checkout goes.
- *Found by the owner-restart drill:* the grantor renews every lease of a device on any input from
  it, so a restarted owner's keepalives held its previous process's orphaned lease alive for good.
  The borrower now releases any lease a heartbeat lists that it neither holds nor waits on
  (`WorkspaceLeaseBorrowerTable.unheld`).
- Trace rings and their ingest are not built (below).

**The completion note.** `WorkspaceExecCompletionNote.parked(host:paths:writeBackPending:)`: the
borrower asks the node (`leaseParkedPaths`) for the lease's parked records in the write-back range
its exit covered, and the note says which paths the owner kept and where the guest's versions are.
`NucleicWorkspaceExec.completionNote` renders it (and still renders `writeBackPending`).

**Lease drills.** Four scenarios in the shared drill format under
`Tests/HydrangeaNodeTests/Drills/Scenarios/` (the corpus is there; `fixtures/drill-scenarios` does
not exist and there is no twin), played by `HydrangeaLeaseDrillRunner` on the lease fake mesh and
the node's virtual clock, kept out of `HydrangeaDrillScenarioLibrary.names` (the node runner has no
leases to play them on):

| Scenario | Fault | Expected lease outcome |
|---|---|---|
| `lease-grantor-power-loss` | the grantor crashes mid-command, no goodbye | suspected at 15 s, probed every 15 s, lost `grantorUnreachable` at about 65 s (the relay keeps a crashed room 30 s); the command fails `leaseLost`; no exit is made up; nothing half-lands |
| `lease-relay-only-write-back-pending` | the lane wire is cut at 5 s, the relay path keeps the lease channel; heals at 60 s | the 10 s command's exit is held, delivered `writeBackPending` by 50 s; the write lands after the heal; the lease is held to the end, never lost |
| `lease-owner-restart-held-exit` | the lane is cut, then the owner process dies at 20 s and relaunches at 40 s | the grantor orphans the lease, the relaunched owner releases it and is granted a new one; the held exit is never delivered; nothing lands behind the new process |
| `lease-partition-during-parking` | the lane is cut at 4 s; owner and guest both rewrite `shared.txt` | healed at 20 s the guest's version parks with provenance, the owner's edit stays, the exit is delivered naming the parked path, not pending |

The scenario model has no lease vocabulary and `HydrangeaProtocol/Drills` is outside this slice, so a
lease outcome is carried in the `outcome` (and `reason`) fields of an `exactlyOneOwner` liveness
expectation, marked with the new capability string `workspaceLeases` (the capability type is a
string wrapper, so older runners report them pending); `outcome` `no:<event>` demands the event
never happened. Safety expectations are the model's own and evaluated: `exactlyOneOwner` (a lease
never moves ownership) and `intactOnReturn` for the owner. The scenario files were rewritten with
`NUCLEIC_UPDATE_DRILL_SCENARIOS=1`; the four hand-written files were already canonical, so no byte
changed. The whole set replays in about 23 s.

**P10: the borrower composition (Darwin-only code; Linux parse-checked, root type-check owed).**
- `HydrangeaNode.leaseGrantorCandidates(for:session:policy:capabilities:)` is P7's ranking over the
  node's own peers (presence cards, paths, round trips) and the leases the session holds. A peer's
  capabilities are presumed from its card (a published `leasable` class, a direct path) unless the
  host supplies them; a grantor that turns out not to serve leases fails the open, and
  `MeshWorkspaceExecProvider` now treats any failure to ask a candidate as that candidate saying no
  and asks the next (the last answer is what the tool reports).
- `NucleicLeasedWorkspaces` (in `NucleicWorkspaceExec.swift`) is the late-bound router, installed
  on the tool endpoint (`NucleicToolEndpoint.leasedExec`) by `NucleicWorkspaceExec.init`. The
  platform tools' `linux_container exec` asks it before running a command here
  (`NucleicPlatformTools.bindLeasedContainerExec`); it answers nil to run here, or a process handle
  from `MeshWorkspaceExecProvider` over the node's lease client. One lease per session and container
  name serves a session's commands, and the session's end releases it. The adapter's `remote:`
  slot is open but unused, so agent runs placed in a local container are unchanged (run leases are
  P11).
- `AppStore.configureLeasedWorkspaces(node:)` (called once the node exists) supplies the pieces: a
  portable offer whose worktree is the session's checkout at the owner's own worktree path, the
  node's candidates (a session whose project opts out of resuscitation borrows nothing, until the
  borrower has its own setting), the exact lane cursor (`leaseExecCursor`), and the spill-over
  decision: no container service here, or memory pressure high, and the borrower's kill switch
  (`nucleic.leases.borrow`, on by default) allows it.
- The lease already shows on the session summary (`leaseGrantorIDs`, P4); Parked Edits now shows a
  write-back conflict with its provenance (`ParkedEdit.lease`: lease, grantor, op; the row says
  "your version is in the worktree" and "guest version from <grantor>'s workspace (lease …, op …)").

**Tests (Linux).** `HydrangeaLeaseP9MeshTests` (6), `HydrangeaLeaseDrillTests` (3 tests, the replay
over four scenarios), `HydrangeaLeaseP9PlacementTests` (3: the node's candidates over its peers' cards, the host's
capability override and the policy, the warm preference; the table itself is P7's),
`WorkspaceLeaseAdoptionRuntimeTests` (4),
`WorkspaceLeaseCandidateFallthroughTests` (2), the protocol heartbeat/vector tests; app tests in
`Tests/NucleicCoreTests` (`NucleicLeasedWorkspacesTests`, `ParkedEditsModelTests.leaseProvenance`)
parse but are not run here. The whole hydrangea package (2925 tests in 301 suites) passes except
`HydrangeaPersistenceStartupGateTests`, which reads the root app tree a hydrangea-only copy lacks;
`HydrangeaNodeReplicationProducerRaceTests` failed once in a loaded full run and passes alone, three
times. The P9 suite and the P5/P8 suites were stable over three runs. Mutation checks: with the
owner ignoring stamps the race test fails the way the reproduction shows; before the replica was
re-seeded from the disk the adoption test left the guest's scratch file in the reset checkout.
Gates: convergence 549 PASS / 0 DRIFT; `protocol-abi` 541/541 byte-identical; purity 180 hits, 8
unclassified (unchanged).

Darwin, from `hydrangea/`: `swift build -j 2` and `swift test -j 2 --no-parallel --filter
'Lease|Lane|Parked|Drill|Placement|HydrangeaWorkspacesTests|HydrangeaWorkspaceRuntimeTests|WorkspaceLeaseMessagesTests'`;
at the root: `swift build --target NucleicCore -j 2` and
`swift test --filter 'NucleicLeasedWorkspacesTests|ParkedEditsModelTests'`.

### 8.16 What remains for C5 to be done

- **P11 run-lease core built 2026-10-21 (§8.21).** ~~Host composition must install a run-capable resolver and `configureRunLeases`; backend selection/UI remains a later slice.~~ **Host provisioning closed 2026-10-24 (§8.22, 5e1912b94):** `hydrangead` installs the run-capable resolver and `configureRunLeases` behind an opt-in `leases` config stanza. The run UI is closed by owner decision 2026-10-23: only a daemon lends for runs, the app grantor never serves runs, and there is no app UI. The app keeps its explicit borrower entry, not automatic remote-agent selection. Residual: the offer carries no run/exec kind, so a daemon with `servesRuns` gives every lent container the relayed control socket and home (§8.22).
- ~~**Trace rings**: the grantor's bounded ring of undelivered trace events, their ingest into the
  owner's trace under its fence, and their return to B7's redo on adoption.~~ **Closed 2026-10-20
  (§8.18):** the ring, the ack, the fenced ingest and the adoption return are built; what feeds the
  grantor's ring on a real host (its gate coordinator calling `HydrangeaNode.noteLeaseTrace`) is the
  app's composition and stays on the **App** item below.
- ~~**Byte-stream port** (§8.8): `ProcessHandle` is line-oriented, so output and stdin are re-lined.~~
  **Closed 2026-10-20 (§8.19):** `ProcessHandle` has a byte-stream port, the grantor's pump and
  stdin delivery and the borrower's reassembly use it, and the line API is an adapter over it.
- ~~**Unprotected before the owner follows the write-back lane.**~~ **Closed 2026-10-20 (§8.17):** the
  grantor keeps the guest's version in the lane's shadow until the owner's first reset is acked,
  and the owner parks it. The forward hold still costs up to one pass (1 s) after a fresh guest
  write on a slow ack path.
- **App**: ~~Settings (serve per class, the borrower's per-class setting), the grantor's
  `WorkspaceLeaseSpecResolver` and `Delegates.workspaceLeases`, the Mesh Viewer rows, the VM tools
  (`mac_vm_exec`/`linux_vm_exec`) through the same router, the gate coordinator feeding
  `noteLeaseTrace`~~ **Built 2026-10-21 (§8.20, uncommitted, Linux green, Darwin not run).** Still
  open: ~~the borrower's **per-project** setting~~ **closed 2026-10-24 (3ec554ae6, §8.22)**, the VM
  Monitor rows, a transcript spill note ("ran on Desk Mac: no free slot here"),
  ~~the grantor listing its *non-worktree* leases in the viewer (its table is private)~~ **closed
  2026-10-24 (6da523d63, `servedLeases()`, §8.22)**, and per-peer `canServeWorkspaceLeases` from the
  client (the placement presumes it from the card). **VM-guest trace evidence (§8.20): launcher-level
  evidence closed 2026-10-24 (72be88006, §8.22); the guest-agent feed and the kernel facets for VMs
  wait for D4+M3.**
- **Darwin CI** for P1 to P11 and the root `NucleicCore` type-check of the files in §8.15 and §8.21.

### 8.17 As built: a guest write replaced before the owner follows the write-back lane (2026-10-20, uncommitted)

Closes the gap §8.14 and §8.16 named. Linux only, in a scratch container. No new wire kind and no
new wire field: `workspace-lease/v1` is unchanged (not regenerated), `protocol-abi` 541/541, convergence
549 PASS / 0 DRIFT, purity 180 hits / 8 unclassified. No engine change was needed: the alternatives
(a `LaneReplica` cursor setter, or a `LanePublisher` that replays history for a nil cursor) were not
used.

**The problem, exactly.** The owner's first follow of a write-back lane is a reset to the lane's
state at its tip, never its history, and its adoption is three-way against a baseline taken at the
first attach (everything the owner published and the grantor acked). A guest write that a forward
op then replaced was therefore gone from the lane's state, and, because the baseline already held the
owner's edit, indistinguishable from "the guest did not touch it".

**The preservation path (grantor).** Everything is local to the grantor and costs a flush and a
set of path names, never a wait.
1. *The lane is served from the moment the checkout is ready.* `reportLeaseProgress` starts each
   lease's write-back lane (`startLeaseWriteBackLane`) the first time the checkout reports applied,
   before `laneApplied` releases a command. The shadow is the pristine checkout, so every later guest
   write is an op in the lane's log, its bytes in the log's chunk store.
2. *Before a forward frame lands* (`flushWriteBackBeforeApply`, unchanged ordering and hold), the
   lane is flushed as before. For a lane **no owner follower has ever taken** (no follower attached,
   no ack ever received) the paths with an op in its log (`unfollowedGuestPaths`) are also put in
   `leaseProvisional`, which `capture(_:scope:)` withholds (`LaneCapturer.capture(withholding:)`:
   the shadow keeps the guest's entry and emits no op).
3. *When the frame has landed* (`settleGuestWritePreservation`, called right after
   `replica.receive`, with the receipt's `touched`), each withheld path whose landed digest differs
   from the guest's shadow digest (a replacement, or a deletion, either way) becomes
   `leasePreserved`; the rest are captured again at the next pass. A frame that is held, or ignored
   (a stale owner generation returns at the top of `receive`), settles nothing and preserves nothing.
   The apply echo (`noteEchoes`) is still noted, which only sets `applied`, not the shadow.
4. *Release* (`maintainGuestWritePreservation`, every tick): once a follower of the lane has its
   reset acked (`resetOpSeq == nil`), once the lane is gone, or, per path, when the guest's chunk
   bytes are no longer in the op log or on disk (an owner could not finish a reset naming them).
   After release the next capture finds the disk equal to the echo and emits nothing.

So the owner's first reset lists the path with the guest's entry, and the guest's bytes are served
from the log's chunk store exactly as for any reset.

**The owner's half.** `seedWriteBackBaseline` (async now) no longer takes every published edit as
vouched for. For each path whose newest op in the owner's session-lane log the grantor's causal stamp
(§8.15) does not cover, i.e. `requires(cursor)` with a non-zero write-back position, or `awaiting`
past `writeBackStampHoldLimit` (3 s; an `awaiting` stamp holds the attach up to that), the baseline
holds `unvouchedBaseline` (a file entry no version equals) and the path's real entry goes to
`pendingBaseline` at that op. `refreshWriteBackBaseline` moves it into the baseline once the grantor
acked the op and the owner has applied the write-back lane through the stamp, as it already did for
later edits. At the reset the replica then sees the owner's version, the guest's version and the
baseline all different, and parks the guest's. An owner deletion of the path parks the same way (the
guest's version is set aside, the deletion stays). A path the guest did not touch is unchanged: the
owner's version equals the lane's, which is not a collision whatever the baseline.

**Provenance.** The park is an ordinary write-back park: `recordLeaseParked` records lease, grantor,
session and the lane position the reset carried, and now also the owner generation
(`HydrangeaParkedEditLease.ownerGeneration`, optional, encoded only when present, so old
`parked.json` files still decode and a lease with no generation encodes as before). It appears in
`HydrangeaNode.parkedEdits()` / Parked Edits with the same row as any other write-back conflict,
discards the same way, and is listed once.

**Bounds.** The forward lane is never stalled: the preservation adds no await on the owner and no
hold; the existing `writeBackHoldLimit` (5 s) and `writeBackStampHoldLimit` (3 s) are not widened,
and the only new hold is the stamp wait at the owner's first attach, inside the same 3 s. Memory is
the guest's bytes in the lane's op log (its existing ring, 4,096 ops and 64 MiB); a preserved path
whose bytes were evicted is dropped, not served.

**Residuals.** (1) A grantor restart loses the in-memory preservation, as it loses the lane state and
the lease. (2) The condition is "no follower has ever taken this lane"; an owner that followed, was
acked, and then lapsed is covered by cursor replay within the ring, and falls back to the old
behaviour if the ring no longer reaches back. (3) A path the guest wrote before the owner's late
first follow, with an owner edit whose stamp is non-zero, parks the guest's version even when the
guest had seen the edit (safe, not lossy; the owner's first follow is rare, and parking never loses).
(4) A path withheld while the guest keeps writing it is recaptured only at release (the owner's reset
shows the version that was replaced; the later write streams after).

**Tests (Linux).** `HydrangeaLeaseP11GapMeshTests` (8): a replaced guest write is kept, then parked
with provenance (lease, grantor, session, owner generation) and the aside copy when the owner follows,
listed once through the node surface; a concurrent unpublished owner edit stays and an unreplaced
write still applies; a forward deletion keeps the guest's version while the owner's deletion stays;
write-back frames held on the wire still park (the forward lane keeps flowing); a stale-generation
frame is rejected, captures nothing, preserves nothing twice; later owner edits land inside six
virtual seconds while a version is kept and the checkout ends level with the owner's lane; a following
owner needs no preservation; the old `parked.json` record decodes. Mutation check: with
`unfollowedGuestPaths` forced empty the six preservation tests fail and the follower test passes.
The P4/P5/P8/P9 mesh suites and the four lease drills pass unchanged.

Darwin, from `hydrangea/`: `swift build -j 2` and `swift test -j 2 --no-parallel --filter
'Lease|Lane|Parked|Drill|Placement|HydrangeaWorkspacesTests|HydrangeaWorkspaceRuntimeTests|WorkspaceLeaseMessagesTests'`;
at the root: `swift build --target NucleicCore -j 2` and `swift test --filter
'NucleicLeasedWorkspacesTests|ParkedEditsModelTests'`.

### 8.18 As built: trace rings and their ingest (2026-10-20, uncommitted)

Closes §8.16's trace-ring item (§1.8 is the design). Linux only, in a scratch container
(`swift:6.3-noble`, `-j 2`, `--no-parallel`, a container-local copy with the plugin, MDM,
Linux/Darwin-engine, ToolServer and `hydrangead` targets left out). No new wire kind. **Two additive
optional keys, no corpus change:** `LeaseChannelAck.trace` (a list of `{leaseID, through}`, encoded
only when non-empty) and `WorkspaceLeaseGrant.traceThrough` (encoded only when set). `LeaseTraceBatch`
is unchanged: the ring position rides each event's own `seq` (`generation` 0, the form the wire
already pins in `event-trace.json`; the owner's producer assigns the real position when it records
the event). With the keys unset every `workspace-lease/v1` byte is the same, so the corpus was **not
regenerated** (no `HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1` run); the two keys are pinned by a
round-trip test in `HydrangeaWorkspacesTests` (`wireIsAdditive`), since a corpus vector would also
move the pinned file set in `HydrangeaProtocolTests/WorkspaceLeaseMessagesTests.swift`. `protocol-abi`
541/541 byte-identical, convergence 549 PASS / 0 DRIFT, purity 180 hits / 8 unclassified.

**The ring** (`HydrangeaWorkspaces/Lease/LeaseTraceRing.swift`, a pure value type, one per lease).
- *Bounds:* 256 events and 256 KiB of encoded events (the tail's bounds). Past either the oldest are
  dropped to make room, and the dropped run is replaced by **one loss marker**: a `gap` event
  (`deliverySink`, source `ingest`) that keeps the ring position of the last event it stands for,
  counts what it replaced (`count`, `fromMs`, `toMs`) and carries that event's placement. Later
  overflows fold into the same marker, which leads the ring and is never itself dropped, so a lost
  event is never silent. B7 reads a gap in a step's window as unknown evidence.
- *Send:* `nextChunk()` hands out unsent events in chunks of at most 64 events / 32 KiB;
  `rewind()` makes everything unacknowledged unsent again; `acknowledge(through:)` discards.
- *Adoption:* `renumber()` numbers the events afresh from 1 (the adopting lease's receiver has
  ingested nothing from it, and a run starting past the old acknowledged position would read as
  having a hole).
- *Receiver:* `LeaseTraceRing.fresh(in:after:)` drops what was ingested and sorts; a run that starts
  past `done + 1` with no leading marker gets an explicit marker of its own for the hole.

**The grantor** (`HydrangeaLeaseGrantor`, the trace section at the end of the actor and eight call
sites). `noteTrace(leaseID:events:)` (the host's feed; `HydrangeaNode.noteLeaseTrace`) takes events
for a **live** lease only, rewrites them to the lease's owner session and appends them to its ring.
`flush` emits one chunk per lease per pass **only while the sink has credit** (so a congested view
never queues unbounded trace), as `trace` event frames (never coalesced or dropped by the mux), each
batch carrying the lease's `ownerGeneration`. The ring is sent again from the acknowledged position
on a re-opened view (`attach`), after a mux resync, and when a sent run stays unacknowledged for a
heartbeat interval (the owner may not have been able to ingest it yet). `ack.trace` discards what the
owner ingested; an emptied ring stays for the lease's life so its numbering goes on. A fenced lease
keeps its ring (it is the evidence for the lease that adopts the guest) and takes no new events
(decision 7: the guest belongs to a superseded owner); every other end drops it.

**The owner's fence** (`HydrangeaLeaseBorrower` `.trace` arm and `HydrangeaNodeTrace.ingestLeaseTrace`,
`HydrangeaNode/Trace/HydrangeaNodeTrace+Lease.swift`).
- The borrower table already drops a batch whose `ownerGeneration` is not the held lease's. The
  borrower then deduplicates by ring position (`traceIngested`), records the fresh events through the
  node's trace and acknowledges **only what the trace settled** (`recorded`, or `discarded` for a
  disabled trace); a refusal is not acknowledged, so the grantor keeps the events. A run ingested
  before (a lost ack) is acknowledged again without being recorded twice.
- `ingestLeaseTrace(sessionID:ownerGeneration:events:)` refuses a batch below the generation this host
  produces the session under (`staleGeneration`, recorded nowhere, however it arrived), one above it
  (`generationNotOpen`: the context refreshes on a timer), a session this host does not own or cannot
  produce (`notOwned`), and a chain it cannot read (`unreadable`). Otherwise the producer records the
  events on this host's chain at its generation, with the grantor's host and environment attribution
  kept (the guest's `linuxVM`/`macVM` environment, `host` the grantor).
- *Placement is by event time, not arrival time.* The live step clock places an event by the steps
  open when it arrives; a lease's trace arrives later, and after a takeover to a clock that never saw
  the step. So each event is placed by the clock as of its own `atMs`: the agent events already in
  the session's trace (a followed owner's tail included, `snapshot`) are replayed on a fresh
  `HydrangeaTraceStepClock` and its window rules answer (`HydrangeaLeaseTracePlacement`).

**Adoption and B7.** At an adopting grant (`adoptTrace`, taken before the grantor's first
suspension) the fenced lease's ring becomes the new lease's, renumbered and unsent, and the grant
carries `traceThrough` (the ring's tip). The renumbered ring is held out of the flush's reach and
installed in the same step that queues the grant (no suspension between), so the events can never
be on the wire ahead of it. The events and the loss marker, if any, follow the grant on
the new lease with the new owner's generation. The adopting borrower waits for them with
`awaitAdoptedTrace` (`HydrangeaNode.awaitAdoptedLeaseTrace`): true once everything the grant promised
is in the owner's trace (at once when it promised nothing), false if the lease ends or the node
clock passes the timeout. B7's decision after that reads the interrupted step by the guest's
evidence. This ring is **not** B5's standby lane tail: `LaneFrame.traceTail` is unchanged.

| Takeover (step 1 interrupted on the guest) | B7 decision |
|---|---|
| ring held an internet connect | `ask [networkReach]`, the connect's event id as evidence |
| ring held only a worktree write and the guest's `environment` | `rerun` |
| no trace from the grantor at all | `ask [traceUnavailable]` |
| 300 clean events through a 256-event ring | `ask [traceUnavailable]` (the marker is a gap; the attach event was lost) |
| overflowed ring whose surviving tail has a connect | `ask` including `networkReach` |
| dead owner took 3 events, 2 unacknowledged | the new owner records exactly 2, no marker, and asks `networkReach` (one was a connect) |

**Found by the tests.** (1) Dropping a ring when its last event was acknowledged reset the lease's
numbering to 1, so the next events were all deduplicated away by the owner, silently. The ring is kept
for the lease's life. (2) A ring adopted after a partial acknowledgement began at a position past the
new receiver's cursor, which read as a hole and produced a false loss marker. Adoption renumbers.
(3) *An intermittent hang of the two adoption tests in whole-package runs (wave 23 verifier).* The
adopted ring went live in `traceRings` at `adoptTrace`, before the grantor's awaits (releasing the
retired lease, re-pointing the lane checkout) and before `send(.grant)`. Any input from the borrower
in that window (an `ack`, a `release`, a mux resync) kicks the view's drain, and the flush sent the
ring's trace first. The hang did not reproduce on the unfixed tree (3 whole-target runs, 1
whole-package run, 15 trace-suite runs under CPU load); the ordering was shown by a gated-release
test, not by catching the race. The owner holds no such lease until the
grant arrives, so the table dropped the batch; the ring counted it sent, and the only resend is
`resendStaleTrace` on a heartbeat interval, a tick the mesh's virtual clock never delivers, so
`awaitAdoptedTrace` (whose timeout is on the same clock) never returned. A cancelled test did not
help either: the wait's continuation did not observe cancellation. Fixed at the cause: the adopted
ring is installed with the grant (`admit`, `adoptTrace` returns it instead of installing it), pinned
by `adoptedTraceFollowsItsGrant` (red before the fix: the trace frame preceded the grant). The wait
now ends with its task (`withTaskCancellationHandler`, and a task cancelled before it registers),
and the two adoption tests wait through a real-time deadline that cancels it and fails with the
position the owner had reached, so a lost delivery fails instead of hanging the process.

**Residuals.** (1) The ring is memory only: a grantor restart (a new epoch ends the lease anyway)
loses it. (2) The owner's and the grantor's wall clocks place events: skew within the late grace
(1.5 s) of a step boundary can land an event on the neighbouring step. (3) A superseded owner keeps
refusing (not acknowledging) a ring, so the grantor resends it once per heartbeat interval until the
fence ends that lease; bounded by the ring. (4) What feeds `noteLeaseTrace` on a real grantor, the
gate coordinator's events for the leased guest with `environment = linuxVM/macVM` and the guest's
`environment` event, is the app's composition (§8.16, App).

**Tests (Linux).** `LeaseTraceRingTests` (HydrangeaWorkspacesTests, 13): numbering, chunking, ack,
rewind, overflow by count and by bytes, folding into one marker, an oversize event, the marker's
acknowledgement, the receiver's dedupe and explicit holes, renumbering, the additive wire keys.
`HydrangeaLeaseTraceRingTests` (HydrangeaNodeTests, on the lease fake mesh, 13): delivery and
acknowledgement; an unknown lease and an empty batch; a dropped connection and resync returning all
five undelivered events once and in order; 300 events through the cap delivering the marker (count
45) and the newest 255; a fenced lease taking no trace; the ingest's fence (stale, ahead, not owned,
disabled) against a real `HydrangeaNodeTrace`; placement by event time after the turn ended; the
takeovers above through adoption into B7's real evaluator. Mutation checks: skipping the generation
compare fails the fence test; ignoring `ack.trace` fails every drain assertion and the
partial-delivery test. `Lease|Trace|Redo|WorkspaceLeaseMessages|Drill` filtered: 430 tests in 71
suites pass.

Darwin, from `hydrangea/`: `swift build -j 2` and `swift test -j 2 --no-parallel --filter
'Lease|Trace|Redo|WorkspaceLeaseMessages'`.

### 8.19 As built: the byte-stream port (2026-10-20, uncommitted)

Closes §8.16's byte-stream item (§8.8 is the requirement). Linux only, in a scratch container. **The
framing needed no change**: the lease channel already carried output as `(stream, byte offset,
blob)` and stdin as `(byte offset, eof, blob)`, and the ring, the assembler and the pump already
counted bytes, so the only line-oriented layer was `ProcessHandle` and the two pumps over it. The
one wire addition is for stdin recovery after a dropped connection (below): an additive optional
`LeaseHeartbeat.stdin`, absent unless a command is running, so `workspace-lease/v1` and
`protocol-abi` (541/541) are byte-identical and no vector was regenerated (the key is pinned by
`LeaseStdinPositionWireTests`; say if you want a corpus vector, which lives in
`HydrangeaProtocolTests`).

**The port** (`HydrangeaWorkspaces/Process/ProcessHandle.swift`). Four additive requirements, each
with a default, so every existing conformer (the app's `MacVMExecChannel`, the Windows
`WslcProcessHandle`, the host child process and every test fake) compiles and behaves as before:
- `hasByteStreams` (default false): the byte port is native.
- `stdoutBytes` / `stderrBytes`: the process's output exactly as written, in whatever chunks the pipe
  delivered, never an empty chunk.
- `writeBytes(_:)`: stdin exactly as given, no framing.

**The line API is an adapter**, in both directions.
- *Bytes to lines* for a byte-native handle: `ProcessLineAdapter` (made once, so every read of
  `stdoutLines` is the same stream) over `ProcessLineFramer`, the host child's framing (split at LF,
  the unterminated tail delivered at the end), with an option to trim a CR before the LF. The Darwin
  handle keeps the trim it always had; the borrower's and the Linux handles do not trim.
- *Lines to bytes* for a line-only handle: the default `stdoutBytes` puts a newline after every line
  (lossy only in that an unterminated last line gains one), and the default `writeBytes` writes
  complete lines and an unterminated tail as a line of its own. `ProcessLineStdin` is the stateful
  version that holds a fragment until its newline or EOF, which the grantor uses for a line-only
  command so a stdin written in pieces still reaches it as the lines it makes.

**Native handles.** `MicroVMProcessHandle` (the writer is now `MicroVMOutputWriter`: raw chunks,
no splitting; `MicroVMStdin.write` is raw, `send` still adds its newline), `HostKernelExecProcess`
(its pump yields each `read`'s bytes; `writeBytes` writes them to the pipe) and
`ContainerizedProcessHandle` (`StreamWriter(_, framing: .bytes)`; `StreamWriter(continuation)` and
`StreamReader.send` stay line-framed by default, which `ContainerSandboxTests` pins). The two engines'
`exec()` pass `stdoutBytes:`/`stderrBytes:` and the byte writers; their E1 observation hooks are
untouched. A Darwin host notice (`appendNotice`) ends the guest's unterminated tail with a newline and
is a line of its own, as it was in line framing.

**The pumps.**
- *Grantor output* (`pumpOutput`): reads `stdoutBytes`/`stderrBytes` and appends each chunk to the
  ring, whole: a chunk larger than the ring's room is fed in as acknowledgements free space (a slice,
  not a copy), nothing is added or joined at a newline. A line-only command gets its newline from the
  default byte view, so the existing tests are unchanged.
- *Grantor stdin* (`deliverToProcess`): dedupes by offset as before, then `writeBytes(fresh)` for a
  byte-native command, or `ProcessLineStdin` for a line-only one. EOF flushes a held fragment (line
  only) and closes.
- *Borrower* (`HydrangeaLeaseRemoteProcess`): byte-native. `deliver` yields the assembler's new bytes
  untouched (no line buffer, no tail at completion); `writeLine` is `writeBytes(line + LF)`;
  `writeBytes` takes the next offsets and queues the inputs together, **in chunks of at most 256 KiB**
  (an input blob over `LiveViewLimits.maxInputBlobBytes`, 1 MiB, closes the view, which a multi-
  megabyte stdin write would have hit).
- *Stdin recovery.* The borrower's stdin inputs carry offsets, but an input sent as a view dies went
  nowhere, and the grantor refuses a gap, so everything after it was dropped for the rest of the
  command (shown first in a scratch test: `in-1` arrived, `in-2` and `in-3` never did). The
  grantor's heartbeat now carries `stdin: [LeaseStdinPosition]` (lease, exec, bytes applied in order,
  whether it closed stdin) for each of the borrower's started, running commands; a command held at
  its lane barrier says nothing, since its input waits on the grantor. The borrower keeps the stdin
  it sent (at most 16 MiB per command) until a position covers it; a short position makes it send the
  rest again from the exact byte, and the end of stdin if that is missing. A heartbeat leads every
  re-opened view, so recovery is immediate on a reconnect, and the periodic one repairs the rest.
  `closeStdin` no longer ends the borrower's input queue (that is what stopped a resend and, as a
  side effect, dropped any signal sent after it); completion and failure do.
- *The ring* needed no logic change: offsets were bytes. Its header says so, and tests pin it.
- *Resync and reconnect* resume at the exact acknowledged byte offset (the pump rewinds each ring to the
  borrower's acknowledgement and leads with a `replace`; the assembler drops the overlap).

**Tests (Linux, 40 new).**
- `ProcessByteStreamTests` (HydrangeaWorkspacesTests, 11): the line-only default both ways, a
  fragment held for its newline, no newline / NUL / CRLF exact, the CR trim option, the line view
  memoized, the tail flushed at close, a failure propagated, 3 MiB random chunks (the bytes rejoin
  from the lines), the framer across chunk boundaries.
- `LeaseExecRingByteTests` (5): chunks cut at any byte reassemble exactly, an overlapping resend,
  resync resuming at the acknowledged byte mid-line, 3 MiB across a 512 KiB ring with a lost frame
  every 20th and resyncs, independent stream offsets.
- `HydrangeaLeaseByteStreamTests` (HydrangeaNodeTests, on the lease fake mesh, 12): byte-exact stdout
  and stderr (NUL, CRLF, no final newline), the line adapter at the borrower, a resync between two
  halves of a line, 3 MiB through repeated resyncs, a single 9 MiB chunk through the 8 MiB ring, the
  tail at stream close, byte-exact stdin in pieces, 2 MiB of stdin in input-sized chunks, a line-only
  command still getting whole lines and held fragments and a newline per output line, stdin written
  as the connection drops (and what follows it not refused as a gap), and a dropped connection with
  output and stdin resuming at the exact byte offsets. `FakeLeaseProcess` gained an opt-in
  byte-native mode (`FakeLeaseServing(byteStreams: true)`); the default is the old line fake.
- `HydrangeaLeaseStdinResendTests` (3): a short position sends the rest again from the exact byte
  (mid-chunk) and the end of stdin; a complete position sends nothing, or only the missing end; a held
  position frees what it covers. `LeaseStdinPositionWireTests` (2): the heartbeat key is additive.
- `ProcessByteStreamLinuxTests` (HydrangeaWorkspacesLinuxTests, 6): the host-kernel exec over real
  pipes (output with NUL/CRLF/no final newline, the line adapter, stdin pieces, 3 MiB round trip
  through `cat`, a closed stdin refusing bytes) and the micro-VM writer and stdin.
- `WorkspaceByteStreamRuntimeTests` (HydrangeaWorkspaceRuntimeTests, 1): the mesh provider hands the
  borrower's byte-native handle back unchanged and `WorkspaceCommandCompletion` still reads its note.
  `WorkspaceExecAdapterTests` is unchanged and passes.
- Mutation check (scratch copy only): adding a newline in the output pump and forcing the line path
  on stdin fails nine of the eleven mesh tests (the other two are the line adapter and the line-only
  stdin, which the mutation leaves true).
- `Lease|Process|WorkspaceExec|WorkspaceRecovery|WorkspaceRunSupervision|HostKernel|MicroVM|Drill|Redo|
  WorkspaceLeaseMessages|WorkspaceVM|WorkspaceEngine|ContainerWorkspaceManager|WorkspaceHost|
  WorkspaceTrace|Hydrangead|JSONRPC|AgentProcessHost|ProtocolABI|Fixture`: 653 tests in 132 suites
  pass. Convergence 549 PASS / 0 DRIFT, purity 180 hits / 8 unclassified, protocol-abi 541/541.

**Residuals.** (1) The Windows `WslcProcessHandle` and the app's `MacVMExecChannel` stay line-only
(defaults), so a lease served from them is line-exact, not byte-exact, until each is ported.
(2) Signals share the borrower's input queue with stdin and are not sent again: a signal sent as a
view dies can be lost (the heartbeat repairs stdin, not signals). (3) A resend can duplicate input
still in flight when a heartbeat is built; the grantor deduplicates by offset, so only traffic is
spent. (4) Darwin is not run: `ContainerizedProcessHandle`, `StreamWriter` and the engine call sites
type-check by inspection only, and the root `NucleicCore` type-check is deferred to the integrated
verifier.

Darwin, from `hydrangea/`: `swift build -j 2` and `swift test -j 2 --no-parallel --filter
'Lease|Process|WorkspaceExec'`; at the root: `swift build --target NucleicCore -j 2` and `swift test
--filter ContainerSandboxTests` (the line-framing pins).

### 8.20 As built: the app items, settings to viewer (2026-10-21, uncommitted)

Closes §8.16's **App** item except what its list now keeps open. Linux only, in a scratch container
(`swift:6.3-noble`, `-j 2`, `--no-parallel`, a container-local copy of `hydrangea/`); the Darwin-only
app code (Settings and Mesh Viewer views, `AppStore`, the platform tools) is parse-checked
(`swiftc -parse`), and its pure settings and viewer model file type-checks against the built SDK.
**Wire:** no new kind and no new key; `workspace-lease/v1` gained three vectors for keys that
landed in §8.18–§8.19 without one (below). `protocol-abi` 541/541 byte-identical, convergence 549
PASS / 0 DRIFT, purity 180 hits / 8 unclassified.

**Settings (`NucleicCore/Settings/WorkspaceLeaseSettings.swift`, SDK `WorkspaceLeasePolicy.swift`).**
Two consents per workspace class, both **off by default** (owner's ruling for this slice; decision 4
above had serving on for the same account's devices, which this does not do): *Lend* (this Mac serves
the class) and *Borrow* (this Mac's chats may use another device's workspace of it). The classes the
pane offers are a scratch container, a Linux VM and a macOS VM (a session or control container is the
agent's own runtime, a run lease). They live in `UserDefaults` (`nucleic.leases.serve.<class>`,
`nucleic.leases.borrow.<class>`, optional ceilings `nucleic.leases.serve.maxCPUs`/`maxMemoryGiB`) and
the Settings ▸ Hydrangea ▸ Devices pane has a "Shared workspaces" section with a checkbox pair per
class. The earlier global kill switch `nucleic.leases.borrow` (on unless turned off) is kept as the
**master** over the per-class borrow switches. The SDK holds the meaning, not the storage:
`WorkspaceLeaseServePolicy` (classes plus resource ceilings) and `WorkspaceLeaseBorrowPolicy`, both
refusing `host`.
- *Lend takes effect at launch, off at once.* The node's served set (`Configuration.leaseServing`,
  hence `leasable` on the presence card and `canServeWorkspaceLeases` in the Welcome) is read when
  the node is built, so turning a class **on** applies after a relaunch (the pane says so). The
  resolver reads the live setting per offer, so turning one **off** refuses the next offer
  `servingDisabled` at once; leases already granted run to their end.
- *Borrow is per class, not yet per project.* §3.3 says per project; the project model is outside
  this slice, so a session whose project opts out of resuscitation still borrows nothing (the earlier
  rule) and the per-project switch is on the open list.

**The two resolvers.**
- *Grantor:* `PolicyWorkspaceLeaseSpecResolver: WorkspaceLeaseSpecResolver` turns the portable
  request into a real spec: refuse an unknown or `host` class `unsupportedClass`, a class the
  policy does not serve `servingDisabled`, an acceptable-architecture list with no native match (or
  an emulated one the request did not allow) `unsupportedArchitecture` (`aarch64`/`arm64` and
  `amd64`/`x86_64` compare equal); then build a `ContainerSpec` or `VMSpec` named
  `WorkspaceLeaseNaming.hostedName` (`lease-<owner short>-<logical name>`, stable across an adoption,
  distinct from anything the grantor runs for itself, a safe token for a VM clone directory), with
  the host's default image, account and idle timeout (`Defaults`), the request's resources clamped
  to the ceilings, no mounts (the server mounts the lane checkout at `guestWorktreePath`), and the
  guest user for a container only.
- *Borrower:* `WorkspaceLeaseOfferBuilder` turns a session's own `WorkspaceSpec` (container **or VM**)
  into the portable offer under the borrow policy, and throws `servingDisabled` for a class the
  policy does not allow before anything is sent. `AppStore.leaseOffer` is now a few lines over it.

**Wiring (`AppStore+HydrangeaNode.swift`, separate functions).** `leaseServedClasses()` (the classes
Settings turned on that this Mac can run: a container manager for containers, a supported VM
service for guests), `leaseServingDelegate()` (a `WorkspaceLeaseServer` over `NucleicContainerExecProvider`
and the workspace host's VM provider, resolving through `HydrangeaHostedLeaseResolver`, which also
notes which of this Mac's guests now serves whose lease), and two lines in `hydrangeaNodeForStart`
(`configuration.leaseServing`, `delegates.workspaceLeases`). A Mac that lends nothing builds no
delegate and stays a plain borrower.

**VM exec through the leased router.** `NucleicToolEndpoint`'s leased-exec seam gained a VM variant
beside the container one (`LeasedVMExec`, `LeasedVMExecRouter`, `installVM`/`vmRouter`, bound next to
`bindLeasedContainerExec`); `NucleicLeasedWorkspaces.routeVM` shares the lease table and the tail of
`route` with the container path (a VM lease is keyed `vm:<name>`, so a VM and a container of one name
never share one). `mac_vm_exec`/`linux_vm_exec` consult it before booting anything and again when
the boot is refused for the VM cap (`MacVMError.concurrencyLimit`, so a full Mac asks a lender
instead of failing). `AppStore.shouldLeaseVMExec` leases when the class is borrowable and this Mac
was turned away for capacity, cannot run VMs, or is under high memory pressure. A leased command is
run as `["/bin/zsh","-c",cmd]` (macOS) or `["/bin/sh","-c",cmd]` (Linux) on the checkout mounted at
the owner's worktree path, its output collected and capped like `host_exec`, bounded by the same
deadline, tracked for Stop, and carrying the lease's completion note. A **long-running** VM command
is never leased (a detached process outlives the call and stays with the VM that started it). The
computer-use tools, the shell-event drain and the VM console stay with a VM on this Mac.

**The trace feed (grantor).** `LeaseGuestTraceTap` (SDK, `HydrangeaWorkspaces/Lease/LeaseGuestTrace.swift`)
is what the gate tap calls for a leased guest. `AppStore.hydrangeaGateEventsDidArrive` hands each batch
to the process's tap, which returns the events of containers it does not host (the host's own trace
as before) and sends a hosted guest's, mapped, to `HydrangeaNode.noteLeaseTrace` (the lease's ring,
§8.18); `feedHydrangeaTrace(environmentChange:)` hands a hosted guest's `environment` (its coverage,
gate text and roots, with the checkout's guest path as the worktree) to the same tap.
- *Mapping.* Exec, write, credential read and connect become `processExec`, `fileWrite`,
  `credentialRead`, `networkConnect` (a mount and an unknown kind are left out), filed under the
  **lease owner's session**, `source kernel`, with the grantor as the observing host, the guest's
  own environment (`container`/`linuxVM`/`macVM`, id the hosted name) and the gate's sequence and
  generation. The owner places each event by its time on its step clock. A write under the checkout
  is `worktree`, any other absolute path `containerLocal` (the guest's disk, gone with it), a relative
  one `unknown`; a connect to loopback is `loopback`, to a unix socket `unix`, any other address
  `unknown`, which B7 reads as reaching the network (the conservative side).
- *The environment leads.* The tap remembers the guest's last `environment` and sends it ahead of
  the lease's next events until the feed has accepted it for that lease (`noteLeaseTrace` answers
  false for a lease that is not live yet, and a guest comes up before its grant is out), so B7
  always reads the guest's coverage next to its evidence. A new lease on the same guest (an
  adoption) gets it again. Delivery is one queue, so order holds and an environment is not repeated.
- *Scope of the evidence.* Only a container has a kernel gate. A leased VM's guest has no gate on the
  grantor yet, so its environment event exists only if something reports one and its commands'
  evidence is not in the ring; a VM lease therefore reads as unobserved to B7 (`ask`), never as clean.
  That is the honest default and the open VM-evidence item.

**Viewer.** `HydrangeaNode.leaseDiagnostics()` (new `HydrangeaNode+LeaseDiagnostics.swift`, read-only)
lists the leases the node holds (grantor, borrower, session, class, kind, architecture, grant time)
and the ones it serves, with each one's parked-edit count from the lane service's lease-parked
records and the node's unanswered offer count. The Mesh Viewer's **Workspace leases** section
(`Panels/MeshViewer/HydrangeaLeasesSection.swift`, one mount line in the viewer) shows them with the
wording of `WorkspaceLeaseViewerModel` ("from Desk Mac · run · arm64", "Warm, awaiting adoption",
"2 parked edits"), and nothing at all on an idle Mac. *Limit:* the grantor's table is private to
`HydrangeaLeaseGrantor`, so the served list is built from its lane bookkeeping and shows only leases
over a session checkout (no class on those rows); a command-only lease without a worktree is not
listed. A `servedLeases()` accessor on the grantor closes it.

**Corpus.** `workspace-lease/v1` gained `input-ack-trace.json` (`LeaseChannelAck.trace`),
`event-heartbeat-stdin.json` (`LeaseHeartbeat.stdin`) and `event-grant-trace-through.json`
(`WorkspaceLeaseGrant.traceThrough`), regenerated with `HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1`.
Every earlier vector is byte-identical (checked file by file against the checked-in bytes);
`WorkspaceLeaseMessagesTests` pins the larger file set, the type coverage and, in
`lateAdditiveKeysArePinned`, that each key is on exactly its own vector and absent from the plain
form beside it.

**Tests (Linux).** `WorkspaceLeasePolicyTests` (HydrangeaWorkspacesTests, 10: defaults off, the
borrow refusal per class, the container and VM offers with no host path, the resolver's refusal table,
the live policy, the architecture table, clamped resolution of a container and of a VM, the hosted
name), `LeaseGuestTraceTests` (5: scope table, shape, connect table, routing, environment retry),
`HydrangeaLeaseGateTapTests` (HydrangeaNodeTests, on the lease fake mesh, 3: the owner receives the
guest's environment with its coverage then the mapped events in order under the lease's generation; an
environment sent before the lease is live goes out with the next events once; an unhosted guest or an
ended lease takes nothing) and `HydrangeaLeaseDiagnosticsTests` (2); app tests in
`Tests/NucleicCoreTests/LeaseSettingsAndRoutingTests.swift` (settings defaults, per class, the borrow
refusal, the master switch, ceilings, the pane's entries, VM routing through a fake client incl. fall
back and the capacity-refused decision, the endpoint seam, the viewer rows) parse but are not run
here. `Lease|WorkspaceLeaseMessages|HydrangeaWorkspacesTests|HydrangeaWorkspaceRuntimeTests` filtered:
397 tests in 72 suites; the only failures were the P11 sibling's vector `input-run-resume.json` not
yet generated. The P11 sibling's in-flight test files were left out of the scratch copy.

Darwin, from `hydrangea/`: `swift build -j 2` and `swift test -j 2 --no-parallel --filter
'Lease|WorkspaceLeaseMessages|HydrangeaWorkspacesTests'`; at the root: `swift build --target
NucleicCore -j 2`, `swift build --target NucleicApp -j 2` and `swift test --filter
'LeaseSettingsAndRoutingTests|NucleicLeasedWorkspacesTests|HydrangeaMeshViewerDataSourceTests'`.

### 8.21 As built: P11 run leases (2026-10-21, uncommitted)

A run is still a `.run` workspace hold, with the original owner and generation. The grantor's
`WorkspaceLeaseServer` acquires the prepared checkout exactly as for exec, then dispatches the
optional `LeaseExecRequest.run` through `WorkspaceRunBackendFactory`. The node's tables admit one
backend run for that lease, recognize the same exec ID after reconnect, and refuse a second run
or unrelated command on it. `WorkspaceRunLeaseExec` launches only through the held local provider;
every launch has `WorkspaceExecAttribution(sessionID: lease.owner)`. No host-shell fallback is
possible through the kit's `AgentBackendHost.leasingRun` launcher.

**Carriage.** No new `ClientMsg`, `HostMsg`, lease input or lease event kind. The only optional wire
key is `LeaseExecRequest.run`, holding a backend ID and portable `RunLeaseSpecification` (prompt,
model, effort, approval policy, optional native resume ID, environment and arguments). Host-only
run extensions stay on the owner. The run's stdout/stdin carry `LeaseStreamControl`: eight magic/
version bytes, a four-byte big-endian length, then JSON, bounded to 4 MiB per envelope. Framing is
selected by the run payload, never by sniffing ordinary exec output. Existing byte offsets include
the headers, so reconnect resumes partial envelopes without replaying events or tool calls.
Grantor output uses a one-slot handoff ahead of the existing exec ring; a full ring back-pressures
the backend event consumer. Duplex RPC is limited to 64 pending/in-flight calls per direction;
responses can arrive while a callback or approval is blocked. Cancellation and lease loss close
pending calls and the grantor listener. The trace ring and byte-stream implementations remain intact.

**Tools and approvals.** `RunLeaseToolEndpoint` is the grantor's local HTTP/Unix listener. It leases
from `RunLeaseToolOwner`, which uses the owner's locally supplied `ToolEndpointRequest`, endpoint,
and approval broker. The grantor cannot select another session, tool grants or endpoint token by
sending a request body. MCP and hook requests tunnel to the owner's ordinary endpoint dispatcher;
the local listener uses a separate token and rebases owner-local URLs and token references to its
own address. Permission/pre-tool callbacks return to the backend; its `RunLeaseApprovalProxy`
suspends on a card in the owner's broker. Registered host tools, knowledge, and policy remain on
the owner. A Unix-socket test probes the complete listener → lease peer → owner endpoint path,
checks `isListening`, calls an owner-only tool, rejects a wrong bearer token, and answers a native
permission card on the owner.

**Events and lifetime.** `MeshWorkspaceExecProvider.run` returns `WorkspaceRunLease.events`; its
caller feeds the normal owner transcript writer, which remains the authority for canonical sequence
numbers. Events are validated against the held session. A terminal `runFinished` and its ordered
suffix wait for the exec's exit/write-back fence, so a session cannot look completed ahead of its
files. Backend failure notifications also wait for that fence before ending the stream. The owner
then releases the lease and endpoint. Existing lane parking, causal stamps and
P11-gap preservation are reused. A grantor restart produces the existing `.lost(...,
.grantorRestarted)` and fails the stream; transport never reruns the backend. B7 reads the existing
trace evidence (the mesh test records an internet connect before restart and B7 asks with
`networkReach`). No grantor-side durable session or transcript is created.

**Host composition.** The new `HydrangeadRunLeaseFactory` builds all nine plugin IDs through the
daemon's per-session `HydrangeadBackendHostFactory`. It preserves that host's credentials (also
on the container launch path) and policy while replacing the workspace launcher, approval broker
and endpoint. `configureRunLeases(on:settings:guestBridgePort:)` installs it on a lease server.
A run-capable resolver must supply the grantor's provisioned agent home and a relayed `control`
socket; the daemon factory refuses a missing channel or non-container specification. The guest
bridge port is host configuration, not a new SDK constant. Native resume uses the selected
grantor's staged native files; this slice does not move native state from an unrelated grantor.
The app's additive `startLeasedAgentRun` uses its existing offer/placement policy, owner generation,
endpoint and broker, with `NucleicToolEndpoint.acceptRunLease` dispatching to that lease's loopback
server. Per the supervisor's scope decision, automatic backend selection and its UI are not changed.
The default daemon startup does not enable workspace lending; its embedder installs the run server.

**Fixtures.** Deliberately regenerated in the scratch copy using
`HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1 swift test -j 2 --no-parallel --filter WorkspaceLeaseMessagesTests`.
The new `input-run.json` and `input-run-resume.json` were copied back. Existing vectors are unchanged; the composition sibling's
three vectors for earlier optional keys remain separate. The resulting corpus has 21 files including
README. The protocol-abi corpus is untouched.

**Validation.** The full Hydrangea package builds on Linux, with no manifest target removal or test
source patches. Final focused validation: 32 tests / 10 suites pass, including the fake-mesh run,
owner-only tool, native approval, ordered reconnect, restart/B7, actual write-back, ordinary exec
bytes containing run magic, framing failures, single-run admission, cancellation, portable fixed
policy/resume, daemon constructors, and terminal-event/backend-error write-back fences. The broad
requested filter ran 549 tests / 113 suites with four issues in three existing tests: the drill's
wall-clock limit, the gate-tap event count/order, and L1's applied-ref timing. All three passed in
the final targeted rerun above; the full broad run is not claimed green. A separate fixture check
without the regeneration flag passed all 13 tests. Convergence is 549 PASS / 0 DRIFT, protocol-abi
541/541 byte-identical, and purity 180 hits / 8 unclassified, with no stale entries. All builds/tests use a
`swift:6.3-noble` scratch container, container-local sources, `-j 2`, `--no-parallel`.

Darwin remains unrun (no VM or host execution authorized). From `hydrangea/`:
`swift build -j 2` and `swift test -j 2 --no-parallel --filter 'Lease|Run|Lane|Parked|WorkspaceLeaseMessages'`.
From the repository root: `swift build --target NucleicCore -j 2`.

### 8.22 As built: per-project borrow, servedLeases, VM-guest launcher evidence, host provisioning (2026-10-24, committed on dev: 3ec554ae6, 6da523d63, 72be88006, 5e1912b94)

Closes the §8.16 and §8.20 items that were left open, except the residuals named at the end. Wire:
no new kind and no new key; `hydrangead-control/v1` and `workspace-lease/v1` are unchanged.

- **Per-project borrow (3ec554ae6, §3.3).** `WorkspaceLeaseSettings.projectBorrows(_:in:)` and
  `setProjectBorrows(_:_:in:)` over `nucleic.leases.borrow.project.<projectID>` (absent = on; off
  writes `false`): a per-Mac `UserDefaults` setting like automatic failover, not a project field (no
  GRDB migration). All three borrower paths honour it: `leaseOffer` throws `servingDisabled` before
  anything is sent, and `shouldLeaseContainerExec` / `shouldLeaseVMExec` return false for an
  opted-out project even when this Mac cannot run the class (no local owner for the session's
  namespace = on). The project sheet carries "Let this project's chats use other devices'
  workspaces" under the resuscitation toggle. **Owner decision 2026-10-23: keep both checks;** the
  resuscitation opt-out still implies no borrowing (`leaseCandidates`' `standbySessions()` lookup).
- **`servedLeases()` (6da523d63).** `HydrangeaLeaseGrantor.servedLeases()` returns every
  grantor-table entry sorted by `grantedAt` (lease id as tie-break) as `HydrangeaServedLease` (lease,
  session, borrower, state, `runningCount`, `hasLane`; `.active` and `.orphaned` read as active,
  `.fenced` as warm for adoption); `leaseDiagnostics` maps it to full rows, so a command-only lease
  now appears with its class, kind, architecture and grant time. Parked counts and held rows are
  unchanged; the optional `.orphaned` viewer wording is not added.
- **VM-guest launcher evidence (72be88006).** A leased VM has no gate, so B7 read it as unobserved.
  `LeaseGuestTraceTap` gains a `LeaseGuestObservation` port and `ingest(observations:forGuest:)`
  (source `shell`, never `kernel`; an exit becomes a `shellCommand` with code and duration, a write a
  `fileWrite`, a connect follows the gate's address rules), and `host(guest:as:)` declares a
  launcher-level **shellOnly** environment for a Linux or macOS VM, so B7 sees that a write happened
  but never that none did, and keeps asking for `networkReach`. `WorkspaceLeaseServer` takes an
  optional `observe` closure and reports an exec's start after the provider returns and its exit when
  `wait()` returns (`ObservedExecHandle`, exit reported once); the run path is untouched. The app's
  hosted-lease resolver notes hosted VMs by name and passes `observe` into the shared
  `HydrangeaLeaseGuestTaps.shared.tap` (never a second `leaseGuestTraceTap()` call). **Also fixed:**
  the tap's `ingest(gateEvents:)` called `traceEvents` without coverage, so a fully covered leased
  guest still read as no facets and B7 asked; it now passes the remembered environment's coverage.
  Tests: `LeaseGuestTraceTests` +7, `HydrangeaLeaseVMGuestTraceTests` 5.
- **Host provisioning for run leases (5e1912b94; D1 plan §5).** `HydrangeadConfiguration.leases`
  `{ serve: [WorkspaceClass] = [], guestBridgePort, servesRuns = false }`; with `serve` non-empty the
  daemon builds a `WorkspaceLeaseServer` over its container provider with the
  `PolicyWorkspaceLeaseSpecResolver`, wrapped when `servesRuns` in `RunWorkspaceLeaseSpecResolver`
  (HydrangeaWorkspaces), which adds the relayed control socket at
  `<runtimeDirectory>/ws/<name>.sock` (`sun_path` under 104 bytes or refused) and the agent-home
  staging paths, refuses a VM run (`unsupportedClass`), and installs `configureRunLeases`. **Owner
  decision 2026-10-23: lending is daemon opt-in only; the app grantor never serves runs; no app UI.**
  A default config lends nothing.

**Residuals.** The guest-agent feed and the kernel facets for VM leases wait for D4+M3 (a leased VM
stays shellOnly, never covered, until then). The offer carries no run/exec kind (the `isRun`
predicate defaults to true; a borrower-side run marker is the seam and a protocol change). Still
open from §8.16: the VM Monitor rows, the transcript spill note and per-peer
`canServeWorkspaceLeases`.

Tests: Linux `HydrangeaLeaseDiagnostics|Lease` 268 tests in 62 suites; the lease filters 767/768 with
the one failure a `HydrangeaLeaseTraceRing` load flake that passes alone; purity 180/8; convergence
549/0. Darwin (owner's Mac): the SDK and lease filters pass and two consecutive full `make test` runs
pass with zero failures.
