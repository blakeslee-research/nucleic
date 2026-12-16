# Hydrangea C3: the trace model

Status: **plan, 2026-10-13; T1–T3, N1–N6, A1 and A2 landed 2026-10-14 (N2–N4 are committed as 4c017d583; the rest is uncommitted). Open: A3 (gate projection for evidence), A4 (the viewer), A5, A6 and G1. A6's session-scoped broker reads built 2026-10-19 (see A6).** Implementation plan for item C3 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md):

> `HydrangeaTrace` events: agent step, shell command (`hydrashell-observe`), process exec, file
> write, network connect, credential read. Each is attributed to a session and a step (A4's step
> marks correlated with gate cgroup subjects). Stored durably as a sealed, replicated shard stream,
> so the recorded session covers what the agent did. Query API for the viewers; the `nash_event`
> GRDB table moves into the node's store. The guest's DNS answers are captured (`vminitd`/resolver
> hook), so a connect reads as a hostname, not an IP.

C3 feeds two later items:
- **B7 (redo policy):** "Classify the interrupted step from its trace slice: network access or
  writes outside the worktree mean ask; anything else is re-run."
- **C4 (coverage of every host type):** every new capture source (KVM microVMs, the Hyper-V utility
  VM, Endpoint Security in macOS VM guests) feeds this model and reports its coverage through it.

**Ordering.** The owner placed C1 (workspace engines into the SDK) before C3. This plan keeps that
order only for **engine-side capture**. The model, storage, app-side ingestion, query API and
viewer do not depend on where the engines live, so they can land first. §7 marks each task.

Ground rules, all already in force:
- **SDK code lives only under `hydrangea/`.** The Phase 8 cutover has landed, so there are no app
  twins.
- **Wire changes follow the additive recipe** ([HYDRANGEA_RUNNER §11.4](../../docs/HYDRANGEA_RUNNER.md)).
  - The frozen `protocol-abi` corpora (264 files per tree) gain no files.
  - New encodings get their own corpus, as `runtime-checkpoint/` did for A4.
- **The purity gate applies** ([SDK_DESIGN §10.9](HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate),
  `tools/hydrangea-purity/check.py`).
  - It is a lint on Nucleic product stems, not a Foundation-only rule.
  - Trace code says "lock identity" and "shared subject", never the product name of the feature
    that creates one.
- **Portability:** `HydrangeaProtocol`, the new `HydrangeaTrace` target and `HydrangeaNode` must
  build and test on Linux.

---

## 0. What exists today (survey, 2026-10-13)

**Kernel gate (C2/G3).** App-side, and inert until the pins flip.
- **Records.** `hydrangeaos_gate` (`hydrangea/os/kernel/hydrangeaos_gate/`) reports `EXEC`,
  `WRITE`, `READ` (credential report rules only), `CONNECT` and `MOUNT` as fixed records.
  - Each record carries `seq`, `subject_id`, `cgroup_id`, `dropped`, `pid` (init-ns tgid), `type`,
    `action`, `aux` (write op or port), `comm[16]` and `path[256]`.
  - There is **no timestamp and no parent pid**.
  - The ring holds 16384 records (5 MiB; it held 2048 until OPT-0.3, 2026-12-09, commit `729e61694`). On overflow it drops the oldest and bumps `dropped`.
- **What is reported.**
  - Ordinary allowed writes are reported **only under a root**. Today the roots are the member
    sessions' worktrees and git dirs (`HydrangeaGateProjection.plan`).
  - Denials and would-denies are reported everywhere.
  - No report-R (credential) rules are projected yet, so `credentialRead` never fires.
- **Connects.** `CONNECT` is observe-only. The address is formatted as text (`tcp4 1.2.3.4:443`,
  `tcp6 [..]:p`, `unix`, `af=N`). Unconnected UDP `sendto` is not hooked.
- **Subjects are per lock identity, not per session** (`HydrangeaGateSubject.id(for:)`).
  - A worker writing under its supervisor's locks shares the supervisor's subject, so its events
    attribute to the supervisor.
  - The raw event's `cgroupID` is per exec, but `HydrangeaGateEvent` drops it.
  - The host has no cgroup→exec map: vminitd registers `cgroup_id → subject_id` itself (vendored
    patch #21).
- **Delivery.**
  - `HydrangeaGateCoordinator.deliver` stamps host receive time and yields to
    `HydrangeaGateEventSink`, which keeps the newest 64 batches and counts drops.
  - `AppStore.hydrangeaGateEventsDidArrive` logs `GATEEVENT` lines, then calls
    `HydrashellEventLog.recordKernelGate`. That files the rows as the `kernel` kind under
    `HydrashellEnvironment.container(name:)`.
  - Events with no session are dropped.

**Shell observation.**
- **One seam.** `AppStore.observeShellEvents(sessionID:calls:)` receives every hydrashell batch:
  agent container, host, and the macOS and Linux VM drains. It records into `HydrashellEventLog`
  first, then routes each call.
- **`HydrashellEventLog`** (`@MainActor`) keeps a per-session ring and flushes to the durable
  `nash_event` table through `HydrashellEventPersisting`.
  - Retention is 5,000 rows per session plus a 64 MiB global preview budget.
  - `launch_id` keeps a run from re-hydrating its own rows.
  - Previews arrive already redacted from `hydrashell-observe`, capped at 64 KB.
- **Frozen spellings:**
  - table `nash_event`, migration `v35-nash-event`, index `idx_nash_event_session`;
  - PanelKind raw value `nashViewer`;
  - the `details` JSON case labels: `command`, `directory`, `environment`, `redirect`,
    `substitution`, `pipe`, `fallback`, `dropped`, `policy`, `kernel`.
- **App-scoped origins** (`buildrun:<projectID>`) are stored in the same table, under synthetic ids
  that no session row exists for.
- **The runtime port** already carries shell events untyped: `ShellObservation { event: JSONValue }`
  (`HydrangeaRuntime/Host/ToolEndpoint.swift`), with the note "a later item types it". C3 is that
  item.

**Step marks (A4).** Behind default-off flags.
- `AgentEvent.Kind.stepStarted(StepStarted)` and `.stepCompleted(StepCompleted)` carry:
  - `stepIndex`, 0-based per turn;
  - `toolCallID?` and `toolName?`;
  - on completion, `durability`: a `StepDurabilityMarker` (`claudeJSONL` or `codexRollout`, plus
    `byteOffset?`).
- `AgentStepCheckpoint` v1 is pinned by its own corpus, `hydrangea/fixtures/runtime-checkpoint/v1/`.
- Both adapters sit behind `Configuration.stepBoundaries`, which is **off by default**. In
  production today the only step evidence is `toolCallStarted` / `toolResult`.

**Shard store and replication.**
- **Closed enums.** `HydrangeaStreamKind` (`worktreeSnapshot`, `history`, `nativeTranscript`,
  `lock`) and `HydrangeaPayloadKind` (`gitPack`, `jsonlSegment`, `lockEvent`) are frozen raw-value
  enums with no unknown case.
- **All-or-nothing decoding.** `HydrangeaHeadsReply.heads` decodes `[HydrangeaHead]` whole, so
  **one head with an unknown stream fails the entire reply**. `heads.json` decodes the same way.
- **GC.** The shipped mode is `orphanOnly`. It walks only the `objects/` and `manifests/` fan-outs
  and reclaims anything older than 48 h that is unreachable from `heads.json`.
- **Payloads.** They are cut by `HydrangeaChunker` (CDC, ≤ 2 MiB) and sealed per shard with the
  deterministic AEAD (`HydrangeaCrypto.seal`, version from `HydrangeaCryptoFloor.current`).
- **Fencing.**
  - Manifests carry `ownerGeneration` and a `snapshotSeq` that is monotonic per (stream, session,
    generation).
  - The §10 head-advance rule never lets `(generation, seq)` go down.
  - The baseline generation is 1 (`SessionOwnership.baselineGeneration`).
- **Retention.** Archived sessions' chains are preserved indefinitely (owner decision 2026-08-25).
- **Node persistence.**
  - The SDK has no database. Node documents are atomic JSON/CBOR files and append-only logs
    (SDK_DESIGN §6.1).
  - Imports are copy-never-move, idempotent and verified, with markers (§6.2).
  - The rollback gate enumerates exactly eight source IDs (§6.3).

**Drills.** `HydrangeaDrillReport` carries free-form `Event { kind, detail }` rows and
capability-pending outcomes. There is no trace capability yet.

---

## 1. The event model

### 1.1 Where it lives

| Piece | Target | Why |
|---|---|---|
| DTOs: event, attribution, bodies, coverage, segment header, query, page, step summary | `HydrangeaProtocol/Trace/` | It is the wire and storage format, read by every viewer (iOS later too) |
| Pure logic: shell decoder, correlator, scope classifiers, DNS join, coalescer, summarizer, legacy-row converter | New target `HydrangeaTrace`, depending on `HydrangeaProtocol` only | Testable without a node, and reusable by `hydrangead` and drills |
| Ingest queue, producer, trace store, journal, query surface, import | `HydrangeaNode/Trace/` | Needs the shard store, crypto, clock and fence |

`HydrangeaTrace` is Foundation-only by choice, not because the purity gate requires it.

### 1.2 Shape

An event has a common header, an attribution block and a typed body:

```swift
public struct HydrangeaTraceEvent: Sendable, Codable, Equatable {
    public let seq: UInt64          // per (session, generation), from 1, assigned by the producer
    public let generation: UInt64   // the session's ownerGeneration when recorded; 0 = legacy import
    public let atMs: UInt64         // host-observed wall clock, ms since 1970 (display only, never order)
    public let sessionID: SessionID
    public let attribution: HydrangeaTraceAttribution
    public let body: HydrangeaTraceBody
    public var id: String { "g\(generation).\(seq)" }   // stable across hosts and replicas
}
```

`(generation, seq)` defines the order; `atMs` is only for display. Dates are integer milliseconds,
like the manifest's `createdAtMs`, so non-Swift viewers can decode them without `deferredToDate`
arithmetic.

**Attribution** (on every event):

| Field | Type | Meaning |
|---|---|---|
| `turn` | `Int?` | The host's turn index (what `AgentStepCheckpoint.TurnPosition.turnIndex` is stamped with) |
| `step` | `HydrangeaTraceStepRef` | `index?`, `phase`, `basis`, `overlaps?` (§2) |
| `host` | `String` | Device ID of the host that observed the event (the owner at that time) |
| `environment` | `{ kind, id }` | Kind is `container`, `linuxVM`, `macVM`, `host`, `runner` or `wsl`. `id` is stable; for a container it is the logical name |
| `subject` | `{ id: UInt64, cgroup: UInt64?, precision: exact \| lockIdentity }?` | The kernel subject. `lockIdentity` when more than one session shares it (§2.4) |
| `process` | `{ pid: UInt32?, comm: String?, role: agentRuntime \| tool \| unknown }?` | `agentRuntime` marks the backend CLI's own process (§2.5) |
| `source` | enum | `kernel`, `shell`, `agent`, `resolver`, `broker`, `ingest` or `legacy` |
| `sourceSeq` | `UInt64?` | The guest kernel `seq` (unique per container VM generation), or hydrashell batch order. Used for dedup |
| `sourceGeneration` | `String?` | The container VM generation that `sourceSeq` belongs to |
| `coverage` | `HydrangeaTraceCoverage` | The environment's facets when the event was recorded (§6) |
| `verdict` | `observed \| wouldDeny \| denied` | On kernel-gated bodies only; omitted otherwise |

**Bodies** (`HydrangeaTraceBody`, a tagged enum). Each tag is a frozen `type` string:

| `type` | Payload | Source today |
|---|---|---|
| `agentStep` | `phase` (`turnStarted`, `stepStarted`, `stepCompleted`, `toolCall`, `toolResult`, `paused`, `turnEnded`), `stepIndex?`, `toolCallID?`, `toolName?`, `isError?`, `durability?` (`StepDurabilityMarker`) | The `AgentEvent` stream |
| `shellCommand` | `argv`, `cwd`, `exitCode?`, `durationMs?`, `pipeline?` (`id`, `index`, `length`), `shellID` | Hydrashell `exec`. An `exec-start` is not recorded; its completion is |
| `shellActivity` | `activity` (`cd`, `export`, `redirect`, `substitution`, `pipe`, `fallback`, `policy`); the matching fields of `HydrashellEvent.Details`; `shellID`; `payload?` (`bytes`, `hash`, `truncated`, `preview?`) | Hydrashell |
| `processExec` | `path`, `comm`, `pid` | Kernel `EXEC` |
| `fileWrite` | `path`; `op` (`openForWrite`, `truncate`, `create`, `unlink`, `rmdir`, `symlink`, `link`, `rename`, `redirect`); `scope` (§3.6); `count` (≥ 1 after coalescing); `aggregated` (true when `path` is a directory prefix standing for many files) | Kernel `WRITE`; hydrashell `redirect` targets as weak evidence |
| `networkConnect` | `family` (`tcp4`, `tcp6`, `udp4`, `udp6`, `unix`, `other`), `address?`, `port?`, `hostname?`, `hostnameBasis` (`exactAnswer`, `ambiguous`, `stale`, `none`), `candidates?`, `scope` (§3.6) | Kernel `CONNECT`, joined with resolver answers (§5) |
| `credentialRead` | `path?`, `label?`, `via` (`kernel`, `broker`) | Kernel report-R rules (§3.6, task A3); the host credential broker |
| `environment` | `environment`, `coverage`, `gate` (status text), `roots` (`[{ path, scope }]`), `hostServices` (`[address:port]`), `agentPid?` | Ingestion, when an environment attaches or changes |
| `gap` | `source`; `reason` (`kernelRing`, `deliverySink`, `shellDropped`, `ingestOverflow`, `producerCrash`, `ownerChange`, `newerFormat`, `truncated`); `count?`, `fromMs?`, `toMs?` | Ingestion and the producer |
| `nameResolution` | `qname`, `answers`, `rcode` | The resolver (§5). Additive: lands with G1, and is produced only for queries that no later connect used |
| *unknown* | `type` plus the raw JSON | A newer writer's kind, kept verbatim (§1.3) |

**Previews and argv.**
- A `shellActivity` preview is capped at **4 KiB** in the trace, in every copy, so each event has
  one representation.
- The full 64 KB preview stays in the viewer's local cache, keyed by event id: `nash_event` during
  the rollback window (§3.8), then a node-local `previews/` side file.
- Argv is recorded as hydrashell reports it. The transcript already holds the same text.
- Previews are redacted in-guest (HYDRASHELL §5.4), and nothing here re-redacts them.

### 1.3 Encoding and versioning

- **Encoding.**
  - One event encodes as one `ProtocolJSON` line: sorted keys, UTF-8, no trailing spaces.
  - `attribution` and `body` are nested objects, so body fields can never collide with header
    fields.
  - Optional fields are omitted when nil.
- **Segments carry the version; events do not.**
  - A segment payload is JSONL. Line 1 is the `HydrangeaTraceSegmentHeader`:
    `{"traceFormat":1, "sessionID", "generation", "firstSeq", "lastSeq", "throughMs", "producer",
    "turns", "steps", "compaction"?}`. One event per line follows.
  - Query pages and live-tail frames carry the same `traceFormat` in their headers.
- **Open kinds, closed major version.**
  - Additive, with no `traceFormat` bump: a new body type, body field, attribution field, or enum
    value.
  - A reader keeps an unknown body as `.unknown(type:raw:)` and re-encodes it byte for byte. An
    older node compacting a chain (§3.4) therefore never drops a newer node's events.
  - An unknown enum value inside a known body decodes to that enum's `unknown` case.
  - A reader that sees a `traceFormat` above its maximum refuses the segment. The query returns a
    `gap(reason: newerFormat)` in its place.
  - Only a change that breaks an existing field bumps the version.
- **Fixture-pinned.** A new corpus, `hydrangea/fixtures/trace/v1/`, documented like
  `runtime-checkpoint/README.md`, contains:
  - one file per body type, each with full and minimal attribution;
  - `segment-minimal.jsonl` and `segment-mixed.jsonl`;
  - an unknown-kind round trip;
  - a `legacy-*.json` pair (row in, event out) for each frozen `nash_event` details case.

  `HydrangeaTraceFixtureTests` checks the bytes and the round trips, and pins the file set.
  Regenerate with `NUCLEIC_UPDATE_TRACE_FIXTURES=1`.
- **Frozen strings** (never rename):
  - every `type` tag and every enum raw value;
  - the stream kind `trace` and the payload kind `traceSegment`;
  - the capability key `canServeHydrangeaTrace` (§3.3).

---

## 2. Attribution: sessions and steps

### 2.1 The step clock

`HydrangeaTraceCorrelator` (pure, in `HydrangeaTrace`) keeps one clock per session. It is fed the
session's agent events in order.

- **A4 markers, when present** (`basis: a4`). `stepStarted(N)` opens step N and `stepCompleted(N)`
  closes it. N is A4's 0-based index, used verbatim.
- **Tool calls otherwise** (`basis: toolCall`). This is the production path until B2 turns the step
  flags on.
  - `toolCallStarted` opens the next ordinal in the turn, numbered from 0 as A4 numbers steps.
  - The `toolResult` with the matching call id closes it.
- **Turns.**
  - `turnStarted` (the host's run start) increments `turn` and sets the phase to
    `beforeFirstStep`.
  - `turnCompleted` or `runFinished` moves the phase to `outsideTurn`, after the late grace
    described in §2.2.

B7 accepts only `basis: a4`, because B2/B6 resume needs A4 anyway. The viewer shows either basis.

### 2.2 Placing an event

The rules apply in this order:

1. **Shell lineage** (`basis: shellLineage`). A hydrashell process (`shellID`) is pinned to the step
   during which it was first seen. All its later events go to that step, even after the step
   closes. This catches background shells (`run_in_background`) that outlive their step.
2. **One open step** (`basis: window`). The event goes to that step.
3. **Several open steps** (parallel tool calls). `index` is nil and `overlaps` lists every open
   index. Summaries charge the event to every step in the list (§4.3).
4. **No open step, but within `lateGrace` of the last close** (`basis: late`). The event goes to the
   step that just closed.
   - Default 1.5 s. It is a correlator parameter, to be set from measured delivery latency.
   - Kernel batches, the bounded sink and hydrashell's batch flush all deliver after the act.
   - The gap between steps (model latency) is normally longer than that delay.
5. **Otherwise**, `index` is nil and the phase records where the event fell:
   - `betweenSteps`, with `after: lastClosed`;
   - `beforeFirstStep`;
   - `outsideTurn`.

**Before the first step.** Events in a turn before any tool call form the turn's **preamble**: the
CLI starting up, reading its config, writing its transcript. The preamble belongs to the turn and
to no step.

**Outside any turn.** Events from background processes, the user's own commands, and container
maintenance under the session's subject get phase `outsideTurn` under the last turn index. No step
slice includes them.

**No session.** An event whose subject maps to no session on this host has no stream to land in.
- It stays in a node-local diagnostic ring, bounded and never replicated.
- It is counted in diagnostics, as `GATEEVENT` lines are today.

### 2.3 Gate subjects and cgroups

The kernel names a subject, and the coordinator maps the subject to a session. Today that session
is the lock identity. Exact per-session attribution needs the exec's cgroup.

- **v1 (no guest change).**
  - The event carries `subject.id` and `subject.cgroup`. `cgroup` is the raw `cgroupID`, which
    `HydrangeaGateEvent` must stop dropping (task A1).
  - `precision` is `exact` when the lock identity has exactly one member session in that
    container, and `lockIdentity` otherwise.
- **With G1 (vminitd binding report).**
  - When vminitd registers an exec's cgroup, it emits a binding record
    `{execID, cgroupID, subjectID}` on the `GateEvents` stream.
  - The host already knows `execID → session` (`willStartExec`), so it builds `cgroupID → session`
    per container generation. Every event then has `precision: exact`.
  - The binding record precedes any event from that cgroup, because registration happens while the
    exec is parked on its ack pipe.

### 2.4 Shared subjects

While `precision` is `lockIdentity`:
- the event is filed under the lock-identity session, with `subject.precision = lockIdentity`;
- every other member session whose step window overlaps the event's arrival gets a
  `sharedSubject` mark in its summary. Its kernel coverage for that window is reported as unknown,
  never as clean.

This matters for B7. Without the mark, a worker session would look free of side effects that were
actually filed under its supervisor.

### 2.5 The agent's own process

The backend CLI runs as a session exec (`ContainerEngine.exec` with `NUCLEIC_SESSION_ID`), so every
process it starts shares its cgroup. The CLI's own model traffic and transcript writes are not tool
side effects, so they must be told apart.

- **Recording the pid.** The host records the exec's guest pid when the CLI starts, in an
  `environment` event (`agentPid`), using `LinuxProcess.pid`.
  - **Verified (A3, 2026-10-14, by reading the vendored source):** `LinuxProcess.pid` is the
    init-namespace tgid the kernel reports. A session exec runs under vminitd's `ManagedProcess`:
    `vmexec` writes its own pid back over the sync pipe, vminitd (which runs in the VM's init pid
    namespace) adds that pid to the exec's cgroup and returns it from `StartProcess`, which is what
    `LinuxProcess.start()` stores. The gate record's `pid` is `task_tgid_nr(current)` in the same
    namespace. Two caveats: `vmexec` then `exec`s the target, so the pid is the CLI's only when
    the CLI is the exec's own argv (a wrapper shell would make it the wrapper's, and the CLI a
    child that carries `unknown`); and pids are per VM generation, so the node drops a session's
    pid when its run finishes. **Not yet checked on a real container** (A3's accept test).
- **Marking events.** Events from that pid get `process.role = agentRuntime`. They stay in the
  trace but are excluded from the network and outside-worktree evidence in §4.3.
- **The blind spot.** Tools that run inside the CLI process (Claude's `WebFetch` and `WebSearch`)
  therefore leave no tool evidence. B7 must classify them by tool name, and §4.3 passes `toolName`
  through for that.

---

## 3. Storage

### 3.1 The stream

- **Stream kind `trace`**: a new `HydrangeaStreamKind` case, one chain per session (`sessionID`
  set).
- **Payload kind `traceSegment`**: a new `HydrangeaPayloadKind` case. A segment's plaintext is the
  §1.3 JSONL.
- **Manifest schema otherwise unchanged.**
  - `ownerGeneration` is the session's fence generation.
  - `snapshotSeq` is monotonic per (trace, session, generation).
  - `parentManifest` links the chain.
- **Not writer-discriminated.** The stream is session-scoped, so `HydrangeaStoredHeadKey` keys it as
  `(streamKey, nil)`, the same as `nativeTranscript`.
- **Only the owner produces**, as with the snapshotter. Mirrors only hold.

### 3.2 A separate store root

The trace goes in a **second `HydrangeaShardStore` instance**:
- It is rooted at a sibling of the shard store root, named `hydrangea-trace/`.
- It uses the same `<projectUUID>/{objects,manifests,heads.json}` layout.
- Its `heads.json` holds only trace heads.

The reason is downgrade safety, not tidiness:
- A pre-C3 build that decodes a `heads.json` containing a `trace` head fails the strict load for the
  whole project.
- A pre-C3 build's `orphanOnly` GC would see trace objects in the shared `objects/` fan-out as
  unreachable, and delete them after 48 h.

Neither can happen when the trace lives under a root an older build never opens. The cost is that
trace and git payloads share no dedup, and they share no bytes anyway.

Everything else is reused unchanged:
- verify on write and on read, and quarantine;
- atomic writes;
- the `(generation, seq)` head rule;
- the reachability GC, which now runs once per root over that root's own heads.

Coupling the two roots needs explicit wiring (task N3):
- **Eviction.** Project eviction (§7.3.1) drops the project's directory in both roots, under the same
  holding ledger. The ledger stays in the main root.
- **Accounting.** Usage and the peer-held disk cap count both roots.
- **Fetching.** A fetch by manifest or shard ID looks in the main store first, then the trace store.
  IDs are content hashes, so they cannot collide.

### 3.3 Wire and the capability

- **The capability.** `canServeHydrangeaTrace` is added to both the client capabilities (`Hello`)
  and the server capabilities (`Welcome`).
  - It is encoded only when true, like `canReceiveStepEvents`, so every existing hello stays
    byte-identical.
  - It is pinned by in-test vectors appended to `ProtocolABIFixtureTests`. The corpus gains no
    files.
- **Filtering is mandatory.** `ConnectionHandler` removes `trace` heads from `hydrangeaHeads`
  replies and from `hydrangeaHeadAdvanced` pushes to any peer that did not advertise the capability.
  - The heads list decodes all-or-nothing. One leaked head would break that peer's entire heads
    exchange for the project, including its `history` and snapshot durability.
  - This is the plan's first-ranked risk (§8). It gets a dedicated test: an old-shaped decoder must
    read every reply this build sends it.
- **Placement.** Trace rides the project's existing R=2 rendezvous replica set.
  - A replica member without the capability holds no trace, so during rollout a trace can have
    fewer copies than its project.
  - Durability accounting reports trace separately ("trace: 1 of 2 copies").
- **Switch sites.** Every exhaustive `switch` over `HydrangeaStreamKind` or `HydrangeaPayloadKind`,
  in the SDK and the app, gets an explicit `trace` / `traceSegment` arm.
  - Where the meaning matches, the new case shares the `nativeTranscript` / `jsonlSegment` arm. An
    example is `PeerClient`'s `case .nativeTranscript, .lock: return false`.
  - Task N1 produces the list by grep.

### 3.4 Segments, cadence, retention

**Journal.** Each session has an append-only journal:
`<durabilityStoreRoot>/hydrangea/trace/<sessionID>/open-g<generation>.jsonl`.
- It is fsync'd at most every 250 ms.
- It is the crash-safe record of events not yet sealed.

**Sealing** turns the journal into a segment: header plus lines, cut by `HydrangeaChunker` and
sealed per shard, then a manifest and a head advance with the usual `hydrangeaHeadAdvanced` push.
A seal happens on the first of:
- **a step boundary**, coalesced to at most one seal per second per session. `stepStarted` matters
  most, because B7 needs the start of the interrupted step to be durable;
- **turn end**;
- **256 KiB** pending;
- **5 s idle** with events pending;
- **quiesce** for shutdown, a transfer's source lease (§3.9), or a change of owner.

**Coalescing at ingest** (`HydrangeaTraceCoalescer`, pure):
- `fileWrite` events with the same (step, path, op) increment `count` rather than adding a line.
- In `worktree` scope, `fileWrite` events under well-known build output prefixes fold into one
  `aggregated` event per (step, prefix, op). The prefix list is configurable and starts with
  `node_modules/`, `.build/`, `target/` and `dist/`.
- Events in any scope other than `worktree` are only deduplicated, never aggregated.

**Retention.** The trace chain is retained like `nativeTranscript`:
- the whole chain while the session is live;
- indefinitely once the session is archived (owner decision 2026-08-25);
- deleted with the session.

**The per-session cap.** `traceBytesPerSession` defaults to 64 MiB sealed. When it is exceeded, the
owner writes a **compaction manifest**.
- It is a rebase, like `nativeTranscript`'s handling of a rewritten file: `parentManifest` is nil,
  the payload is the whole compacted trace, and the header's `compaction` field records what was
  folded.
- Compaction first drops `shellActivity` previews.
- It then aggregates, into per-step counts, `worktree`-scope observed writes and `processExec`
  events older than the newest 64 steps.
- It **never** drops `agentStep`, `environment`, `gap`, refusals (`wouldDeny`/`denied`),
  `networkConnect`, `credentialRead`, or writes outside the worktree.
- If the trace is still over the cap after compaction, the producer appends `gap(reason: truncated)`
  and from then on records only the never-dropped kinds.

**The manifest count.** A chain longer than 256 manifests is also compacted, so small step-boundary
segments do not pile up as files. The trace root's GC collects the orphaned old chain, as it does
after a `history` re-cut.

### 3.5 Fence and owner changes

- **Fencing.** Every manifest carries the session's current `ownerGeneration`. The §10 rule
  therefore fences a superseded owner's chain exactly as it fences the transcript.
- **Takeover (B4/B6).** The new owner's producer continues the chain.
  - Its first manifest under `generation + 1` names the newest trace manifest it holds as
    `parentManifest`.
  - Its first event is `gap(reason: ownerChange, fromMs: <last event it holds>)`, saying that events
    from the old owner after that point may be missing.
- **The returning superseded original** discards its post-claim output (AGENT_RESUSCITATION
  decision 7). For the trace, v1 keeps that post-claim tail **locally**.
  - The tail stays unsealed in the original's own trace root for 30 days.
  - The original shows "N trace events recorded after this session moved were not merged".
  - It is kept because those events record side effects that really happened.
  - Merging them as a side lane would need writer-discriminated session streams. The
    `SessionStreamFenceNeverSatisfied` history argues against touching those now (open point 4,
    §8).

### 3.6 Scope classification

Scopes are classified at ingest and stored on the event:
- Classification uses the environment layout in force when the event was recorded.
- The result is never recomputed after a move, because paths and mounts differ per host.

| `fileWrite.scope` | Rule |
|---|---|
| `worktree` | Under the session's canonical worktree |
| `gitDir` | Under the repo's common git dir, when it lies outside the worktree |
| `sharedMount` | Under any other writable host-shared mount (agent home, extra mounts) |
| `containerLocal` | Inside the container's own rootfs. It is ephemeral, and recorded only when refused, since the roots exclude it |
| `host` | A host-side path: host shell redirects, and later C4's macOS sources |
| `unknown` | No layout is known |

**Roots must be extended.** For this to be evidence, the gate's roots must cover every writable
shared mount, not just the worktree and git dir (task A3).
- Without that, a write to the agent home or another shared mount is never reported, yet such a
  write survives the container and is exactly what B7 cares about.
- Today's roots are the member worktrees and git dirs only. The kernel's cap is 64 roots.

| `networkConnect.scope` | Rule |
|---|---|
| `unix` | `AF_UNIX`: the control bridge and approval sockets |
| `loopback` | 127.0.0.0/8 and ::1 |
| `hostService` | The container gateway, at a port the host declared in the environment's `hostServices` (token proxy, approval server, relays) |
| `privateNetwork` | RFC 1918, ULA, link-local, and the vmnet subnet |
| `internet` | Everything else |
| `unknown` | An address that does not parse |

### 3.7 Ingestion into the node

The node exposes one ordered, bounded ingest queue: `HydrangeaNodeTrace.ingest`.
- It is a nonisolated `yield`, modelled on `HydrangeaGateEventSink`.
- On overflow it counts the drops and emits `gap(reason: ingestOverflow)`.
- It takes **observations**, not finished events: source facts in SDK types, which the correlator
  turns into events.

| Observation | Before C1 (in the app) | After C1 |
|---|---|---|
| `agent(sessionID, turn, AgentEvent.Kind, atMs)`: `toolCallStarted`, `toolResult`, `stepStarted`, `stepCompleted`, `turnCompleted`, `runFinished`, and the host's run start | The session controller's single event-append point | The runtime (A3) directly |
| `shell(sessionID, environment, [ShellObservation], atMs)` | `AppStore.observeShellEvents`, right after `hydrashellEvents.record` | The runtime port's `shellObserved` callback |
| `kernel(container, generation, [records], atMs)`. Each record carries `seq`, `subject`, `cgroup`, `dropped`, `pid`, `type`, `action`, `aux`, `comm`, `path`, and the coordinator's session mapping | `AppStore.hydrangeaGateEventsDidArrive`, fed by a `HydrangeaGateEvent` extended with `cgroupID`, `generationID` and `guestDropped` | The engine's gate coordinator |
| `binding(container, generation, execID, cgroupID, subjectID)` | The coordinator, after G1 | The engine |
| `resolver(container, generation, answer)` | The coordinator, after G1 | The engine |
| `environment(sessionID, environment, coverage, roots, hostServices, agentPid?, gateStatus)` | Gate status changes, container start, and the CLI's exec start | The engine |
| `brokerCredentialRead(sessionID, label, consumer)` | The app's credential-broker serve paths | The runtime host's credentials concern |
| `loss(source, count)` | `HydrangeaGateEventSink.droppedEvents` deltas, kernel `dropped` jumps, hydrashell `dropped` events | Same |

**Processing rules:**
- **Dedup.** `(sourceGeneration, sourceSeq)` drops a kernel record delivered twice, for example after
  a stream re-subscribe.
- **Loss in a shared container.** A kernel loss marks a `gap` in every member session of that
  container, because the lost records cannot be attributed.
- **The live ring.** `HydrashellEventLog` stays the live in-memory ring that the viewer scrolls.
  The node trace is the durable authority behind it (§3.8).

### 3.8 Migrating `nash_event` into the node

This follows SDK_DESIGN §6.2 and §6.3. Session rows move; the table and its frozen spellings stay.

**Source ID and marker.**
- The source ID is `grdb.nash_event.v35`.
- Its marker lives in its own file, `<durabilityStoreRoot>/hydrangea/trace/import-markers.json`.
  It uses the §6.2 marker envelope v1, plus `importedThroughRowID`, `traceLaunchIDs` and per-session
  counts.
- It is deliberately **not** added to `settings/import-markers.json`. §6.3's acceptance gate requires
  exactly the eight existing source IDs, and a ninth would change that gate.

**The port.** `HydrangeaTraceLegacyShellSource` is implemented by the host.
- Methods: `fingerprint()`, `maxRowID()`, `sessions()`, `rows(session:afterRowID:limit:)`.
- Each row is a `HydrangeaTraceLegacyShellRow`: a Foundation-only struct mirroring the frozen
  columns.
- Nucleic implements the port over GRDB (task A2). `hydrangead` has no legacy source.

**Conversion** (pure, in `HydrangeaTrace`). Each frozen `details` case maps to a body:

| `details` case | Body |
|---|---|
| `command` | `shellCommand` |
| `directory`, `environment`, `redirect`, `substitution`, `pipe`, `fallback`, `policy` | `shellActivity` |
| `dropped` | `gap` |
| `kernel` | `processExec`, `fileWrite`, `networkConnect` or `credentialRead`, chosen by its `gate` string. Carries `verdict`, and `sourceSeq = guestSeq` |

Imported events take:
- `generation 0` and `seq = row id`;
- `source: legacy` and `step: { phase: unknown, basis: legacy }`;
- an unknown coverage.

Unreadable rows are counted and skipped, as `toRecord()` does today.

**Copy, never move.**
- The importer writes legacy segments into the session's trace chain under the current generation,
  so they replicate.
- A manifest's `snapshotSeq` and an event's `seq` are separate counters, so generation-0 events can
  sit in a generation-1 manifest.
- The importer verifies the counts per session, and only then marks the session complete.

**Watermark.**
- At first activation the marker records `importedThroughRowID = maxRowID()` and adds the current
  `launch_id` to `traceLaunchIDs`.
- A row above the watermark that was written by a launch in `traceLaunchIDs` is a dual-write of an
  event the node already ingested live. It is skipped.

**Dual-write.** During the rollback window, `HydrashellEventLog` keeps flushing shell and kernel
rows to `nash_event` unchanged. A downgraded build therefore still finds its viewer history
complete.

**Startup reconcile.** Every start during the window checks rows above the watermark. A row whose
`launch_id` is not in `traceLaunchIDs` was written by a downgraded build, so it is imported then.
Upgrade→downgrade→upgrade loses nothing.

**Dual-read.** `HydrashellEventLog.hydrate` reads the node trace for sessions marked complete, and
falls back to `nash_event` for the rest.

**App-scoped origins** (`buildrun:*`) have no session and no trace stream. They stay in
`nash_event`, which is kept as the app's store for them (open point 3).

**Retirement**, after the declared downgrade floor:
1. Session rows stop being written to `nash_event`, and the viewer reads only from the node.
2. A separately reviewed migration then deletes the session rows.

The table, its migration id, its index and the `nashViewer` raw value stay frozen.

### 3.9 Moves (B2 and quiescent transfers)

- The source seals its open segment inside the source lease, before the tombstone.
- The offer carries the trace head as an additive optional field:
  `TransferOffer.traceHead: HydrangeaHead?`. The destination continues the chain at once and
  fetches the parent lazily.
- A destination without `canServeHydrangeaTrace` ignores the field. It starts a new chain, preceded
  by `gap(ownerChange)`.

---

## 4. Query API

### 4.1 The node surface

```swift
extension HydrangeaNode {
    public var trace: HydrangeaNodeTrace { get }
}

public actor HydrangeaNodeTrace {
    func ingest(_ batch: [HydrangeaTraceObservation])          // nonisolated, ordered, bounded
    func query(_ q: HydrangeaTraceQuery) async throws -> HydrangeaTracePage
    func steps(sessionID: SessionID, turn: Int?) async throws -> [HydrangeaTraceStepIndexEntry]
    func stepSlice(sessionID: SessionID, turn: Int, step: Int) async throws -> HydrangeaTraceStepSlice
    func stepSummary(sessionID: SessionID, turn: Int, step: Int) async throws -> HydrangeaTraceStepSummary
    func tail(sessionID: SessionID) -> AsyncStream<[HydrangeaTraceEvent]>   // live, for viewers
    func coverage(sessionID: SessionID) async -> [HydrangeaTraceEnvironmentCoverage]
}
```

**`HydrangeaTraceQuery` filters:**
- `sessionID`;
- `turns: ClosedRange<Int>?`;
- `step: { turn, index }?`, which also matches events whose `overlaps` contains the step;
- `kinds: Set<type>?` and `verdicts: Set<…>?`;
- `pathPrefix: String?`, matched componentwise against `fileWrite.path`, `credentialRead.path`,
  `processExec.path` and `shellCommand.cwd`;
- `fileScopes` and `networkScopes`;
- `environments: Set<id>?`;
- `roles`, so a viewer can hide `agentRuntime`;
- `text: String?`, a substring match over `argv`, `path` and `hostname`.

**Paging:**
- `after: HydrangeaTraceCursor?`, a `(generation, seq)` cursor;
- `limit`, at most 1,000;
- `order`, ascending or descending.

**`HydrangeaTracePage`** returns:
- the events;
- `nextCursor`;
- the `gap` events that intersect the range;
- `traceFormat`.

**Where the data comes from.** Reads come from:
- the open journal;
- decoded sealed segments, held in an in-memory LRU. Decoding needs the project key, so a replica
  without the key answers `keyMissing`;
- on a replica, segments fetched on demand from the chain.

**The step index.** Each session has a plaintext sidecar, `index.json`, which makes `steps()`
cheap.
- It maps each manifest ID to turn and step ranges, per-kind counts, and flags.
- It holds no content, so it sits at the same trust level as `heads.json`.

**`HydrangeaTraceStepIndexEntry`** holds:
- `turn`, `index` and `basis`;
- `toolName` and `toolCallID`;
- the start and end cursors;
- counts by kind;
- flags: `refusal`, `network`, `outsideWorktreeWrite`, `credentialRead`, `gap`.

**As built (N5, 2026-10-14).** Everything below is `public`, `Sendable`, and plain value types, so a
SwiftUI model can hold the results directly. Every method is `async` on the actor and `throws`
only `HydrangeaTraceQueryError.keyMissing(projectUUID)` (this host holds the chain but not the
project key). A session this host has no chain for answers empty, not an error.

```swift
extension HydrangeaNodeTrace {                       // node.trace
    func query(_: HydrangeaTraceQuery) async throws -> HydrangeaTracePage
    func steps(sessionID:, turn: Int? = nil) async throws -> [HydrangeaTraceStepIndexEntry]
    func stepSlice(sessionID:, turn:, step:) async throws -> HydrangeaTraceStepSlice
    func stepSummary(sessionID:, turn:, step:) async throws -> HydrangeaTraceStepSummary
    func coverage(sessionID:) async throws -> [HydrangeaTraceEnvironmentCoverage]
    func overview(sessionID:) async throws -> HydrangeaTraceOverview      // one call for a whole screen
    func liveEvents(sessionID:) -> AsyncStream<[HydrangeaTraceEvent]>     // newest 64 batches buffered
    func legacyImportComplete(sessionID:) async -> Bool                   // the dual-read switch
}
```

- **Paging.** `HydrangeaTraceQuery(sessionID:…, after: cursor, limit:, order:)` returns up to `limit`
  (clamped 1…1,000, default 200) events and a `nextCursor` (the last event returned) only when more
  match. Pass it back as `after`. A cursor is an event's `(generation, seq)`, so paging is stable
  across seals, compaction and new events; a descending query is the "newest first" view.
- **Time window.** `fromMs`/`toMs` (inclusive, on `atMs`) were added to the query for this slice. The
  query is not in the trace corpus, so the fixtures are unchanged.
- **Filters** (all nil/empty = match everything; the rest must all hold): `turns`, `step` (also matches
  `overlaps`), `kinds` (body `type` strings), `verdicts`, `environments`, `roles` (an event with no
  process counts as `unknown`), `pathPrefix` (componentwise over `fileWrite.path`,
  `credentialRead.path`, `processExec.path` and `shellCommand.cwd`), `text` (case-insensitive
  substring of argv, a path, a hostname or an address). `fileScopes`/`networkScopes` *select*: when
  either is set only `fileWrite`/`networkConnect` events whose scope is listed match, so
  `fileScopes: ["sharedMount","host","unknown"]` is "writes outside the worktree".
- **`gaps` on a page** are the `gap` events whose cursor falls inside the page's span, or whose
  stated time range overlaps the page's time span, whether or not the filter matched them. A viewer
  draws gaps from this list, not from `events`.
- **Order.** The reader sorts by cursor, so a legacy import (generation 0, sealed after the live
  events it predates) sorts first. A segment this build cannot read (a newer `traceFormat`) shows as
  one `gap(newerFormat)` event, `seq` 0, in its manifest's generation; `overview.unreadableSegments`
  counts them.
- **Completeness** (`overview.completeness`, and what `stepSummary` judges by). A host that is
  producing the session holds everything it received: `liveThrough(now)`. A replica holds what was
  sealed: `sealedThrough(cursor)`, so an interrupted step reads `unknown` there (§4.3).
  `overview.live` says which. A replica reads the segments replication delivered to its own trace
  root, decrypting with the project key.
- **Dual-read.** Read the trace when `legacyImportComplete(sessionID:)` (or
  `overview.legacyImportComplete`) is true; otherwise read `nash_event`. `AppStore` does this inside
  `HydrashellEventLog.hydrate` through `hydrationSource` (A2), so a viewer that goes through the log
  needs nothing.
- **Live tail.** Take `liveEvents` *first*, then `query` for the history, and drop any streamed event
  at or below the query's newest cursor. It yields only for a session this host produces, in the
  order recorded, and ends when the consumer stops iterating. The older one-shot
  `tail(sessionID:) -> HydrangeaTraceTail?` (unsealed events plus `liveThroughMs`) is unchanged.
  **Update 2026-10-16 (B5 lane tail):** the tail now carries `afterSeq` (the seq its events
  follow), `laneTail(sessionID:)` is the lane's owner-side source (nil unless producing and not
  superseded), and `liveEvents` also yields a followed session's tail events as they arrive on the
  standby. A standby's reads add the owner's tail joined to its chain and report
  `liveThrough(ownerClock)`; see "With B5" in §4.3.
- **Cost.** Decoded segments are cached by manifest ID and the merged chain by head manifest ID, so a
  seal costs one segment decode on the next read. The `index.json` sidecar of the original design is
  **not built**: `steps()` and `overview()` fold the cached events, which is cheap enough for a
  64 MiB cap. Build the sidecar only if profiling on a real long session says otherwise.

**No new mesh verb in v1.**
- The owner's viewer reads locally.
- A remote viewer of a live session uses the existing live view (`ShellViewProducer`). The app
  feeds it from `tail` instead of the ring.
  **As built (2026-10-16):** `ShellViewProducer` reads a `ShellViewSource`. While the trace speaks
  for the session (recording on, this host producing it, its legacy rows imported) the source is
  `ShellViewTraceSource` (`liveEvents` first, then the newest 1,000 viewer rows by `query`, rows
  through `HydrangeaTraceHydration`, `seq` = the cursor, a fresh epoch per view, payloads read back
  by that epoch); otherwise it is the ring, byte for byte as before.
- A replica's viewer reads its own copy.

### 4.2 Viewers

- **Hydrashell Viewer.** Hydration becomes dual-read (§3.8). Its `kernel` rows and filters keep
  working, because the live ring is unchanged.
- **Trace timeline** (new, task A4). A Hydrashell Viewer mode that groups the trace by turn and step:
  - one row per step, with its tool name and flags;
  - the preamble and the between-step bands shown separately;
  - `late`, `overlaps` and `lockIdentity` attributions badged;
  - gaps drawn as gaps;
  - coverage shown per environment.

  It is the human-readable view of what B7 decides on.

### 4.3 What B7 needs

```swift
public struct HydrangeaTraceStepSummary: Sendable, Codable, Equatable {
    public enum Evidence: Sendable, Codable, Equatable {
        case observed([String])          // event ids
        case notObserved                 // coverage present for the facet, slice complete, nothing seen
        case unknown([UnknownReason])    // facetMissing(env), gap, sharedSubject, openTail, basisNotA4
    }
    public let turn: Int, step: Int
    public let toolNames: [String]                   // from agentStep; B7's tool-kind policy input
    public let networkReach: Evidence                // privateNetwork ∪ internet, role ≠ agentRuntime
    public let outsideWorktreeWrite: Evidence        // scope ∈ {sharedMount, host, unknown}
    public let gitDirWrite: Evidence                 // reported separately (open point 5)
    public let credentialRead: Evidence
    public let refusals: Int
    public let coverage: HydrangeaTraceCoverage      // intersection over environments active in the slice
    public let completeness: Completeness            // sealedThrough(cursor), liveThrough(ms), openTail(lastMs)
}
```

**The slice of step N** is:
- the events with `index == N`;
- the events whose `overlaps` contains N;
- the `late` events attributed to N;
- the `betweenSteps` events after N and before step N+1 starts. For the interrupted step, this runs
  to the end of what was received.

**The evidence classes:**
- **`networkReach`**: a `networkConnect` in scope `privateNetwork` or `internet`, from a process
  whose role is not `agentRuntime`.
- **`outsideWorktreeWrite`**: a `fileWrite` in scope `sharedMount`, `host` or `unknown`.
  - `containerLocal` writes are excluded: they die with the container and a re-run recreates them.
  - `gitDir` writes are reported separately, not folded in, and B7 decides (open point 5).

**Evidence is tri-state.** It is `notObserved` only when all three of these hold:
1. Every environment active in the slice has the relevant facet (§6).
2. There is no `gap` and no `sharedSubject` mark in the window.
3. Completeness covers the slice.

Anything less is `unknown`.

**Recommended mapping for B7.** The decision is B7's:

| Evidence | Recommendation |
|---|---|
| `observed` | Ask |
| `unknown`, for a step whose tool can reach the network or write files | Ask (B7's pre-C3 rule, still in force) |
| `notObserved`; or `unknown` for a tool on B7's pure list (read-only in-process tools) | Re-run |

Tools that run inside the CLI process (§2.5) leave no tool evidence, so B7 keeps its tool-name
policy alongside the trace.

**Completeness after a host dies** is the irreducible hole: events from the last moments before
death may never leave the host.
- **Before B5:** the trace reaches the standby only through sealing and replication. An interrupted
  tool step is usually `unknown`, so B7 asks.
- **With B5:** C3 defines `HydrangeaTraceTail`, a frame carrying the events since the last seal plus
  `liveThroughMs`. B5 streams it to the standby at the cadence of its other live state.
  **As built (2026-10-16, HYDRANGEA_CONVERGENCE_B5_PLAN §11):** the owner sends each standby a
  sealed delta on the existing `laneFrame` (`LaneFrame.traceTail`; the tail gained additive
  `afterSeq` and `partial`), at most 256 events / 256 KiB and one frame per pump, after the pump's
  files and transcript, on the 50 ms tap, the 1 s tick and before fences. The standby's
  `HydrangeaTraceFollowedTails` joins it to the sealed chain: joined, `stepSummary` judges at
  `liveThrough(ownerClock)`; while the owner's last frame was partial, `openTail`; unjoined or absent,
  `sealedThrough`. Replicated segments replace the tail's events; a newer generation's seal drops
  it. In memory only.
- **The residual window** is then B5's cadence. §8 documents it as a bounded risk. As built: 50 ms
  to 1 s, plus any backlog the owner had not sent (then the read is `openTail` and B7 asks).

---

## 5. DNS capture

### 5.1 Where

**Recommended: a resolver shim in vminitd**, as vendored patch #22, shipped in
`vminit:0.34.0-nucleic7`.

- **Setup.**
  - `ConfigureDnsRequest` gains an additive `capture` flag.
  - When the flag is set, vminitd starts a stub resolver on `127.0.0.53:53`: UDP, plus TCP for
    truncated answers.
  - It writes `nameserver 127.0.0.53` into the container's `resolv.conf`.
  - It forwards to the nameservers the host passed. Today that is the vmnet gateway
    (`ContainerEngine`: `config.dns = DNS(nameservers: [gateway])`).
- **Records.** For each reply, the shim parses the question and the A, AAAA and CNAME answers.
  - It emits a resolver record `{qname, cnameChain, addresses, ttl, rcode}` on the **existing
    `GateEvents` stream**, as an additive message beside the kernel records.
  - **It emits the record before returning the reply to the client.** Any `CONNECT` that uses an
    answer therefore follows that answer on the same ordered stream, so the join is exact rather
    than time-windowed.
- **UNVERIFIED:** whether a session container shares vminitd's network namespace. If it does not,
  the shim binds inside the container's namespace with `setns`. This is G1's first check.

**Alternatives rejected:**

| Option | Why not |
|---|---|
| Parsing DNS in the kernel LSM | It puts an attacker-controlled parser in the kernel |
| Intercepting at the host | The vmnet gateway's `:53` belongs to Apple's forwarder, and `resolv.conf` cannot name another port |
| A guest DNAT rule to a host-side forwarder | Viable, but needs netfilter rules maintained in the guest, and gains nothing over the shim. Kept as the fallback if patch #22 is refused |

### 5.2 The join (`HydrangeaTraceResolverJoin`, pure)

**The table.** One table per container VM generation maps IP → `[(qname, canonical, atSeq, ttl)]`.
- It holds at most 4,096 addresses.
- Each entry is kept for `max(ttl, 600 s)`, because connects routinely outlive short TTLs.

**Joining.** A `networkConnect` to IP X takes the most recent answer that contains X:

| Situation | `hostnameBasis` |
|---|---|
| One name maps to X | `exactAnswer` |
| Several names map to X (CDNs) | `ambiguous`. `candidates` lists them and `hostname` is the most recent |
| The entry is past its TTL | `stale` |
| No entry | `none` |

**Shared containers.** Answers are per container, not per session. In a shared control container,
one session's query can name another session's connect. The IP-to-name mapping is still correct for
the address.

**`nameResolution` events.** These are produced only for a query that no connect used within 30 s.
- This records lookups that are themselves the side effect (DNS exfiltration), without duplicating
  every connect.
- They are attributed by the open-step rule to the sessions with an open step in that container. If
  no step is open, the event is not stored.

**Bypasses.**
- A process that uses its own resolver (`dig @8.8.8.8`, DNS over HTTPS) bypasses the shim, and its
  connects read as IPs.
- Session execs run without capabilities and with `no_new_privs`, so they cannot rewrite the
  root-owned `resolv.conf`. A scratch box runs as root and can.
- Hostnames are best-effort annotation either way: B7 depends on scope, not on names.

### 5.3 Other environments

- **Linux VM:** the same shim, in `nucleic-linux-agent` (C4).
- **macOS VM and host:** Endpoint Security has no network events. Network attribution there needs a
  Network Extension filter. That is listed in C4 and not built here.
- **Cloud runner:** none, because Nucleic has no kernel control there.

### 5.4 Owner actions for DNS

1. **Approve vendored patch #22.** It is one patch with two parts: the resolver shim, and the
   binding report from §2.3.
2. **Publish `vminit:0.34.0-nucleic7`** to GHCR and bump `ContainerEngine.vminitReference`.
   - Recommendation: **do not hold `-nucleic6`** for this. Publish `-nucleic6` now so G3's
     observe-mode dogfood week can start, and ship `-nucleic7` after.
   - The kernel is unchanged, so `nucleic-kernel` needs no republish.
3. **Optional, later: kernel record v2**, adding `ppid` and a boot-time ns timestamp.
   - It turns window attribution into process lineage for kernel events (§8).
   - It needs a `nucleic-kernel` republish and a record-size ABI bump.

---

## 6. Coverage levels (for C4)

**Coverage is a set of facets:** `shellCommands`, `processExec`, `fileWrites`, `network`, `dns` and
`credentialReads`.
- It is carried on every event (`attribution.coverage`) and on every `environment` event.
- Named levels are derived from the set, for the UI and for C4's reporting:

| Level | Facets | Meaning |
|---|---|---|
| `full` | Shell plus kernel: `shellCommands`, `processExec`, `fileWrites`, `network`. Also `dns` once G1 ships and `credentialReads` once A3 ships | C4's "full kernel+shell" |
| `kernelOnly` | The kernel facets, without `shellCommands` | A scratch box or image without hydrashell, or the `legacyShell` lever. Degraded for the viewer, but as good as `full` for B7 |
| `shellOnly` | `shellCommands`, plus redirect writes as weak, positive-only `fileWrites` evidence | C4's "shell-only" |
| `none` | ∅ | C4's "none" |

**B7 reads facets, not levels.** Shell-observed redirects can show that a write happened, but never
that none did. So `shellOnly` never yields `notObserved` for writes or network.

| Environment | Today | After G1 + A3 | After C4 |
|---|---|---|---|
| Session container: gate active, hydrashell | full, without `dns` and `credentialReads` | full | full |
| Session container: gate unavailable (stock kernel or `-nucleic5`) | shellOnly | shellOnly | — |
| `linux_container` scratch box | kernelOnly (plus shell when present) | Same, with `dns` | Same |
| Linux VM | shellOnly (spool drain) | shellOnly | full (hydrangeaOS kernel and the shim) |
| macOS VM | shellOnly (`hydrashell-darwin` drain) | shellOnly | `processExec` + `fileWrites` + shell (ES), no `network` |
| Host (`host_exec`) | shellOnly when the host shell is hydrashell, otherwise none | Same | Same |
| Cloud runner (Firecracker) | shellOnly (a permanent gap) | Same | Same |
| Windows (`wslc`) | shellOnly or none | Same | full (the Hyper-V utility VM) |

**macOS guest coverage without ES.** Until the ES system extension is installed and entitled (the
owner-gated grant in the platform plan's C4 section, not blocking), a macOS VM guest reports `shellOnly`:
`shellCommands` from `hydrashell-darwin`, with redirect writes as weak, positive-only `fileWrites`
evidence. The table's `processExec` and `fileWrites` facets are absent, and `network` stays absent. B7
treats those missing facets as unknown evidence, so a step that can act asks with `traceUnavailable`.
When the extension is installed and entitled, the runtime capability check turns the ES facets on
(`processExec` and `fileWrites` from the kernel), and the change is recorded as an `environment` event
the same way a gate change is (see Coverage changes below). It does not turn on `network`, which is
absent on macOS guests with or without ES.

*2026-10-24 (C4 host side built, committed in 821070a8c).* The host half of the paragraph above is
built behind the runtime capability check, against a pinned wire and a fake feed; the extension, the
guest agent's v4 op and the real vsock source wait for D4+M3 and the grant.
- **Coverage.** `HydrangeaTraceCoverage.macGuestShell` (= `shellOnly`) and
  `macGuestEndpointSecurity` (`shellCommands`, `processExec`, `fileWrites`; level `partial`;
  `network`, `dns` and `credentialReads` never on a macOS guest).
- **Capability check (`VMGuestEndpointSecurityCapability.evaluate`).** The facets are on only when
  the agent wire is at least 4, the ping reply's `es` object says `active`, the extension ID equals
  the host-supplied one and the drain is healthy. Otherwise the guest is `shellOnly` with a named
  gate: `es:notInstalled`, `es:awaitingApproval`, `es:notEntitled`, `es:notPermitted`, `es:failed`,
  `es:absent` (no `es` object in the ping reply), `es:mismatch`, `es:unknown`.
- **The pinned wire.** The `es-events` poll op (`afterSeq`/`maxBytes`; the reply carries `es`,
  `bootID`, `events` as base64 NDJSON and `truncated`; an event has `seq`, `type` `exec|write`,
  `pid`, `ppid`, `comm`, `path`, `op`, `to`, `dropped`). The decoder skips unterminated trailing
  lines without advancing `highestSeq` and counts unknown kinds. The contract is the corpus
  `hydrangea/fixtures/vm-guest-es/v1` (10 files, regenerated only with
  `HYDRANGEA_UPDATE_VM_GUEST_ES_FIXTURES=1`).
- **Mapper and pump.** `VMGuestEndpointSecurityMapper` turns a drain into kernel records under
  generation `es:<bootID>` for the VM's member sessions (a rename is two records; link and symlink
  targets are dropped), one `environment` per member when the verdict changes, and on ES loss a
  `kernelRing` loss plus the shell-only environment; a new `bootID` resets sequencing.
  `VMGuestEndpointSecurityPump` is a `WorkspaceObservationSink` decorator: it forwards everything
  unchanged, learns members from `mac-vm:` engine kernel observations, evaluates the capability at
  the first member, polls only when facets are on, turns a drain error into `failed` with a gap, and
  never blocks `observe`. For a VM the lease tap hosts, records and the environment go to the tap.
  The node needed no change.
- **App.** Under `#if os(macOS)` the VM manager's sink is the pump with source nil and the expected
  ID `xyz.blakeslee.hydrangea.vmagent.es` (`NucleicVMEndpointSecurity`, host data, never an SDK
  literal).
- **State today.** On shipping builds every session that touches a macOS VM now records a truthful
  `shellOnly` environment with gate `es:absent` (before this, nothing sent an environment for it
  and coverage read unknown). B7 asks with `traceUnavailable` either way.
- **Deferred to D4+M3 (Brief F).** The real source through the moved agent client; `kernelReports`
  when ES is active (today an ES-on guest would record both an `engine:` and an `es:` exec, which is
  conservative double evidence); the profile coverage; the extension target; the UAMDM payload.
- **Tests.** Capability (13), wire and fixture, ingest (13, fake source actor with scripted status
  timelines), `HydrangeaNodeTraceEndpointSecurityTests` (4: overlap de-dup; `stepSummary`
  `notObserved` for writes in an ES step with none, `unknown` for network; shell-only never
  `notObserved`; dropped becomes a `kernelRing` gap per boot; two members downgrade),
  `TraceVMEndpointSecurityWiringTests` (6, Darwin). Purity 180/8; protocol-abi and `trace/v1`
  corpora byte-identical. Darwin: two consecutive full `make test` runs pass.

*2026-12-16 (the entitlement granted; the guest side and the real source built).* Apple granted
`com.apple.developer.endpoint-security.client` for Development and Developer ID. Built (uncommitted at
writing): the guest's ES client, the agent's v4 `es-events` op and `es` status, the engine as the real
source, and the base-build plumbing. Design and limits are in docs/MACOS_VM_NATIVE_AGENT.md §15.
- **A daemon, not a system extension.** `HydrangeaVMAgentES` (bundle ID unchanged,
  `xyz.blakeslee.hydrangea.vmagent.es`) is a root launch daemon nested in the agent, because the default
  Lane B base build cannot approve a system extension, while a daemon needs only Full Disk Access, which
  Lane B now writes. The wire, the gate texts and the expected ID are unchanged.
- **Scope of evidence.** Only the agent's own process tree (and processes ES names as responsible to
  it) is recorded, so guest daemons never read as the step's writes.
- **Host.** `VZWorkspaceEngine: VMGuestEndpointSecuritySource` (owner-approved surface: `status(vm:)`,
  `drain(vm:afterSeq:maxBytes:)`); the host accepts agent v3 and v4; the app's pump gets
  `NucleicVMEndpointSecurity.TraceGatedSource` (drains wait while the trace is off). Recipe 22.
- **Still open.** Real-guest acceptance (needs a build with `NUCLEIC_VMAGENT_ES_PROFILE`); Lane A's PPPC
  row for the helper; `kernelReports` for ES-active guests (Brief F); `network` stays absent.

**macOS VM ES client bundle ID.** The Endpoint Security client in macOS VM guests is the guest agent's
system extension, `xyz.blakeslee.hydrangea.vmagent.es` (suggested segment; decided 2026-10-21, see the
platform plan's decisions). It is not a host-app client, and the rename lands with C1's D4+M3 move.
The `macOS VM` row's C4 column refers to this extension.

Coverage changes are recorded as `environment` events when they happen, for example when a
container's gate becomes `unavailable` mid-session. A query can therefore always say what was
observable at any moment.

---

## 7. Implementation checklist

**Scopes are disjoint.**
- "New" means a new file, and the whole file is in scope.
- A scope that names part of an existing file covers only that part.

**Pre-C1 and post-C1.**
- **Pre-C1** tasks do not depend on where the engines live.
- **Post-C1** tasks are the engine-side capture.

### Wave 1: model and pure logic (pre-C1, SDK, Linux)

**T1. The DTOs and their corpus.**
- Scope:
  - new `hydrangea/Sources/HydrangeaProtocol/Trace/HydrangeaTraceEvent.swift`: the event, the
    attribution, the bodies, and the unknown-kind round trip;
  - new `…/Trace/HydrangeaTraceCoverage.swift`;
  - new `…/Trace/HydrangeaTraceSegment.swift`: the header, `traceFormat`, `HydrangeaTraceTail`;
  - new `…/Trace/HydrangeaTraceQuery.swift`: the query, cursor, page, step index entry, step slice,
    step summary and evidence;
  - new `…/Trace/HydrangeaTraceObservation.swift`: the §3.7 ingest inputs;
  - new `hydrangea/fixtures/trace/` (README and `v1/`);
  - new `hydrangea/Tests/HydrangeaProtocolTests/HydrangeaTraceFixtureTests.swift` and
    `HydrangeaTraceEventTests.swift`.
- Accept when:
  - every body type and attribution field round-trips;
  - an unknown body type and unknown enum values re-encode byte-identically;
  - a higher `traceFormat` is refused;
  - the corpus file set is pinned;
  - `git diff --stat fixtures/protocol-abi hydrangea/fixtures/protocol-abi` prints nothing.
- **[x] Landed 2026-10-14 (uncommitted).** As planned, plus these additive choices:
  - `HydrangeaTraceOpen<Known>` is the open enum: each value is `.known(_)` or `.unknown(raw)`
    and encodes as the bare string.
  - Unknown bodies keep their raw JSON in `HydrangeaTraceRawJSON`, which keeps integers exact, so
    `UInt64.max` survives the round trip.
  - The step ref carries `clock` (`a4` or `toolCall`) beside the placement `basis`
    (`shellLineage`, `window`, `late`, `none`, `legacy`). Both appear in §2, and B7 reads `clock`.
  - The gap reason `sharedSubject` is §2.4's mark.
  - `durability` is `HydrangeaTraceDurability`, with the same keys as `StepDurabilityMarker` and an
    open source.
  - `processExec.count` exists for compaction.
  - The observations take a slim `HydrangeaTraceAgentSignal` rather than the whole
    `AgentEvent.Kind`.
  - The corpus is 33 files: one `.jsonl` per body type with two events (full and minimal
    attribution), two segments, `unknown-kinds.jsonl`, and 10 legacy pairs.

**T2. The `HydrangeaTrace` target: correlator, classifiers, coalescer, summarizer.**
- Depends on T1. Merge T1 first, or stub its types.
- Scope:
  - `hydrangea/Package.swift`: only the new target, test target and product entries;
  - new `hydrangea/Sources/HydrangeaTrace/HydrangeaTraceCorrelator.swift` (§2);
  - new `…/HydrangeaTraceScopes.swift` (§3.6);
  - new `…/HydrangeaTraceCoalescer.swift` (§3.4);
  - new `…/HydrangeaTraceSummarizer.swift` (§4.3);
  - new `…/HydrangeaTraceShellDecoder.swift`: `ShellObservation`'s JSON → bodies, mirroring the wire
    keys in `NucleicShellObservation`;
  - new tests under `hydrangea/Tests/HydrangeaTraceTests/`, one file each for the correlator,
    scopes, coalescer, summarizer and decoder.
- Accept when:
  - truth tables cover every placement rule: A4 basis, tool-call basis, shell lineage, overlaps,
    late grace, between-steps, preamble, outside-turn, and the `lockIdentity` marking of the other
    members;
  - scope tables cover every row of §3.6;
  - evidence is `notObserved` only under the three §4.3 conditions;
  - the decoder agrees with the app's `wireEvent()` keys on a shared vector set.
- **[x] Landed 2026-10-14 (uncommitted).** These rules are stricter than the text above:
  - A pinned shell's event also charges every other step of its turn that is open when the event
    arrives (`overlaps`). A long-lived shell reused by a later step therefore never leaves that step
    clean.
  - A shell first seen outside any step is never pinned.
  - A slice is closed only once both the next step has started and the step itself has closed
    (its A4 completion, its tool result, or the turn's end). Completeness is measured against the
    later of the two.
  - A connect whose scope is `unknown` counts as network reach.
  - A `denied` effect counts as a refusal, not as evidence.
  - The most specific root wins, so a `.git` nested in the worktree classifies as `gitDir`.
  - The decoder resolves a relative redirect target against the shell's last known cwd.
  - B7's mapping is `HydrangeaTraceRedoPolicy`, which takes the pure-tool and in-process-network
    tool lists as inputs.

**T3. The DNS join and the legacy-row converter (pure).**
- Depends on T2's target entry.
- Scope:
  - new `hydrangea/Sources/HydrangeaTrace/HydrangeaTraceResolverJoin.swift`;
  - new `…/HydrangeaTraceLegacyShellRow.swift`;
  - new `hydrangea/Tests/HydrangeaTraceTests/HydrangeaTraceResolverJoinTests.swift`;
  - new `…/HydrangeaTraceLegacyRowTests.swift`, which consumes T1's `legacy-*.json` vectors.
- Accept when:
  - the join's tests cover `exactAnswer`, `ambiguous`, `stale`, `none`, CNAME chains, eviction at
    4,096, and answer-before-connect ordering;
  - every frozen `details` case converts;
  - an undecodable row is skipped and counted.
- **[x] Landed 2026-10-14 (uncommitted).**
  - A kernel row whose gate has no body (`mount`, or a gate added later) is kept as an unknown
    `legacyKernel` body with its fields.
  - App-scoped rows (environment `app`) are skipped and counted.

**G1. vminitd patch #22: the resolver shim and the binding report.**
- Runs in parallel with the other wave-1 tasks. The owner's publish follows.
- Scope:
  - `hydrangea/third_party/containerization/Sources/Containerization/SandboxContext/SandboxContext.proto`
    and its regenerated stubs: only the additive `capture` flag and the resolver and binding
    messages;
  - the vminitd DNS handler, and a new `vminitd/…/HydrangeaResolverShim.swift`;
  - `vminitd/…/HydrangeaGate.swift`: only the binding emission;
  - the host client's `GateEvent` decoding;
  - `hydrangea/third_party/containerization/PATCHES.md`: append #22;
  - new tests under `hydrangea/os/kernel/test/vminitd-gate/`.
- Accept when, under QEMU:
  - a `getent hosts` answer is emitted before its `CONNECT`, on one stream;
  - TCP fallback works;
  - the binding record precedes the exec's first event;
  - with `capture` off, `resolv.conf` and behavior are unchanged.
- **[x] Landed 2026-10-15 (uncommitted). Not published: `-nucleic7` waits for the owner.**
  - **Where a patch lives.** There is no patch file: vminitd is vendored in
    `hydrangea/third_party/containerization`, and a patch is a numbered entry in `PATCHES.md` plus
    in-place `[Nucleic vendored patch #22]` edits. #22 lists every file it touches, including
    `Vminitd.swift`, `LinuxContainer.swift`, `VirtualMachineAgent.swift` and `DNSConfiguration.swift`,
    which the scope above did not name but the host client needs.
  - **The UNVERIFIED point in §5.1 is resolved: no `setns`.** Session containers share vminitd's
    network namespace (the OCI namespaces `LinuxContainer` and `LinuxPod` request are cgroup, ipc,
    mount, pid and uts), so the shim binds `127.0.0.53:53` directly.
  - **Wire (additive).** `ConfigureDnsRequest.capture` (`optional bool = 6`) and
    `GateEventsResponse.resolvers = 2` / `.bindings = 3`. Each record is its own message on the
    existing `GateEvents` stream, so stream order is production order. A resolver record is
    `{afterSeq, qname, qtype, cnameChain, addresses, ttlSeconds, rcode}`; a binding record is
    `{containerID, execID, cgroupID, subjectID}`. No new RPC, so the `.grpc.swift` is untouched. The
    `.pb.swift` was regenerated with protoc 26.1 and swift-protobuf 1.38.1; the same tooling
    reproduces the pre-patch file exactly.
  - **The choice that makes the join exact: `afterSeq`.** The resolver's records and the kernel's
    use different sequence spaces, and the join compares `answer.sourceSeq < connect.seq`. The guest
    stamps each resolver record with the highest kernel seq it had already put on the stream, under
    the lock the pump holds while it forwards a batch. A1's `sourceSeq` for the `resolver`
    observation is therefore this `afterSeq`, passed through unchanged. A connect that used the
    answer has a larger seq; one delivered earlier cannot. The residual: an event still in the
    kernel ring when the answer is emitted is delivered after it and so can join, although it
    happened first. That is a connect to the same address racing the lookup, and it is bounded by
    the TTL and `ambiguous`.
  - **The shim.** `HydrangeaResolverShim.swift`: UDP and TCP on `127.0.0.53:53`, upstreams are the
    nameservers the host passed. It parses A, AAAA and CNAME answers (compression, loops, cut-off
    messages) and emits before replying. No upstream answer gives SERVFAIL, recorded as rcode 2. A
    truncated reply with no usable answers is not recorded; the TCP retry is. `capture` needs a
    gate-capable kernel and any failure falls back to the plain config; with `capture` unset the
    shim never starts and `resolv.conf` is byte-identical.
  - **Bindings.** Emitted when vminitd registers a cgroup, which is between the cgroup's `create()`
    and the exec's `addProcess(pid)`, so before the exec's first event. A subscriber that connects
    later is first replayed every registered subject.
  - **Host client.** Public `GateResolverRecord`, `GateBindingRecord`, `GateStreamRecord`, `DNS.capture`
    and one new `gateRecords(onRecord:)` on `Vminitd` and `LinuxContainer`. `gateEvents(onBatch:)`
    is unchanged and never sees a record-only message.
  - **Node decoder (this task).**
    - A `resolver` observation feeds a per-container, per-VM-generation `HydrangeaTraceResolverJoin`;
      a kernel connect then carries `hostname`, `hostnameBasis` and `candidates`. A newer generation
      retires the previous tables.
    - An answer remembers the sessions whose step was open when it arrived (`openStepPlacements`);
      one no connect used within 30 s becomes a `nameResolution` on the timer, filed there. Nothing
      is stored if no step was open.
    - A `binding` observation fills a bounded (4,096) cgroup table; events from a bound cgroup carry
      the additive `subject.execID`, omitted from the encoding when unset, so the frozen fixtures do
      not change.
    - Neither observation records an event of its own, and neither counts as ignored any more.
  - **Tests.** `run-resolver-qemu.sh` (also run by `run-qemu.sh`): 32 checks under QEMU TCG, 17 for
    the unchanged gate suite. Full `vminitd` builds for aarch64-musl with the patch. Host-side
    counts are in the report that closed this task.
  - **What A5 needs beyond the publish.**
    - Set `capture` on the engine's `DNS` and call `container.gateRecords` instead of
      `gateEvents`.
    - Pass a resolver record's `afterSeq` as the observation's `sourceSeq`, and `atMs` from the
      host's clock when it arrives.
    - Use each binding to narrow a kernel record's `sessions` to the exec's session (the node does
      not know the session behind an `execID`); that is what makes `precision: exact` for a shared
      lock identity.
    - Feed observations in stream order, and keep a resolver observation ahead of the kernel
      batch that follows it in the same ingest batch or an earlier one.

### Wave 2: storage, replication, import, query (pre-C1, SDK, Linux)

**N1. Stream kind, payload kind, capability, filtering.**
- Scope:
  - `hydrangea/Sources/HydrangeaProtocol/Sync/HydrangeaMessages.swift`: only the two enum cases;
  - `…/Sync/PeerTypes.swift`: only `canServeHydrangeaTrace`, in both capability structs and their
    codecs;
  - `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift`: only the heads-reply and
    head-advanced filters;
  - every exhaustive switch site over the two enums. List them in the PR, from
    `grep -rn "HydrangeaStreamKind\|HydrangeaPayloadKind\|case .nativeTranscript" hydrangea/Sources Sources`;
  - `hydrangea/Tests/HydrangeaProtocolTests/ProtocolABIFixtureTests.swift`: append only;
  - new `hydrangea/Tests/HydrangeaMeshTests/HydrangeaTraceHeadsFilterTests.swift`.
- Accept when:
  - the capability is absent from encodings when false, and every existing vector is
    byte-identical;
  - a decoder built from the pre-C3 enum (a test-local copy) decodes every reply and push this build
    sends to a peer without the capability;
  - a capable peer receives trace heads.
- **[x] Landed 2026-10-14 (uncommitted).** This also took in N2's store, journal and producer, as
  new files that are not yet wired into `HydrangeaNode.swift`.
  - **Store.** `HydrangeaTraceStore` opens the second root `hydrangea-trace/`.
    `HydrangeaSegmentSealing` (HydrangeaCore, new) is the public chunk-seal-store seam it uses.
  - **Journal.** `HydrangeaTraceJournal` keeps `open-g<generation>.jsonl` plus a `state.json`. The
    state is written before the head moves, so a crash between the two is repaired on the next
    open.
  - **Producer.** `HydrangeaTraceProducer` does the seal triggers, coalescing at seal time, the
    fence, the takeover gap and compaction at the cap.
  - **Capability.** The flag lives on `WireClientCapabilities` (the `Hello`), which is all the
    filter reads. `WireCapabilities` was not changed.
  - **Filter.** `ConnectionHandler` filters through `HydrangeaTraceHeads.visible`/`mayPush`.
  - **Not advertised yet.** No build sets the capability. N3 flips it in `PeerClient.Config`
    together with the routing, because until then a trace head received into the main store
    would land in its `heads.json`.
  - **Switch sites.** These are the only two: `PeerClient.isWriterBearingProjectContentHead` and
    the Store Viewer's stream label.

**N2. Trace store, journal, producer and fence.**
- Depends on T1, T2 and N1.
- Scope:
  - new `hydrangea/Sources/HydrangeaNode/Trace/HydrangeaNodeTrace.swift`: the actor, the ingest queue,
    hosting the correlator;
  - new `…/Trace/HydrangeaTraceJournal.swift`;
  - new `…/Trace/HydrangeaTraceProducer.swift`: seal triggers, chunk, seal, manifest, head advance,
    the `ownerChange` gap, compaction;
  - `hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift`: only constructing the second store at
    `hydrangea-trace/`, and the `trace` accessor;
  - new `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTraceTests.swift`.
- Accept when:
  - a journal survives a simulated crash, and its records are sealed on the next start;
  - seals happen on each trigger, on virtual time;
  - a takeover continues the chain under `generation + 1`, with the gap;
  - a superseded writer cannot advance the head;
  - compaction keeps every never-dropped kind, and re-encodes unknown kinds verbatim;
  - a `heads.json` written by this build in the **main** root is byte-identical to one written before
    N2.
- **[x] Landed 2026-10-14 (uncommitted).** The store, journal and producer came with N1. The rest:
  - **The node owns it.** `HydrangeaNodeTrace` (`HydrangeaNode.trace`) holds the ingest queue, the
    correlator and the producer. The queue is a nonisolated `yield` into a bounded buffer of 1,024
    batches. Batches past that are counted, and the next batch records `gap(ingestOverflow)` in every
    open session.
  - **Sessions.** A session opens on its first observation, under the fence generation the host's
    capturable sessions report. Observations for an unowned session are counted and dropped.
    Contexts are re-read every 10 s: a raised generation re-opens the chain through the takeover
    path, and a session no longer owned is sealed and closed. The fence is the higher of this host's
    generation and any trace head that replicated in, so a superseded producer keeps its tail
    local. Journals left by a crash are sealed on the next start.
  - **Correlation.** Agent signals drive the step clock. Shell and kernel events are placed against
    it. Writes are classified against the session's worktree, plus the roots from its latest
    `environment` observation. Kernel records are deduplicated by source identity (VM generation,
    `seq`, pid, type, path). A jump in `dropped` becomes `gap(kernelRing)` for every member session.
    A shared subject marks `gap(sharedSubject)` in the other members whose step it would have
    charged.
  - **Not done.** Resolver and binding observations are accepted and ignored until G1/A5.
  - **Construction.** `HydrangeaNode.init` builds the trace store (`hydrangea-trace/`, beside
    `durabilityStoreRoot`), the keyring, the replication, and the trace. Trace heads are pushed
    straight to peers, not as `headAdvanced` events, because the app's head observers serve the main
    root.
  - **The flag.** `Configuration.traceEnabled`, off by default and encoded only when on. The app
    reads it from `hydrangeaTraceEnabled`.
  - **Queries.** Not part of N2. N5 still owns `query`/`steps`/`stepSlice`/`stepSummary`/`coverage`.
    N2 exposes only `tail`, `storedEvents` (the chain plus the unsealed tail), `quiesce` and
    `legacyImportComplete` (the dual-read switch).
  - **Tests.** `HydrangeaNodeTraceTests`.

**N3. Replication routing, eviction and accounting.**
- Depends on N2.
- Scope:
  - `hydrangea/Sources/HydrangeaCore/HydrangeaSyncCoordinator.swift`: only the store routing by
    stream;
  - the node's fetch-serving path: only the main-then-trace lookup;
  - the eviction pass: only dropping the trace root's project directory, under the same ledger;
  - usage accounting: only summing both roots;
  - new `hydrangea/Tests/HydrangeaNodeTests/HydrangeaTraceReplicationTests.swift`.
- Accept when:
  - two fake nodes replicate a trace chain to R=2;
  - a third node without the capability receives no trace head, and keeps its `history` exchange;
  - evicting a project removes both directories;
  - the disk cap counts trace bytes.
- **[x] Landed 2026-10-14 (uncommitted), routed in the node rather than in
  `HydrangeaSyncCoordinator`.**
  - **The routing.** `HydrangeaNodeTraceReplication` is a second `HydrangeaSyncCoordinator` over the
    trace root. `HydrangeaReplicationGeneration` gives the main coordinator a transport whose heads
    replies have lost their trace heads (`HydrangeaTraceRouting.split`), and routes pushed trace heads
    to the trace coordinator. That covers every seam a peer head enters by: reconcile, push,
    backfill and holder confirmation. A reconcile reuses the main pass's heads reply, so there is no
    second round trip.
  - **Placement and accounting.** Placement is the main storage policy's hold decision, so the trace
    rides the project's R=2 set. Admission counts both roots against the one cap. The holding ledger
    stays in the main root.
  - **Serving.** `durabilityHeads` returns main heads then trace heads, which `ConnectionHandler`
    filters per peer. Manifest and shard fetches look in the main store first, then the trace store.
  - **Retention.** The eviction pass and `evictOrphanProjectStores` drop the trace root's project
    directory too. The GC pass runs the trace root's orphan collection over its own heads.
  - **The capability.** `PeerClient.Config` advertises `canServeHydrangeaTrace` from this slice on.
  - **Open (closed 2026-10-14).** The main runtime's own cap admission and storage snapshot counted
    only the main root. `HydrangeaService.setAuxiliaryUsage` now registers the trace root's strict
    usage (installed by the durability box when the service is created), and the budget, the cap
    admission and the storage snapshot all read `strictCombinedUsage()`: the two roots' bytes
    summed per project, so the main root's holding-ledger allow-list decides what counts (an
    owner's trace bytes are exempt like its other bytes; a mirrored project's count). The trace
    root is best-effort: an unreadable root adds nothing and never fails the main store's strict
    read. Tests: `HydrangeaServiceAccountingTests`.
  - **Tests.** `HydrangeaTraceReplicationTests`: R=2 replication and pushes, trace heads landing only
    in `hydrangea-trace/`, the replica set, the shared cap, eviction, and head reuse.
    `HydrangeaTraceCapabilityTests` covers the flag. A peer without the capability is
    `HydrangeaTraceHeadsFilterTests` (N1).

**N4. The legacy import.**
- Depends on T3 and N2.
- Scope:
  - new `hydrangea/Sources/HydrangeaNode/Trace/HydrangeaTraceLegacyImport.swift`: the port, the
    marker file, the watermark, `traceLaunchIDs`, the reconcile;
  - new `hydrangea/Tests/HydrangeaNodeTests/HydrangeaTraceLegacyImportTests.swift`.
- Accept when:
  - the import is idempotent;
  - counts are verified per session, and completion is refused on a mismatch;
  - dual-written rows are skipped;
  - rows written by a downgraded build are imported on the next start;
  - the eight-row `settings/import-markers.json` is untouched;
  - an upgrade→downgrade→upgrade round trip on a fake source loses nothing.
- **Landed with N3, 2026-10-14 (uncommitted).**
  - **The port and marker.** `HydrangeaTraceLegacyShellSource` and `HydrangeaTraceImportMarkerStore`
    live in `HydrangeaNode/Persistence/HydrangeaTraceImportMarkers.swift`. The importer is
    `Trace/HydrangeaTraceLegacyImport.swift`.
  - **Behaviour.** The marker has the §6.2 envelope plus the watermark, `traceLaunchIDs` and
    per-session progress. An imported page is sealed verbatim (generation 0, `seq` = row id) as the
    chain's next segment, under the current generation. Before sealing, the importer reads the chain
    back once, so a run interrupted between seal and marker never imports a row twice. A marker from
    another database (fingerprint) is never continued.
  - **Not imported yet.** Only sessions this host owns are imported. Others stay pending and fall back
    to `nash_event`.
  - **Tests.** All six acceptance points, plus refused completion on a count mismatch, in
    `HydrangeaTraceLegacyImportTests`.
  - **App side.** The app's GRDB reader came with this slice: `hydrashellLegacyRows` and
    `HydrangeaGRDBTraceLegacySource`, round-tripped in `TraceIngestWiringTests`. A2's dual-read in
    `HydrashellEventLog.hydrate` is still open.

**N5. The query surface.**
- Depends on N2.
- Scope:
  - new `hydrangea/Sources/HydrangeaNode/Trace/HydrangeaNodeTraceQuery.swift`: `query`, `steps`,
    `stepSlice`, `stepSummary`, `tail`, `coverage`, the LRU and `index.json`;
  - new `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTraceQueryTests.swift`.
- Accept when:
  - every filter is exercised;
  - paging is stable across seals;
  - a replica with the key answers from fetched segments, and one without it answers `keyMissing`;
  - `stepSummary` matches the summarizer on the same events.
- **[x] Landed 2026-10-14 (uncommitted).** The API is under §4.1, "As built". Where it differs from
  the plan:
  - **Files.** The pure half is `HydrangeaTrace/HydrangeaTraceQueryEngine.swift` (filters, paging,
    gaps, the coverage fold); the node half is `HydrangeaNode/Trace/HydrangeaNodeTraceQuery.swift`
    and `HydrangeaTraceChainReader.swift` (the LRU), not one `HydrangeaNodeTraceQuery.swift`.
  - **Additive DTO field.** `HydrangeaTraceQuery.fromMs`/`toMs` (the by-time-window query).
  - **`tail` stays as N2 left it** (a one-shot `HydrangeaTraceTail`); the stream is `liveEvents`.
  - **No `index.json` sidecar** (see "Cost" in §4.1).
  - **`overview(sessionID:)`** is new: one call for the step index, coverage, completeness, counts,
    `legacyImportComplete` and `live`.
  - **Tests.** `HydrangeaTraceQueryEngineTests` (12, the pure half) and `HydrangeaNodeTraceQueryTests`
    (10): every filter, paging across a seal, a replica with and without the key, a newer-format
    segment, `stepSummary` equal to the summarizer, and the live stream.

**N6. Moves carry the trace head.**
- Depends on N2.
- Scope:
  - `hydrangea/Sources/HydrangeaProtocol/Transfer/…TransferOffer…`: only the additive optional
    `traceHead`;
  - the transfer engine's source-lease hook: only the seal call;
  - a test appended to the transfer tests.
- Accept when:
  - an older offer decodes;
  - the destination's first trace manifest names the source's head as its parent;
  - a destination without the capability starts a new chain with `gap(ownerChange)`.
- **[x] Landed 2026-10-14 (uncommitted).**
  - **Wire.** `TransferOffer.traceHead: HydrangeaHead?` follows the `stepCheckpoint` pattern: default
    nil, encoded only when present, a malformed value drops only itself. An offer without it
    encodes to the bytes it always did; both `protocol-abi` corpora are untouched.
  - **Source.** `SessionTransferCoordinator` takes an optional `traceHandoff` (a
    `TransferSourceTraceHandoffProvider`). It runs once the lease is held and any step handoff has
    paused the agent, and before the copy is prepared, so the head covers everything the move
    carries. The node's closure is `HydrangeaNodeTrace.handoffHead`: it seals what is open
    (retrying while another seal is in flight) and answers the head, bounded to 3 s on the node's
    clock; on a timeout or any failure it answers nil and the move goes ahead with no head. A
    session with no open producer answers the head already held, if any.
  - **Destination.** The engine remembers the head of each accepted offer and calls `traceAdopt`
    only when the move **commits** (a cancelled or repeated one adopts nothing). The node records
    it; the next time the producer opens the session under the raised generation, the first
    manifest names that head as its parent. The parent need not be held yet (the chain reads as far
    as it goes until replication delivers the rest). No `ownerChange` gap in that case: the source
    sealed the head after the agent paused, so nothing after it is missing.
  - **No head.** The new chain opens with `gap(ownerChange)` when the session's generation is above
    the baseline (1) and nothing of its chain is held or offered. With an older head held (replicated
    ahead) it keeps N2's takeover gap, which records the time the held chain reaches.
  - **Turn numbers (found while doing A1).** The step clock numbered turns from 0 per process, so a
    restart, or a move, would have restarted at 0 and collided with turns already in the chain.
    `HydrangeaTraceAgentSignal.turnStarted(turnIndex:)` (additive) carries the host's own index (what
    `AgentStepCheckpoint.TurnPosition.turnIndex` is stamped with), and the app uses it, including on
    a mid-turn resume, so a continued turn keeps its number.
  - **Files.** `TransferMessages.swift` (the field only), `SessionCopy.swift`,
    `SessionTransferCoordinator.swift` (the provider type, one init parameter and one call),
    `HydrangeaTransferEngine.swift` (two optional dependencies, two call sites),
    `HydrangeaTransferDTOs.swift` was not needed. `HydrangeaNode.swift` builds the engine before the
    trace, so its closures go through a small bridge bound to the trace beside
    `traceAnnouncer.bind(self)`.
  - **Tests.** `TraceHeadTransferTests` (6), `HydrangeaNodeTraceTransferTests` (7), an appended
    `HydrangeaTransferDTOCodingTests` case, and a correlator test for `turnStarted(turnIndex:)`.

### Wave 3: the app (pre-C1, macOS VM)

**A1. Ingestion taps.**
- Depends on N2.
- Scope:
  - new `Sources/NucleicCore/AppStore+HydrangeaTrace.swift`: the mapping for every §3.7
    observation;
  - `Sources/NucleicCore/AppStore.swift`: only one call in `observeShellEvents`;
  - `Sources/NucleicCore/AppStore+HydrangeaGate.swift`: only one call in
    `hydrangeaGateEventsDidArrive`, plus the status-change feed;
  - `Sources/NucleicCore/Container/HydrangeaGateProjection.swift`: only adding `cgroupID`,
    `generationID` and `guestDropped` to `HydrangeaGateEvent`;
  - `…/HydrangeaGateCoordinator.swift`: only `deliver` filling those fields;
  - the session controller's event-append point: only forwarding the step-relevant kinds.
- Accept when:
  - a fake-gate container session produces a trace with correct step placement;
  - sink drops become gaps;
  - nothing on the main actor waits on the node.
- **[x] Landed 2026-10-14 (uncommitted); the gate and shell halves came with N2–N3.** The rest:
  - **Gate fields.** `HydrangeaGateEvent` now carries `subjectID`, `cgroupID` (nil when the kernel
    named none), `generationID` (the container VM generation its `seq` belongs to) and
    `guestDropped` (the ring's cumulative drop counter), all defaulted so every existing
    construction compiles unchanged and `id` is unchanged. `HydrangeaGateCoordinator.deliver` passes
    the generation it already had. The kernel observation is now one per (container, generation),
    so a VM restart, which reuses `seq`, is not read as a redelivery, and a jump in the counter
    becomes `gap(kernelRing)`.
  - **Agent events.** `SessionController.ingest` hands each canonical `toolCallStarted`,
    `toolResult`, `stepStarted`, `stepCompleted` and `runFinished` to `SessionTraceTap`, a
    process-wide listener the app installs only while the trace is on (a private turn's events are
    never forwarded). `turnCompleted` is deliberately not forwarded: the clock ends the turn on
    either, and forwarding both would record the turn's end twice. A run's start (`consume`, and a
    mid-turn resume) emits `turnStarted(turnIndex:)` with the host's own index. A4's step marks
    reach the correlator the moment a backend emits them behind `Configuration.stepBoundaries`;
    until then the tool-call clock runs.
  - **Owner decision, 2026-10-14.** `Configuration.traceEnabled` stays **off by default** until the
    query surface and the trace viewer land. Replication of other hosts' chains runs regardless of
    it. The `hydrangeaTraceEnabled` user default turns recording on for dogfood; every app tap
    (shell, gate, agent) and the viewer's dual-read install only while it is on.
  - **Tests.** `TraceIngestWiringTests` (now 16, Darwin, passing): the gate fields from a raw event,
    the kernel observation split by generation, the signal mapping, the tap.
  - **Not in the app yet:** the status-change feed (`environment` observations) and `agentPid`
    belong to A3.

**A2. The legacy source and dual-read.**
- Depends on N4.
- Scope:
  - new `Sources/NucleicCore/Persistence/GRDBMetadataStore+HydrangeaTraceLegacy.swift`;
  - `Sources/NucleicCore/HydrashellEventLog.swift`: only `hydrate` (the dual-read).
- Accept when:
  - real-GRDB round-trip tests (Darwin) import a seeded `nash_event` and read it back through the
    node;
  - `buildrun:` rows stay in GRDB only.
- **[x] Landed 2026-10-14 (uncommitted); the GRDB reader and its round trip came with N4.** The
  dual-read:
  - **Seam.** `HydrashellEventLog.hydrationSource` (nil by default) is where `hydrate` reads
    previous runs; with it nil `hydrate` is byte-for-byte what it was. Writes and deletes are
    unchanged: `nash_event` keeps its dual-writes.
  - **Decorator.** `HydrangeaTraceHydrationStore` (installed by `AppStore` only while the trace is
    on) serves a session from the trace once `legacyImportComplete` is true, and from the durable
    store until then or when the trace cannot be read (no project key here). It serves only events
    observed before this launch, because the trace also holds this launch's rows (they were
    ingested live) and the viewer's ring already has those.
  - **Rows.** A trace event becomes a viewer row through the live projection
    (`HydrashellEventLog.project` / `projectKernelGate`), so a restored row renders exactly as the
    live one did. Agent steps, environment changes, resolver answers and gaps other than a shell's
    dropped batch have no row and are skipped. A kernel `mount` row (kept by the import as an
    unknown `legacyKernel` body) comes back as a `mount` row.
  - **Not exact:** the viewer's environment label is rebuilt from the environment id, not stored in
    the trace, and a preview is the trace's 4 KiB cut, not the table's 64 KB.
  - **Tests.** `TraceIngestWiringTests` (Darwin, passing): hydrate unchanged with no source,
    fallback while the import is incomplete, trace-first after it, and the event→row mapping.
  - **Darwin status (verified 2026-10-14).** The whole shared tree, copied to the macOS VM's local
    disk, built with `swift build --build-tests`, and
    `swift test --filter 'TraceIngestWiring|HydrashellEventLog|HydrangeaGate|AppStoreHydrangea|Hydrate'`
    passed: 113 tests in 10 suites, including all 8 new `TraceIngestWiringTests` cases. (An earlier
    attempt that day found the VM at its concurrent-VM cap on seven tries.)

**A3. Gate projection for evidence.**
- Depends on A1.
- Scope:
  - `HydrangeaGateProjection.plan`: only the roots (every writable shared mount, within the 64-root
    cap) and the credential report-R rules;
  - `HydrangeaGateProviders`: only the new `writableMounts` and `credentialPaths` providers;
  - the CLI's exec start: only recording `agentPid`. First check that `LinuxProcess.pid` is the
    init-ns tgid.
- Accept when:
  - projection tests show the new roots and rules;
  - a write to the agent home is reported in observe mode, on a real container in the macOS VM with
    `-nucleic6` pinned locally;
  - the agent's own connects carry `agentRuntime`.
- **[~] Landed 2026-10-14 (uncommitted), except the real-container acceptance and the exec call.**
  As built:
  - **Roots.** `plan(…, sharedRoots:)`: a session container's roots are the members' worktrees and
    git dirs plus the provider's `sharedRoots` (the app passes the descriptor's writable mounts,
    only while the trace records). A mount a kept root already covers is skipped. Members' roots are
    never displaced; past the 64-root cap the broadest mounts go first and are named in
    `HydrangeaGatePlan.droppedRoots` (not pushed). Scratch boxes are unchanged. With no
    `sharedRoots` the plan is identical to before (existing goldens untouched).
  - **Credential rules.** `plan(…, credentialPaths:)` adds `HydrangeaGateRule.report(path:)`
    (subject 0, read, `enforce: false`) in every mode including `enforce`, never in `off`; a
    scratch box keeps only paths under its mounts; locks are capped first so report rules are
    never truncated. The app lists the agent home's credential files (`.credentials.json`,
    `.codex/auth.json`, `.nucleic-git-credentials`, `.netrc`, `.aws/credentials`,
    `.config/gh/hosts.yml`, private key names under `.ssh`, …) per session.
  - **Providers.** `HydrangeaGateProviders` gains defaulted `credentialPaths`, `sharedRoots` and
    `environmentChanged`. The coordinator calls the last after a push when the gate state, mode,
    roots, dropped roots, credential-rule count or member set changed (not for a changed subject
    count), as `HydrangeaGateEnvironmentChange`.
  - **Environment observations.** `AppStore.feedHydrangeaTrace(environmentChange:)` sends one
    `environment` per member session: coverage `shellCommands`+kernel facets (+`credentialReads`
    when rules exist; `fileWrites` removed when roots were dropped; shell-only when the gate is
    unavailable, off or failing; no shell facet in a scratch box), roots classified as
    worktree/gitDir/sharedMount against that member. No DTO changed, so the trace fixtures are
    untouched. `hostServices` is still empty (host-service connects read as private-network).
  - **agentPid.** `AppStore.feedHydrangeaTrace(agentExec:container:pid:)` records the CLI's pid
    (see §2.5; **the C1 exec site must call it with `LinuxProcess.pid` after the process starts**).
    The node keeps pids per container and session (a shared container serves several CLIs), keys
    layouts per session and environment (a host shell no longer replaces a container's roots), and
    forgets a session's pid at `runFinished`. Summaries and step flags now leave `agentRuntime`
    events out of `outsideWorktreeWrite` and `credentialRead` as well as `networkReach`, since the
    CLI's transcript writes and own login read would otherwise flag every step.
  - **Open.** Until the exec call lands the CLI's own writes/reads flag (a conservative false
    positive). A write to the agent home on a real container with `-nucleic6`, and the agent's
    own connects carrying `agentRuntime`, are unchecked.
  - **Tests.** Projection (`HydrangeaGateEvidenceProjectionTests`, 7), environment feed
    (`TraceIngestEnvironmentTests`, 2), summarizer (1), node (2).
  - **Close-out, 2026-10-20 (uncommitted).** No source change: the as-built above already covers the
    roots (worktree, git dir, scratch mounts, and the agent home, which is a writable mount of the
    session container at its host path), the report-only rules, and `agentPid` marking. Added tests,
    run on Linux (`HydrangeaWorkspacesTests` Gate|Projection, `HydrangeaNodeTests` Trace: 120 tests,
    20 suites, passing): `HydrangeaGateProjectionA3Tests` (normalization, dedup, relative paths
    dropped, scratch boxes ignore shared roots, locks never truncate credential rules, `off` carries
    neither), `HydrangeaNodeTraceAgentAttributionTests` (the agent pid's first exec, writes and
    reads are `agentRuntime`; a child pid and a missing agent pid are not; a canary written to a
    credential file appears in no encoded event, since a kernel record carries a path only), and an
    app test that the credential paths are normalized, unique and become report-only rules.
    GateGoldenTests and the trace fixtures are unchanged (the plan gained no field).
  - **Still open.** The engine's session exec must call `feedHydrangeaTrace(agentExec:container:pid:)`
    with `LinuxProcess.pid` (E1 owns the hook); until then the CLI's own events carry `unknown`.
  - **Owner acceptance (macOS VM, `-nucleic6` pinned locally, trace on via
    `defaults write <bundle-id> hydrangeaTraceEnabled -bool YES`).**
    1. Start a containerized Claude session and let it run one turn.
    2. In the session's shell run `echo x > ~/probe` (the agent home); the trace shows a `fileWrite`
       with scope `sharedMount`, verdict observed, in observe mode.
    3. Run `cat ~/.netrc` (create it first); the trace shows a `credentialRead` with `via: kernel`,
       the path, no contents, and the command still succeeds in `enforce` mode too.
    4. Check that the CLI's own connects and transcript writes carry `process.role = agentRuntime`
       (needs the E1 exec call), while the `cat` is `unknown`.
    5. Read the stored events (`trace` query) and confirm no token text appears.

**A4. The trace timeline viewer.**
- Depends on N5 and A1.
- Scope:
  - new `Sources/NucleicApp/Panels/TraceTimelineView.swift`;
  - `Sources/NucleicApp/Panels/HydrashellViewerPanel.swift`: only the mode switch;
  - `Sources/NucleicCore/LiveViews/ShellViewProducer.swift`: only sourcing from `tail` (built
    2026-10-16 with the B5 lane tail; see "`ShellViewProducer`" below).
- Accept when:
  - checked through `mac_vm_computer` on a seeded session, the timeline shows steps, flags, gaps and
    coverage;
  - `nashViewer` panel layouts persisted before the change still load.
- **[~] Built 2026-10-14 (uncommitted); not yet accepted on a seeded session.** Darwin: root
  `swift build --build-tests` and `NUCLEIC_CHANNEL=dev swift build --product nucleic-local` clean;
  `TraceViewerModelTests` (26) and `TraceIngestWiring` (16) pass, 42 tests in 2 suites. In the macOS
  VM (no Claude login, so no agent steps) the Trace tab was checked off (the empty state with the
  `defaults write … hydrangeaTraceEnabled -bool YES` command) and on (header "Complete — this Mac is
  recording the session", coverage line, the dual-read banner, a Turn with no steps yet). Steps,
  flags, gaps and coverage chips were **not** seen on screen: that needs a session with real
  steps, which the VM could not produce. Where it differs from the scope above:
  - **Files.** The pure model is `NucleicCore/Trace/TraceViewerModel.swift`; the SwiftUI is
    `NucleicApp/Panels/Trace/` (`TraceTimelineView`, `TraceTimelineRows`, `TraceTimelineController`),
    not one `Panels/TraceTimelineView.swift`. `AppStore.traceViewerSource` (a read-only
    `TraceViewerSource` over `node.trace`) is added in `AppStore+HydrangeaNode.swift`.
  - **Entry point.** The Hydrashell Viewer panel (`HydrashellViewerPanel`) gets an Events | Trace
    switch above its controls. It is shown only when the panel is not pinned to one environment
    (the VM Monitor's copies stay Events) and defaults to Events. Nothing in `PanelKind`,
    `PanelLayout` or `PanelChrome` changed, so the persisted `"nashViewer"` kind and every saved
    layout load unchanged. The switch itself is `@State`, not persisted.
  - **`ShellViewProducer`** was untouched by A4. **Built 2026-10-16 (uncommitted), with B5's lane
    tail:** the producer reads a `ShellViewSource` (`HydrashellEventLog` conforms unchanged).
    `NucleicLiveViewService`'s shell case asks `AppStore.shellViewTraceSource(for:)`, which answers
    a `ShellViewTraceSource` when the trace is on, this host is producing the session
    (`overview.live`) and `legacyImportComplete`, else nil and the view reads the ring through the
    original `ShellViewProducer(log:)` path. The trace source takes `liveEvents` first, pages the
    viewer kinds newest first (the newest 1,000 kept, every page counted into the totals), projects
    rows with `HydrangeaTraceHydration.record`, numbers them by cursor (generation in the high bits)
    under a fresh `trace-<uuid>` epoch, and stops following when its last observer leaves. A payload
    fetch whose epoch names an open trace source reads that source's rows. `ShellViewProducerTests`
    pins the fallback byte for byte against `ShellViewProducer(log:)` (snapshot and delta) and
    covers the trace source and a trace-backed view with its payload. Darwin-only tests, not run
    here (NucleicCore type-checks on Linux). The timeline viewer still reads this Mac's trace only.
  - **Shape.** Header (completeness line, per-environment coverage chips, counts), then per turn a
    spine of steps (`step N · tool`, flags as badges, the index's per-kind counts, open or closed)
    with bands between them: before the first step, between step N and the next, outside any turn,
    and imported history with no step clock. Events show as rows under their step with kind, verdict,
    environment and attribution badges (`late`, `overlaps 1, 2`, `shared identity`, `lineage`,
    `runtime`, `imported`). Gaps are drawn from `page.gaps` and the events together (deduplicated by
    cursor), as dashed orange rows that no filter hides. Steps stay in the spine under any filter and
    count the rows the filter hid and the indexed events older than what is loaded. Step numbers are
    A4's 0-based indices, shown verbatim, as B7 reads them.
  - **Loading.** `liveEvents` is taken first, then the newest 1,000 events (`order: .descending`),
    then live batches are merged by cursor in `TraceEventLedger`, which also drops the oldest past
    5,000 events and pages older ones on demand ("Load older events"). The overview is refreshed at
    most every 2 s while batches arrive.
  - **States.** Off (`Configuration.traceEnabled` false): says the trace is off by default while in
    development and shows `defaults write <bundle id> hydrangeaTraceEnabled -bool YES` (dev builds),
    with a copy button. Also: no chat open, node not started, project key missing on this Mac
    (`keyMissing`), read failed, and "nothing recorded yet".
  - **Dual-read.** While `overview.legacyImportComplete` is false the timeline adds a banner and a
    "From the shell log" band of the Shell Viewer's own rows (the `nash_event`-backed ring) beneath
    the trace's. Once true the band disappears.
  - **API gaps found (SDK untouched; worked around in the model).**
    - `HydrangeaTraceOverview` has no public initializer, so tests cannot build one; the model copies
      its fields into `TraceViewerOverview`.
    - `liveEvents` is actor-isolated, so a source seam must be `async` to subscribe.
    - No per-step event query for a viewer that wants one step's slice cheaply across a long session:
      the viewer filters the loaded ledger instead (`stepSlice` would re-fold the whole session per
      call). A step older than the loaded window shows its indexed count as "n more in older
      history".
    - `steps()`/`overview` give `counts` but not the `agentStep` `isError` flag; the model reads it
      from the loaded `toolResult` marker, so a failed tool in an unloaded window is not marked.
  - **For A5/A6.** Nothing to change in the viewer. A DNS-joined connect renders its hostname as the
    row title and `name exactAnswer` in the detail; a broker `credentialRead` shows `via broker`. Both
    already render from the existing bodies once they are ingested.

**A5. DNS wiring.**
- Depends on G1, A1, and the owner's `-nucleic7` publish.
- Scope:
  - `HydrangeaGateContainerTransport.swift`: only decoding the resolver and binding records;
  - the coordinator's binding table;
  - `ContainerEngine`: only setting `capture` on `config.dns`.
- Accept when:
  - in a real container, `curl https://example.com` yields a `networkConnect` with
    `hostname: example.com` and basis `exactAnswer`;
  - sessions that share a subject get `precision: exact`.
- **Workspace-side seam (built 2026-10-19 by C1 X1; the ingest and the publish remain A5's).**
  The gate files moved into the SDK (C1 W3/W5), so A5's "decode the records" scope now lands on
  these seams rather than `HydrangeaGateContainerTransport.swift`:
  - `HydrangeaGateStreamRecord` (`.events`, `.resolver(HydrangeaGateResolverRecord)`,
    `.binding(HydrangeaGateBindingRecord)`), in `HydrangeaWorkspaces/Gate/HydrangeaGateRecords.swift`,
    field for field the vendored patch #22 types.
  - `HydrangeaGateTransport.records(onRecords:)` and `HydrangeaGateGuestDialer.streamGateRecords`,
    both defaulted to the event batches alone; the Darwin dialer
    (`HydrangeaWorkspacesDarwin/Gate/LinuxContainerGateTransport.swift`) implements it over
    `LinuxContainer.gateRecords(onRecord:)`.
  - `WorkspaceHost.gateTransport(_:name:)` (by logical name; `NucleicWorkspaceHost` answers with
    the container engine's transport for the manager's physical name) and the convenience
    `WorkspaceHost.gateRecords(_:name:onRecords:)`.
  - Nothing subscribes yet: the coordinator still reads `events(onBatch:)`, `capture` is not set on
    the engine's DNS, and the trace ingests nothing new. A5 switches the coordinator (or the store's
    feed) to `records`, adds the binding table and sets `capture`, after the `-nucleic7` publish.
    Tests: `WorkspaceHostRoutingTests` (fake-fed record order through the host, defaults) and the
    Darwin dialer's record mapping in `LinuxContainerGateDialerTests`.
- **Pre-publish half, as built 2026-10-21 (uncommitted; Linux-validated, Darwin not run).** The part
  of A5 that needs no kernel publish:
  - **Subscription.** `HydrangeaGateCoordinator` now reads `transport.records(onRecords:)` instead of
    `events(onBatch:)`. A transport without resolver/binding records takes the defaulted
    events-only path, so every existing transport and test is unchanged. `.events` records are
    delivered as before; `.resolver` and `.binding` records go to the container's table, and a record
    of a replaced VM generation is dropped.
  - **The table.** `HydrangeaGateBindingTable` (`Gate/HydrangeaGateBindingTable.swift`), one per
    attached container generation, held in the coordinator's `Attached` state
    (`bindingTable(container:)` reads it). It keeps: address → answers (name, `afterSeq`, answered
    time, ttl); cgroup → (execID, subject) from binding records; pid → the named connects of the pid's
    current process. Bounds: 4,096 addresses (least recently answered goes first), 1,024 cgroups, 512
    pids × 16 contacts. Only rcode 0 A/AAAA answers with addresses are taken (the rest count in
    `ignoredAnswers`); names lowercase, trailing dot dropped.
  - **Time bound and order.** An answer names its address for `max(ttl, 600 s)`: within the TTL it is
    `exactAnswer` (one name) or `ambiguous` (several, newest first); past it, `stale`; past the
    retention the address is forgotten. Joining is by stream order (an answer names a connect only if
    its `afterSeq` is below the connect's `seq`), the same rule as the node's `HydrangeaTraceResolverJoin`.
    Records carry no pid (patch #22's resolver record has no requesting pid, and a binding is
    cgroup → exec/subject), so the pid view is built from the events: an `exec` of a pid, or a pid
    seen under a different cgroup, ends its previous process (pid reuse) and clears its contacts.
  - **Enrichment.** `HydrangeaGateEvent.resolution` (`HydrangeaGateNameResolution`: hostname, basis,
    candidates), nil unless the connect's `tcp4`, `tcp6`, `udp4` or `udp6` address was answered earlier on the stream.
    The coordinator names a connect as it delivers it; nothing else about the event changes, so the
    gate golden is unchanged. The node's join over `resolver` observations stays the chain's
    authority for `hostname`/`hostnameBasis`; the event field is the gate-side view (viewer/log), and
    the app's feed (`hydrangeaTraceKernelObservations`) does not read it (no edit to
    `AppStore+HydrangeaGate.swift` was needed or made).
  - **Not done, by design.** `capture` is not set on the engine's DNS and the resolver shim is not
    activated, so no resolver record ever arrives and the table stays empty in practice; the
    coverage table does not claim DNS attribution. The trace ingests nothing new (no `.resolver` /
    `.binding` observation is produced from the records yet).
  - **Tests.** `HydrangeaGateBindingTableTests` (Linux, HydrangeaWorkspacesTests): answer-before-connect
    naming; stream order beats arrival order; interleaved answers, bindings and events; ambiguity,
    newest first; TTL → stale → forgotten and a long TTL outliving the minimum retention; failed and
    non-address answers ignored; pid reuse by exec and by cgroup change; non-IP connects unnamed;
    bounds; and the coordinator fed a fake record stream (enriched event, no names without records).
    The Darwin dialer mapping test gained nil-exec binding, failed IPv6 answer and event-order cases
    (`LinuxContainerGateDialerTests`; Darwin, not run here). Trace fixtures, protocol-abi and
    `GateGoldenTests` untouched; `Gate|Record|Binding` (173 tests) and all of `HydrangeaNodeTests`
    (868) pass on Linux.
  - **What the `-nucleic7` publish unlocks.** Setting `capture` on the container's DNS (the
    `ContainerEngine` one-liner) so the shim relays answers; the app/node feed turning the records into
    `.resolver` and `.binding` observations (the node half exists); the real-container acceptance
    (`curl https://example.com` → `hostname: example.com`, `exactAnswer`); and flipping the coverage
    table's DNS facet.

**A6. Broker credential reads.**
- Depends on A1.
- Scope: only the credential-broker serve sites (token proxy, gh helper), with one ingest call each.
- Accept when: a token served to a session appears as a `credentialRead(via: broker)` in that
  session's trace.
- **As built 2026-10-19 (committed in 92eab9d5e0; Darwin tests left to CI).** Owner decision 2026-10-18: A6
  covers only credential deliveries with explicit session context; shared CLI/cache auth reads
  (the app's `gh` bridge, UI reads, the app's own host git) stay untraced.
  - **Wire.** Unchanged. `brokerCredentialRead(sessionID, label, consumer, atMs)` and its node
    mapping (`credentialRead`, `via: broker`, process `comm` = consumer, no path) already existed;
    `HydrangeaNodeTraceTests` gained a test that it lands in the named session only. Trace and
    protocol-abi corpora are byte-identical.
  - **The tap.** `BrokerCredentialTap` (in `GitHubCredentials.swift`, SessionTraceTap-style, one
    process-wide handler, one lock when none is installed). It carries session, label, consumer and
    time, never a value. Identical (session, label, consumer) deliveries inside 30 s coalesce to the
    first, so a turn's many token-bearing requests are one event. `AppStore.activateHydrangeaGate`
    installs it (`installHydrangeaTraceBrokerFeed`); the handler hops to the main actor and
    ingests only while the trace is enabled.
  - **Emission sites.**
    1. `ClaudeTokenProxy` (both serve paths) calls an optional `credentialServed` observer, with its
       consumer label `claude-token-proxy`, after a non-empty bearer replaced `Authorization`.
       API-key mode (no bearer) and an unbound proxy report nothing. The proxy has no request-level
       session metadata (it does not authenticate inbound requests), so attribution is by binding.
    2. Host proxy: `ClaudeCodeBackend.ensureHostTokenProxyBaseURL` binds the backend's `sessionID`
       to the observer right after construction; the proxy is per session.
    3. Container proxy: `startContainerTokenProxy` wraps the token provider
       (`brokerAttributed`) so a successful read reports for the backend's session.
    4. `GitHubCredentialProvisioner.provisionHost(_:session:)` reports `github-token` or
       `github-ssh-key` (consumer `host_exec`) when a session is passed and the env carries a
       credential; `NucleicPlatformTools.runOnHost` passes its session. Nucleic's own host git
       passes none. The container-side `provision` (spec-time file write in SessionController) is
       not a read and is not instrumented.
  - **Limitation.** The container proxy is one listener per container, and
    `ApprovalServerRegistry.acquireTokenProxy` keeps only the first lessee's token provider. Only
    that first lessee is attributed, and its trace also records tokens served to later lessees'
    requests; later lessees are unattributed. Fix path: per-lessee attribution in
    `acquireTokenProxy` when P11b reshapes the registry. `BrokerCredentialAttributionTests` pins
    that the first lessee is attributed.
  - **Tests.** `BrokerCredentialAttributionTests` (new, serial suite: tap delivery and coalescing;
    proxy serve reports consumer only and never the token; no report without a token or binding;
    bound host proxy; first-lessee wrapper; GitHub label never the value; no event for global or
    unconfigured reads), `TraceIngestWiringTests` (observation shape and a session-scoped
    `credentialRead` in a node trace), `HydrangeaNodeTraceTests` (broker mapping, other session
    empty). Run on Linux: the `HydrangeaNodeTraceTests` and `ProtocolABIFixture` filter passed
    (42 tests) and `NucleicCore` builds; the NucleicCoreTests above are Darwin-only.
  - **Darwin.** `swift test --filter 'BrokerCredentialAttribution|TraceIngestWiring|ClaudeTokenProxy|GitHubCredentials'`.

### Waits for C1 (engine-side capture)

- **E1. The engines feed the trace.** The gate coordinator, transport and exec binding move with
  `ContainerEngine` into `HydrangeaWorkspacesDarwin`.
  - The engine feeds `HydrangeaNodeTrace.ingest` directly.
  - A1's kernel half, A3's providers and A5 move with it.
  - The app taps for agent and shell events stay until A3 (runtime) moves them.
  - **[~] Built 2026-10-20 (uncommitted, Linux green, Darwin not run); the exec/stop half only.**
    C1's E1 row has the detail.
    - `HydrangeaWorkspaces/Trace/` holds `WorkspaceTraceSink` (a bounded queue over the port
      `WorkspaceTraceIngestPort`) and the engines' observer. `HydrangeaNodeTrace` conforms to the
      port, so the node needs no change to ingest.
    - The Darwin, host-kernel and microVM container engines and the app's macOS VM engine report an
      attributed exec once it runs, and a container stop, as ordinary `kernel` and `environment`
      observations. They are filed under the exec's session and placed on its step by `atMs`.
    - Engine records use the generation `engine:<n>` and their own sequence, never the gate's.
    - A gated container's exec is held back, because the kernel reports it. A stop records coverage
      `none` for the sessions that ran an exec there.
    - With the trace off the sink reads `disabled`; a full queue is a `deliverySink` loss.
    - **A1's kernel half, A3's providers and A5 did not move.** The gate coordinator's stream still
      reaches the trace through the app (`feedHydrangeaTrace(gateEvents:)` and the environment tap),
      so no tap was removed. `feedHydrangeaTrace(agentExec:)` has no caller; the agent-pid mark is A3's.
    - **A1's acceptance (Darwin, trace on) must confirm:**
      - a gated session container records each exec once;
      - an unavailable gate's execs are not lost: `kernelReports` is `gate != nil`, not the
        container's status, so they may be missing;
      - a stop's `none` coverage is replaced by the gate's next `environment` after a restart;
      - the engine's physical container name matches the gate's logical one;
      - a disabled trace leaves the node's `processedBatches` at 0.
- **E2. `hydrangead` traces without the app.** In D1, the runtime port's `shellObserved`, the
  runtime's agent events and the engines' kernel records all reach the same ingest.
- **E3. C4's sources.** KVM microVMs, the Hyper-V utility VM, ES in macOS VM guests, and the Linux VM
  shim report through §6's facets. Each needs only an observation adapter.
- **Not C1, but after it:**
  - B5 carries `HydrangeaTraceTail` to the standby. **Done 2026-10-16 (uncommitted):**
    `LaneFrame.traceTail`, `HydrangeaTraceFollowedTails`, the remote shell view on the tail (§4.1,
    §4.3 "With B5", HYDRANGEA_CONVERGENCE_B5_PLAN §11).
  - The optional kernel record v2 (§5.4) adds a `lineage` basis to the correlator.

### Validation

**SDK tasks** (T1–T3, N1–N6) run in a scratch `linux_container`:
- The scratch path is on the worktree mount.
- `TMPDIR` is on container-local disk, because the key-custody tests fail on virtiofs.

```sh
cd hydrangea
export TMPDIR=/tmp
swift build --scratch-path .build/c3
swift test --scratch-path .build/c3 --filter 'HydrangeaTrace|ProtocolABIFixture|HydrangeaNodeTrace|HydrangeaTraceHeadsFilter|HydrangeaTraceReplication|HydrangeaTraceLegacy|Transfer'
swift test --scratch-path .build/c3                     # the full SDK suite, before merging
cd .. && python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py --mode warn --strict-baseline
git diff --stat fixtures/protocol-abi hydrangea/fixtures/protocol-abi   # must print nothing
```

**G1** runs in a scratch container, under QEMU. Check `run-qemu.sh`'s usage line for the exact
suite argument.

```sh
cd hydrangea/os/kernel/test && ./run-qemu.sh vminitd-gate
```

**App tasks** (A1–A6) run in the macOS VM, through `mac_vm_exec`. Never run a bare `swift test` at
the repo root.

```sh
make test-compile && NUCLEIC_TEST_TIMEOUT=1800 make test
```

Then check end to end in a real container session, with `kernelGateMode=observe` and `-nucleic6` /
`-nucleic7` pinned locally:
1. Run `curl`.
2. Write a file in the worktree.
3. Write a file in the agent home.
4. Read the timeline and confirm all three appear with the right scopes.

**C3 is done when:**
- every pre-C1 task has merged;
- a container session on a Mac produces a replicated trace whose step summaries match a scripted
  workload: one clean step, one networked step, one write outside the worktree, one refused write;
- the `nash_event` import has passed the round trip on a real database;
- `vminit -nucleic7` is published;
- the explainer's "layers" beat has been re-audited against the code. (Milestone M3 needs C4 too.)

---

## 8. Risks, decisions, open points

### The two riskiest decisions

**1. A new stream kind in a second store root, behind a capability, instead of reusing an existing
stream.**
- **The danger is all-or-nothing decoding.** `HydrangeaHeadsReply.heads` and `heads.json` both fail
  whole on an unknown stream.
- **The failure mode.** One `trace` head leaked to a pre-C3 peer breaks that peer's entire heads
  exchange for the project, including `history` and snapshot durability. A leak could come from a
  missed filter, or from a new code path that builds heads replies.
- **Mitigations:**
  - the separate `hydrangea-trace/` root, so old builds never read trace heads or GC trace objects;
  - filtering at the single reply seam;
  - N1's old-decoder test;
  - auditing every exhaustive switch in one task.
- **Why not a lossy heads decoder instead:** it would only protect builds that already have it, so
  it cannot help peers in the field today.

**2. Window attribution plus tri-state evidence as the basis of B7's re-run.**
- **Each of these can make a step with a side effect look clean:**
  - steps are placed by ingest order and short grace windows, not by process lineage, because the
    kernel record has no `ppid` and no time;
  - subjects are per lock identity until G1;
  - ordinary writes are reported only under roots until A3;
  - the dead host's last moments may never replicate.
- **The plan answers each one conservatively:**
  - shell lineage;
  - `overlaps` charged to every overlapping step;
  - between-step events charged to the preceding step;
  - `sharedSubject` downgrades;
  - extended roots;
  - facets that refuse `notObserved` in shell-only environments;
  - a `gap` on every loss;
  - `unknown` wherever completeness is not proven.
- **The irreducible residual** is the events in the final window before a crash. Once B5 lands that
  window is about B5's streaming cadence. Until then, interrupted tool steps mostly come back
  `unknown`, so B7 asks.
- **This reads the owner's rule deliberately.** The rule says re-run "unless the trace *shows*…".
  The plan asks on positive evidence, and also asks when coverage is missing for a tool that can
  act.

### Other risks

- **Volume.** Builds touch tens of thousands of files.
  - Coalescing and directory aggregation bound the common case.
  - The 64 MiB cap, with compaction, bounds the rest.
  - Measure a real `npm install` before setting the defaults.
- **The plaintext journal on the owner.** It holds argv and paths, at the trust level `nash_event`
  already has. Replicas hold only sealed segments.
- **The `lateGrace` default (1.5 s) is a guess.** Set it from gate and hydrashell delivery latency
  measured during G3's dogfood week.

### Open points for the owner

1. **Wire and storage.** Approve the `trace` stream kind, the `traceSegment` payload kind,
   `canServeHydrangeaTrace`, and the separate `hydrangea-trace/` root (§3.2–3.3).
2. **vminit.** Approve vendored patch #22, and publish `-nucleic7` after `-nucleic6` (§5.4).
3. **App-scoped shell rows** (`buildrun:*`). Recommended: they stay in `nash_event` indefinitely, as
   an app store, rather than gaining a non-session trace stream.
4. **A superseded original's post-claim trace tail.** Recommended for v1: keep it locally only,
   rather than merging it as a writer-discriminated side lane.
5. **Git dir writes, for B7.** Should writes to the repo's common git dir (commits, refs) count as
   "outside the worktree"?
   - Recommended: ref updates ask, object-only writes do not.
   - C3 reports `gitDir` separately so B7 can choose.
6. **Optional kernel record v2** (`ppid`, boot-time ns) for lineage attribution. It needs the
   `nucleic-kernel` republish and the record ABI bump (§5.4).

## 9. Trace identity of the session container (2026-12-14; commit `8a7d6ff01`)

This section records the rules as they now are after the follow-up of OPT-0.2 (the tracker's Track O, 'OPT-0.2 follow-up: trace identity of the session container'). It adds to sections 0, 2.5 and 6 and replaces nothing in them; where an earlier sentence disagrees, this section is the later one. Source reports: `opt-trace-identity.md`, `opt-trace-identity-review.md`, `opt-trace-identity-fix1.md`, `opt-trace-identity-review2.md` in the notes folder.

**What did not change.** Redo's ask-or-rerun result is the same as before for every kind of step: after a takeover redo still re-runs on its own only a step made of nothing but read-only tools (Read, Grep, Glob, LS, TodoWrite) and asks about every other step. What changed is the reason a containerized step reads as it does, and that the trace no longer claims coverage it does not have. No public declaration, wire value, ABI fixture, capability name or protocol version changed; there are three new values in existing fields (below).

### 9.1 The rules as they are

- **The agent marker is fed once, per run.** The marker (the environment declaration that carries the agent's pid) is written at the one place that the five containerized backends share, the launch of the agent through `NucleicWorkspaceExec` (`Sources/NucleicCore/Trace/AgentExecTap.swift` holds the ledger of launches). A marked declaration vouches only for the steps of its own run: it counts only if it belongs to the step's turn, comes after the newest `turnStarted` of that turn before the step's window opens, and comes before any `turnStarted` of that turn at or after the window's opening (`nextRunStarted` in `HydrangeaTraceSummarizer.summary()`). A marker of another turn never counts. A marker declared in the middle of a step, in the same run, does vouch for it (the second review recommended keeping that reading; the strict reading is a one-line change and one changed existing test). The agent's start and end are noticed under the ledger's lock and applied in that order on the main actor by one consumer, and every launch carries an identity, so a late or repeated notice cannot bring an ended launch back.
- **The sentinel pid and the confirmed pid.** The marker first carries the sentinel pid `UInt32.max`, which no kernel record carries and which therefore hides no evidence. The real pid (the number in the guest's init pid namespace, which is what the gate's `task_tgid_nr` reports and what the containerization and microVM engines return as the process id) is declared only after the gate's own exec record for that pid, in that container, at or after the launch call, names the executable that the port launched (a name over 15 characters is compared by the kernel's UTF-8 prefix of 15 bytes; a cut inside a character gives no match). A mismatch, an older record, another container, a reused pid with another program, or an engine that cannot prove its pid (HostKernel and wslc) keeps the sentinel. When a container's gate leaves the active state, a confirmed real pid becomes the sentinel again (or nothing, if no agent is live) and is not confirmed again for that launch. The record ring that the match reads holds pid, container, executable name, comm and time only (at most 128 entries and 60 s), is cleared when a container's gate leaves `.active`, and is filled only from `feedHydrangeaTrace(gateEvents:)`, which returns first when the trace is off. A wrong pid would hide the connect of a tool (`agentRuntime` hides evidence in network reach, outside-worktree writes and credential reads), which is why the real pid waits for a match.
- **Shell events are filed under the container's name.** The agent's shell events (from the container's own shell) are filed under the environment `(kind container, id <the container's logical name>)` and no longer under `agent`. A scratch box keeps `container:<name>`. A dropped shell batch restores under the agent as well. The viewer's restore decides by the shape of the id in one place, `AppStore.hydrashellEmitter(of:)`: a bare logical name comes back as the agent's shell, `container:<name>` as a scratch box, and an old trace's row filed under `agent` still comes back as the agent.
- **The Linux guest declares under its own identity.** The guest endpoint pump (`VMGuestEndpointSecurityPump`) and the engines' observers declare a Linux guest under the `linux-vm:` identity with shell coverage and no longer under the macOS-VM identity. This is reached only on the typed exec path; a local session's `linux_vm_exec` and `mac_vm_exec` tools never reach the observer, so no reading changes today, and a VM used only through the tools declares nothing.
- **The gate's declared facets no longer include network.** The coverage a gate-active container declares in its `environment` event is built by `AppStore.hydrangeaTraceEnvironment` (`AppStore+HydrangeaGate.swift`): process exec, file writes (unless the roots were dropped), shell commands (unless the container is a scratch box) and credential reads (when rules exist). The line that listed `.network` is gone, by the owner's decision of 2026-12-14, "Stop claiming coverage, hook later": the gate hooks `connect` only (section 5; an unconnected `sendto` or `sendmsg` leaves no record), so a step whose only network effect is such a send would have read as no network reach observed. The viewer reads the container as "partial coverage · gate: …". When a kernel send hook exists, `.network` returns at that one line, with its comment.

New values in existing fields: a container's logical name as `environmentId` of an agent shell event (kind `container`); the sentinel `UInt32.max` as `agentPid` of an `environment` event (its safety meaning is in the tracker's 'Public and wire changes of wave B'); a declared facet set without `network`.

### 9.2 What a step reads now (measured by tests; default redo policy; facets network, outside-worktree write, git-dir write, credential read)

| Step of a new trace, gate-active container, trace on | Reads now | Before | Redo now and before |
|---|---|---|---|
| file edit, no shell command | unknown naming the container, then no, no, no | unknown naming the host, four times | ask, ask |
| shell command inside the worktree | unknown naming the container for network only, then no, no, no | unknown naming `agent` and the host, four times | ask, ask |
| `curl` (a connect record) | observed, no, no, no | observed, unknown, unknown, unknown | ask, ask |
| a send with no connect record | unknown naming the container | would have read not observed after the identity fixes alone (the withdrawn claim) | ask, ask |
| `host_exec` or `copy_artifact` | unknown naming the host, four times | same | ask, ask |
| a click in a macOS or Linux VM | unknown naming the VM | same | ask, ask |
| built-in tool in a host-run session | unknown naming the host, four times | same | ask, ask |
| only pure tools in a container | unknown, network only | unknown | re-run, re-run |
| Codex `fileChange`, Grok, ACP, WebFetch, WebSearch | unchanged | same | ask, ask |
| a trace recorded before the change | as recorded | same | unchanged |

*Added 2026-12-16:* the two VM rows above are as of `8a7d6ff01`. Since the Endpoint Security work (`d5198dbfa`) a macOS VM that a session executes in through the typed exec path reads differently when the guest's feed is on; section 10 below has the table.

### 9.3 The owner's acceptance check (a real run; trace on; a containerized Claude session)

Open the trace viewer on a turn that ran at least one tool. When the pid matched, the agent command's own rows (its writes under the agent home and its connect to the model endpoint) carry the "runtime" badge and the step's network and outside-write flags do not light for them; a `curl` that the agent runs shows its connect without the badge and flags the step. When the pid did not match (a wrapper, a HostKernel or wslc engine, a mismatched exec), those same rows show without the badge and flag the step, exactly as before: nothing was hidden. Also: the container's `environment` row reads "partial coverage · gate: …" (it no longer claims the network), and the agent's shell rows appear under the viewer's Agent emitter and not under the container's. **This check has not been run by anyone:** there is no containerized session in the build environment (the commit's tests use a fake provider).

### 9.4 Limits and open points of this change

- A trace recorded before the change keeps the network facet it was recorded with (no version marker), so a new-build standby that reads an old owner's trace may still read an unconnected-send step as not observed.
- The public constant `HydrangeaTraceCoverage.containerWithShell` (three engines advertise it; about 14 test files use it as "full") still lists `.network` and its doc still says "A gate-active session container with the shell"; it now disagrees with what the app declares. Changing it is a public behaviour change of an advertised capability: an owner question.
- The scratch box's shell identity is unchanged (the viewer tells it from the agent's shell by the shape of the id); when scratch boxes become resolvable targets their shell events and their declaration must agree, and the viewer then needs an explicit emitter field.
- Codex file changes (`fileChange` items are never announced, so their step start is untied and reads `unresolved`; the app would state the target on the step start itself, which changes the public doc of `case agent`: owner), Grok and ACP (no step markers, and their unknown-kind tool is named `Tool`) are unresolved.
- A wrapper that forks the agent command leaves the command's pid unclassified (conservative, as before). A standby without a joined lane tail reads the interrupted step as `unknown(openTail)` until B5's tail streaming.
- Not verified: pid agreement and the "runtime" badge on a real container, a real Linux guest through the new observer, and the order of the first gate declaration against the exec feed on a real start (a later gate declaration restores coverage and carries the mark; an earlier step then reads unknown, which is the safe side).
- The second review's notes: N1 (a gate re-declaration could carry a marker into the next run's turn if a backend ever tore down after the next `turnStarted`; not reachable today), N2 (the node keeps a real pid when a gate goes from active generation 1 straight to active generation 2), N3 (the long comment above `summary()`'s loop still states the rule without the next-run cut-off), N4 (the suite installs a process-wide tap, so a parallel suite could interleave), N5 (the ended-launch set holds 256 entries). Each is a follow-up in the tracker.

### 9.5 Corrections to earlier text of this document

Section 0 (the survey of the gate) says that the gate formats a connect address as `tcp4 …`, `tcp6 […]:p`, `unix` or `af=N`; since OPT-0.3.3 (`064fd0eee`) the gate also labels a connect on a UDP or UDP-Lite socket `udp4` or `udp6`, and the `networkConnect` family list in section 1.2 already holds both. "Unconnected UDP `sendto` is not hooked" is still true.

## 10. What the Endpoint Security feed changes in what a step reads (2026-12-16; the work landed as `d5198dbfa`)

This section adds to sections 6 and 9 and replaces nothing in them or in the 2026-12-16 note of section 6 (written by the chat that built the feed); where an earlier sentence disagrees, this section is the later one. It was written by the track that runs the architecture optimisation (Track O) from the code of the merged head `1edc02f1f`, and every cell below was read from the code, not run on a real guest: **nobody has run the guest's Endpoint Security client, its daemon or the host's drain against a real macOS guest** (real-guest acceptance is still open in the note of section 6). The tests that exist cover the pump, the capability and the mapper against a fake source (section 6), the guest's pure logic (`EndpointSecurityTests` is among the guest package's 50 tests, which pass on the Mac), the gated source (4 tests) and the wire version check (`MacVMAgentWireVersionTests`).

### 10.1 The feed in short, with where it is written

- **Where it runs.** Inside the macOS guest only: `HydrangeaVMAgentES` (`guest/NucleicVMAgent/Sources/HydrangeaVMAgentES/main.swift`), a root launch daemon nested in the agent app. The agent serves it to the host as the `es-events` op and the `es` object of `ping` (wire v4); `VZWorkspaceEngine.status(vm:)` and `drain(vm:afterSeq:maxBytes:)` (`VM/VZWorkspaceEngine+EndpointSecurity.swift`) are the host's source and the app reaches them through `MacVMManager.endpointSecuritySource` and `NucleicVMEndpointSecurity.TraceGatedSource` (`Sources/NucleicCore/Trace/NucleicVMEndpointSecurity.swift:66`).
- **Events.** Subscribed: exec, fork, exit, open, truncate, create, unlink, link, rename (`ESFeed.swift:12-22`). Kept as records: exec, and the write-like ones (an `open` only when its flags ask for write access, `EndpointSecurity.swift` `ESWriteOp.open(fflag:)`; so no read of any file is ever recorded, a credential read included). Fork and exit only maintain the table of the agent's own processes (`ESProcessTracker`): a record is kept only for a child of the agent's binary, its descendants and processes that Endpoint Security names as responsible to one of them. No socket, connect or DNS event is subscribed.
- **Coverage it lets the VM declare, and under which identity.** The environment is `(kind macVM, id mac-vm:<name>)`, one `environment` event per member session each time the verdict changes (`VMGuestEndpointSecurityMapper.swift`, `environmentRef`). Feed on (agent wire at least 4, state `active`, the reporting id equal to `xyz.blakeslee.hydrangea.vmagent.es`, the drain healthy: `VMGuestEndpointSecurityCapability.evaluate`, lines 120-142): `macGuestEndpointSecurity`, the facets `shellCommands`, `processExec` and `fileWrites`, level `partial`, gate `es:active` (`HydrangeaTraceCoverage.swift:62`). Feed off (no source, an unreachable or older agent, any other state, a mismatch of the id, a failed poll): `macGuestShell`, the facet `shellCommands` only, level `shellOnly`, gate `es:absent`, `es:notInstalled`, `es:awaitingApproval`, `es:notEntitled`, `es:notPermitted`, `es:failed`, `es:mismatch` or `es:unknown` (`HydrangeaTraceCoverage.swift:59`; capability lines 123-135). `network`, `dns` and `credentialReads` are never declared for a macOS guest (capability doc, line 80-83).
- **What is on by default.** Nothing reaches the trace by default: the host drains the feed only while the trace is on (`TraceGatedSource.drain` waits while `sink.status` is not `active`), the trace is off by default (`hydrangeaTraceEnabled`, `AppStore+HydrangeaNode.swift:2595-2600`), and a build carries the guest helper only with a provisioning profile and a real signing identity (`scripts/build-vm-agent.sh`). A guest of any other build reports `es:notInstalled`.
- **Which VMs are polled.** Only a macOS VM that the pump has learned: from a `kernel` observation under `mac-vm:<name>` with an `engine:` generation, which the engine's observer writes at the start of a typed exec (`VZWorkspaceEngine+Workspace.swift:178`; the lease grantor serving a guest and the exec adapter's `.vm` placement) (`VMGuestEndpointSecurityPump.swift:108-122` and `192-`). The `mac_vm_exec` and `mac_vm_computer` tools run through `MacVMManager.run` and `VZWorkspaceEngine.run` (`VZWorkspaceEngine.swift:951`), which never call the observer: a VM used only through them has no member, declares nothing and is never polled. The pump asks the status once, at the first member, and ends its task if the facets are not on (`VMGuestEndpointSecurityPump.swift:237-240`).

### 10.2 What a step reads now (default redo policy; facets in the order network reach / outside-worktree write / git-dir write / credential read; "unk(x)" = unknown naming x; "no" = not observed; "obs" = observed; trace on)

The reading of a facet is made in `HydrangeaTraceSummarizer.summary()`: evidence is the events of the step that match (`evidence(facet:matches:)`, line 426); otherwise the reasons are one `facetMissing(environment)` for every counted environment whose declared coverage lacks the facet, plus a gap, `openTail` or `basisNotA4` common to the step, and no reasons at all is `notObserved` (lines 426-441). `networkReach` reads the `network` facet (line 442), `outsideWorktreeWrite` and `gitDirWrite` the `fileWrites` facet (451, 462), `credentialRead` the `credentialReads` facet (466). The step's coverage and these reasons run over every environment the step counts (the VM, plus the host when an "own" call is not in a container, plus any live container), so a step that also counts an environment that lacks a facet reads unknown for that facet whatever the VM says; the rows below give the VM's own part.

| Step of a new trace | network / outside write / git-dir write / credential | What makes it so | Redo |
|---|---|---|---|
| A command in a macOS VM through the typed exec path, **feed on** (`es:active`), no write outside the worktree | unk(mac-vm:X) / no / no / unk(mac-vm:X) | declared facets lack `network` and `credentialReads` (`HydrangeaTraceCoverage.swift:62-63`), have `fileWrites`; the feed has no network or read event (`ESFeed.swift:12-22`) | ask (network reach) |
| the same, and a record of a write outside the worktree arrived in the step (scope from the roots the app supplies for the VM, `Roots`); for a write into the git dir instead: unk / no / obs / unk | unk / obs / no / unk | the kernel record `write` of the VM (`kernelRecords`) is an event of the step: `evidence` returns `.observed` for the facet whose scope matches (`HydrangeaTraceSummarizer.swift:451-465`) | ask |
| the same, **a gap in the step** (a `dropped` jump, a failed poll, a loss event, an open tail) | unk / unk(gap) / unk(gap) / unk | `common` reasons are added to every facet (`HydrangeaTraceSummarizer.swift:437-440`); a failed poll also turns the VM to shell only with a `kernelRing` loss (`VMGuestEndpointSecurityMapper.transition`) | ask |
| the same, **feed off** (any `es:` gate other than `es:active`) | unk(mac-vm:X) x4 | declared coverage is `shellOnly` | ask |
| a macOS VM whose daemon was not active when the VM's first member session started (the pump's one status check) | unk x4, for the whole run of the VM | `VMGuestEndpointSecurityPump.swift:237-240`: it never asks again until the VM is started again | ask |
| a step that uses a macOS VM only through `mac_vm_exec` or `mac_vm_computer` (a click, a command) | unk(mac-vm:X) x4 | the VM is never a member, so it declares nothing and is not polled; the tool's target is stamped with the VM and reads `declared[id] ?? event coverage` = unknown (section 9.2) | ask |
| a macOS VM served to another device by a lease | as the rows above, filed by the lease's owner | for a VM that the lease tap hosts, the records and the environment go to the tap instead of the local trace (`VMGuestEndpointSecurityPump.emit`) | ask |
| a Linux VM, either path | unk(linux-vm:X) x4 | declared shell only, gate `es:absent`, by `learnLinux` (`VMGuestEndpointSecurityPump.swift:177`); a Linux guest has no feed | ask |
| `host_exec`, `copy_artifact`, a built-in tool of a host-run session | unk(host) x4 | the host never declares and nothing observes it | ask |
| a gate-active container | as section 9.2 | unchanged: the kernel gate, not the feed | ask |
| only pure tools | as before | unchanged | re-run |

Redo's ask-or-rerun result is therefore unchanged for every kind of step. What changed is one reading and its reasons: the first two rows (a macOS VM step with the feed on) turn the VM's file-write facets from unknown into evidence and shrink the reasons from four to two (network reach and credential reads, each naming the VM).

### 10.3 What old traces read

A trace recorded before the feed existed holds, for a macOS VM that a session executed in, either a shell-only `environment` with gate `es:absent` (written by every build since `821070a8c`) or no declaration at all, and no record with an `es:` generation; it reads as recorded, because no event or declaration is rewritten and no new wire value exists (the feed's records are ordinary `kernel` observations; the corpus `hydrangea/fixtures/vm-guest-es/v1` pins the guest's lines and the `trace/v1` and protocol ABI corpora did not change). A trace recorded by a build with the feed, read by a standby of an older build, shows the same events and the environment as declared; the older build has no reason to read them differently. A feed record that an old build already filed under an `engine:` generation cannot collide with it (the feed's generation is `es:<bootID>`).

### 10.4 Limits

- **Never run on a real guest.** The guest's client, the daemon and XPC pair, the provisioning of the daemon (recipe 22, Phase 7e), the Full Disk Access row and the signing have been built and read, not run. The platform plan's tracker (Track O, 'Verification of 2026-12-16, second part') lists what was built and tested on the merged head.
- **The status is asked once.** A daemon that is not `active` when the VM's first member session starts is not looked at again (`VMGuestEndpointSecurityPump.swift:237-240`); the guest retries a missing Full Disk Access every 30 s, so a late `active` is lost until the VM is started again. A change of the pump to ask again while the state is retryable would remove it; it is a follow-up and belongs to the real-guest acceptance.
- **Scope of evidence.** "Not observed" for a macOS VM's file writes means "not written by the agent's own process tree": a write by a GUI action, by a login-session process or by anything the agent did not start is not in the feed (`ESProcessTracker`). Writes under `/dev/` and hydrashell's spool are dropped as plumbing (`ESTargetFilter`). An open with write access is a write even if no byte was written.
- **Double evidence of an exec.** A guest with the feed on records an exec twice for a step, `engine:` and `es:` (the open `kernelReports` item of Brief F); conservative, and it does not change a reading.
- **Shared VM.** An event names no session, so it is charged to every member of the VM, and the node's shared-subject path downgrades the VM when more than one session touched it.
- **Bounds.** The guest ring holds 65,536 lines or 16 MiB, the tracker 32,768 processes, one drain at most 256 KiB by default (4 MiB at most); what the host did not take in time or Endpoint Security dropped reaches the trace as a `dropped` jump, which the node turns into a `kernelRing` gap in every member.
- **Network, DNS and credential reads** of a macOS guest stay absent with or without the feed; the host is not observed at all; the MDM policy lane (Lane A) has no row for the helper.
- **Text to correct in the note of section 6** (not rewritten here, being the other chat's text): its 2026-12-16 entry says "(uncommitted at writing)"; it landed as `d5198dbfa`. And the table of section 6 ("macOS VM: processExec + fileWrites + shell (ES), no network" after C4) is true as built and not yet shown on a real guest.
