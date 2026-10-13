# Nucleic — Agent Evacuation (Hydrangea)

> **Status (2026-09-26): requirements draft; nothing built.** This doc specifies **Evacuation**:
> the host that owns live agent sessions sees that it is about to become unavailable — the
> battery is running out, the lid closes while unplugged, the OS announces a shutdown, a runner
> is being scaled away, or a person says "Evacuate this Mac" — and moves those sessions to other
> mesh members **while it is still alive to hand them over**. It is the proactive half of
> continuity. The reactive half, [AGENT_RESUSCITATION.md](AGENT_RESUSCITATION.md), rebuilds
> sessions whose owner vanished without warning, and stays the fallback for everything
> Evacuation cannot move.
>
> **Owner direction (2026-09-26):** Evacuation is implemented **at the Hydrangea SDK layer**
> (`HydrangeaNode`) and is triggered **proactively by the host machine's own condition**. Nucleic
> supplies product policy — what an agent does before it leaves, what the user sees — through
> delegates.
>
> The name is deliberate. An agent in the middle of a task is treated the way we would treat a
> person in a storm's path: move it while the roads are still open, send it somewhere safe, and
> account for everyone who could not leave. Resuscitation is the rescue team that goes in
> afterwards.
>
> **Drills (added 2026-09-27):** [R19](#r19-drills-rehearsing-emergencies) adds a developer tool
> for rehearsing emergencies. It can fake the host's condition, inject faults, and play scripted
> scenarios, either on one machine or on a disposable mesh. Drills cover every automatic transfer:
> Evacuation's triggers and the reactive paths, including Resuscitation. Nothing in them is
> reachable in a shipped build.
>
> *Status (2026-10-09), platform plan F5:* the scenario model and codec
> (`HydrangeaProtocol/Drills`), the node seam (`HydrangeaNode/Drills`: `Configuration.drills`,
> nil by default; the drill controller with its expiry, overlay and fault points; a virtual
> clock) and the **node runner** (`HydrangeaNodeTests/Drills`) are built. Six scenarios run in
> `swift test`: `sudden-death`, `asleep-in-bag`, `observer-partition`, `battery-lies`,
> `lan-blip-false-positive` and `sub-second-path-takeover`. Their safety expectations pass today.
> Their liveness expectations name the capability they need (`automaticFailover`,
> `subSecondDetection`, `hostConditions`, `evacuation`) and report pending until B1 and B4 land.
> The simulated condition source has nothing to wrap until `HydrangeaHostConditionSource` exists
> (B1 TODO). *Fault points wired (2026-10-09):* `HydrangeaNode.drills` holds the controller, and
> two points now act on real code: `blackout(seconds)` drops every accepted mesh connection
> without a goodbye and refuses new ones until the drill clock passes the deadline, and
> `cutAt(step)` aborts a move at the named 2PC step through the transfer persistence seam, in
> `blackout-reconnect`, `cut-at-offering` and `cut-at-tombstoned`; `refugeRefuses`,
> `refugeDeparts` and `windDownHangs` stay inert until their production code exists. Not built: the pure runner, the live runner, `hydrangea-drill`, the Drills section,
> the recorder and the drill mesh.
>
> *Capability split (2026-10-09, owner decision):* the drill capability `evacuation` now means
> evacuation started by R4's **automatic** triggers (E4, platform plan B3). Explicit,
> user-requested evacuation (R5, R11, E2) is the new capability `manualEvacuation`, which B1
> declares once its runner runs the sweep. The raw value `evacuation` is unchanged, so
> `battery-lies.json` stays as it is and its `evacuationStarted` expectation ("12 % with 30
> minutes left is Soon") stays pending until B3.
>
> *Drills (2026-10-13), B3:* the node runner now declares `evacuation`. A scenario whose
> expectations name it turns each node's automatic evacuation on; the runner feeds every host's
> condition (`set`, `ramp` and `announce` steps, through the simulated source) to a real node's
> trigger table, which starts real runs over the fake mesh, with the bridge's simulated lease and
> `departing` on the host's card. `sigterm` calls the node's termination path. `battery-drain`,
> `lid-then-unplug`, `os-shutdown` and `runner-sigterm` are new and pass, and `battery-lies` now
> starts its evacuation at Soon (`promoted` counts only the sessions the evacuation left behind).
>
> **Platform decision (2026-10-08):** mid-turn moves become a **step-boundary handoff** instead of
> R7's interrupt and continuation prompt. The source pauses at the next tool-call boundary, the
> transfer carries an `AgentStepCheckpoint`, and the refuge continues the same turn. R7's
> interrupt path stays the fallback for backends without the step capability. This needs the
> agent-runtime port in the SDK and the mid-turn resume spike; see
> [HYDRANGEA_PLATFORM_PLAN.md](../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md) A4–A5 and B2.

Builds on:
- [MESH_TRANSFER.md](MESH_TRANSFER.md): the cooperative, source-driven transfer that performs
  every individual move. Evacuation adds *when*, *how many* and *to where*, never a new data path.
- [HYDRANGEA_QUEUE.md](HYDRANGEA_QUEUE.md): between-turn rebalancing, whose sweep Evacuation
  generalizes from "one session, if it's clearly better" to "everything, now".
- [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md): the replicated shard substrate that lets
  Evacuation pre-stage, and is the safety net when an evacuation is cut short.
- [HYDRANGEA_SDK_DESIGN.md](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md): where the node facade, its
  delegates and its settings live.

---

## 0. Thesis

**A host that is about to disappear usually knows first.** Batteries drain over hours. Lids close
before the machine sleeps. Operating systems announce shutdowns. Cloud schedulers send SIGTERM
before SIGKILL. In each of those moments the owner is still **alive**, and a live owner can run the
transfer engine that already exists:
- a tombstone written before commit;
- a git bundle;
- a quiesce commit that captures uncommitted work;
- relaunch recovery.

None of that needs a new safety primitive.

| | Evacuation (this doc) | Resuscitation ([AGENT_RESUSCITATION.md](AGENT_RESUSCITATION.md)) |
|---|---|---|
| Owner when the decision is made | **alive**, and knows it is leaving | **gone** (dead, asleep, partitioned) |
| Who moves the session | the owner, through the existing source-driven 2PC transfer | an elected survivor, rebuilding from mirrors and shards |
| Single-writer protection | the existing `movedToDeviceID` tombstone, written before commit | a **new** per-session owner-generation fence (not built: `ownerGeneration` is still the constant 1) |
| Work lost | none expected for a quiescent session: its uncommitted edits are committed before bundling | up to one snapshot cadence (~20 s), plus whatever turn was in flight |
| A session mid-turn | wound down to a turn boundary first (R7), then moved | its turn is lost; it resumes from the last snapshot |
| Split-brain exposure | none: the owner hands over deliberately | the core risk the fence exists to prevent |
| Detection latency | zero: the host raises its own trigger | `T_dead` (45 s), then confirmation, then election |
| Buildable today | **yes**: every move uses shipped code | no: blocked on [SHARDING §15](HYDRANGEA_SHARDING.md#15-phasing-parallel-track-to-agent_resuscitation-10-per-d12-integration-at-phase-4) phase 4 and the fence |

**The rule: evacuate first; resuscitate only what couldn't leave.** Evacuation is the primary
continuity mechanism because it is cheaper, safer and loses nothing. Resuscitation is the net
beneath it. It covers two cases: sudden loss (a kernel panic, a pulled cable, a battery whose
estimate was wrong), and the sessions an evacuation strands (R13).

### 0.1 Vocabulary

| Term | Meaning |
|---|---|
| **Evacuation** | One run of the node's sweep that moves some or all of this host's sessions elsewhere. It is started by a host condition or by a person. |
| **Evacuee** | A session selected for an evacuation. |
| **Refuge** | A peer that receives an evacuee. A **preferred refuge** is one the user named, or an always-on host. |
| **Trigger** | A host condition that starts, prepares or cancels an evacuation (R4). |
| **Urgency** | How much time there is. **Explicit**: a person asked, and the timing is theirs. **Imminent**: minutes or less. **Soon**: tens of minutes. **Advisory**: prepare only; never moves a session. |
| **Evacuation plan** | The assignment of evacuees to refuges, in order, with anything that cannot move listed as stranded. It can be computed as a dry run. |
| **Stranded session** | An evacuee that cannot leave. Its reason is recorded (R13). It stays owned by the departing host and becomes a resuscitation candidate. **Stranded by sleep** means the host slept before the move finished. |
| **Departure notice** | The additive `departing` field on this host's presence card (R8). It tells peers to stop sending work here and what is about to happen. |
| **Evacuation bridge** | A bounded hold on system sleep, through Smart Sleep's helper lease, that keeps a closing laptop awake just long enough to finish evacuating (R10). |
| **Return hand-off** | Moving evacuees back once their original host is healthy again (R12). |
| **Drill** | A developer's rehearsal of an emergency: simulated host conditions and injected faults, played from a scenario or by hand (R19). Everything a drill touches or emits is marked as a drill. |
| **Scenario** | A versioned drill script. It names the roles each host plays, the sessions to create, a timeline of conditions and faults, and the outcomes expected. |
| **Fault** | A failure injected by a drill: a crash, a freeze, a partition, a slow link, a refuge that refuses, or a turn that will not stop. |
| **Drill session** | A throwaway session that a drill creates and tags. By default a drill moves only drill sessions. |
| **Drill mesh** | A disposable mesh of `nucleicd` nodes with their own identities, built by the drill harness. It is the only place a drill may kill or partition a host. |

---

## 1. Where we are

### 1.1 Built: what Evacuation composes

| Piece | Where | What Evacuation uses it for |
|---|---|---|
| Source-driven 2PC session transfer | `HydrangeaNode.transferSession` ([HydrangeaNode.swift:422](../hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift)). App driver: `AppStore.moveSession` ([AppStore.swift:25132](../Sources/NucleicCore/AppStore.swift)). | Every individual move. The quiesce commits uncommitted work first (`.auto(message: "nucleic: transfer snapshot")`, best-effort, [AppStore.swift:25050](../Sources/NucleicCore/AppStore.swift)). The tombstone is written before commit, and `recoverInterruptedTransfers` ([:24717](../Sources/NucleicCore/AppStore.swift)) recovers after a relaunch. |
| Transfer eligibility | `TransferClassifier.sourceReject` ([TransferClassifier.swift:36](../hydrangea/Sources/HydrangeaTransfer/TransferClassifier.swift)); the app's source lease `HydrangeaTransferPayloadDelegate.acquireTransferSourceLease` ([HydrangeaTransferPayloadDelegate.swift](../hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferPayloadDelegate.swift)) | Deciding what can leave. Today a session mid-turn is rejected as `.notQuiescent`. |
| Bulk hand-off | `AppStore.transferableSessions` / `moveSessionsToPeer` ([AppStore.swift:25229](../Sources/NucleicCore/AppStore.swift), [:25254](../Sources/NucleicCore/AppStore.swift)); `HandoffSheet` ([RemoteAccessView.swift:610](../Sources/NucleicApp/RemoteAccessView.swift)) | The manual precursor of "Evacuate this Mac": sequential, one destination, quiescent sessions only. |
| Node rebalance sweep | [HydrangeaNodeRebalance.swift](../hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodeRebalance.swift), fed by `AppStore.nodeRebalanceCandidates` ([AppStore.swift:28102](../Sources/NucleicCore/AppStore.swift)) | The sweep skeleton Evacuation generalizes: single-flight `rebalancingSessions`, and a committed-but-unconfirmed move counted as moved with `ackPending`. Also its test seam, `@TaskLocal rebalanceTransferOperation`. |
| Pure placement | `MeshDispatchScorer` ([MeshDispatch.swift:14](../hydrangea/Sources/HydrangeaProtocol/Sync/MeshDispatch.swift)), `rebalanceTarget` ([:266](../hydrangea/Sources/HydrangeaProtocol/Sync/MeshDispatch.swift)) | The scorer that refuge ranking extends (R6). |
| Presence | `RunnerPresence` ([MeshCastChannels.swift:305](../hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift)); `WireCapabilities.canReceiveSessionTransfer` ([WireMessages.swift:191](../hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift)) | Who can be a refuge, and where the departure notice goes (R8). |
| Shards and the transcript mirror | [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md) (all phases except 4); `TranscriptMirrorStore`; mirror adoption when the offer arrives (`alreadyHaveItems`, [HYDRANGEA_QUEUE §4](HYDRANGEA_QUEUE.md#4-casting-keeps-the-transcript-everywhere-cheap-moves)) | Cheap moves: usually only the git bundle streams. Also the fallback when a host dies mid-evacuation. |
| Smart Sleep | [SleepBlocker.swift](../Sources/NucleicApp/SleepBlocker.swift) plus `NucleicPowerHelper`'s `pmset disablesleep` lease ([main.swift:82](../Sources/NucleicPowerHelper/main.swift)); Windows `PowerBlocker` ([PowerBlocker.swift:27](../Sources/NucleicCore/Windows/PowerBlocker.swift)) | The bridge that keeps a closing laptop awake long enough to evacuate (R10). |
| Node-owned settings | `HydrangeaNodeSettings` ([HydrangeaNodeSettings.swift:24](../hydrangea/Sources/HydrangeaNode/Persistence/HydrangeaNodeSettings.swift)), `applySettings`, the `settingsChanged` event ([HydrangeaNode.swift:43](../hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift)) | The pattern evacuation settings follow (R16). |
| Phone routing of a transfer request | iOS sends `.requestSessionTransfer` to the Mac that owns the session ([RemoteStore.swift:3010](../ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift)) | Proves the routing shape. The owner refuses the request, though (§1.2 item 7). |
| Test and simulation seams | Injected time: `HydrangeaNodeClock` (`now`, `sleep`), held in `HydrangeaNodeServerDependencies.clock` ([HydrangeaServerLifecycle.swift:129](../hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift)). Test helpers: `NodeTestClockProbe` and `NodeTestSuspensionGate` ([HydrangeaNodeTestSupport.swift:495, :448](../hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift)). Scripted agents: fake-claude fixture directives ([FakeClaude.swift](../Sources/fake-claude/FakeClaude.swift)). A headless phone: [`nucleic-smoke`](../Sources/nucleic-smoke). Network faults: the netns + nftables harness in [scripts/nat-sim](../scripts/nat-sim/README.md). Throwaway data roots: `NUCLEIC_DATA_DIR` ([NucleicPaths.swift:24](../Sources/NucleicCore/NucleicPaths.swift)). Inspection: the Hydrangea Mesh Viewer and `MeshDiagnostics`. | The foundations drills build on (R19). None of them can fake a host condition yet, and outside `swift test` none of them can pause, crash or partition a host. |

### 1.2 Missing: what this doc requires

1. **No model of the host's condition.** `PowerSource`
   ([AppleIntelligence.swift:1016](../Sources/NucleicApp/AppleIntelligence.swift)) is a poll-only
   helper in the macOS app target, and it exists only to choose an Apple Intelligence route.
   Nothing observes lid state, battery trend, thermal pressure, a pending shutdown or runner
   termination, and nothing reaches the node.
2. **No triggers.** The app has two lifecycle hooks:
   - `didWake` → `reconcileMeshAfterWake`
     ([NucleicApp.swift:453](../Sources/NucleicApp/NucleicApp.swift));
   - `willTerminate`, which only stops MCP ([:468](../Sources/NucleicApp/NucleicApp.swift)).

   `nucleicd` handles SIGTERM (pool stop, container sleep) with a clean exit that flushes
   transcripts and closes the relay ([Nucleicd.swift:256](../Sources/nucleicd/Nucleicd.swift)). It
   does not evacuate, and it takes no final shard snapshot.
3. **No plan with several destinations.** The bulk hand-off sends everything to one peer, one at a
   time. The rebalancer moves one session at a time, and only when the target wins by a margin.
4. **No way to move a session mid-turn.** Such sessions are rejected (`.notQuiescent`), and nothing
   deliberately winds a turn down to a boundary.
5. **No departure signal.** Peers learn a host has gone only when its connection drops, and keep
   dispatching to it until then.
6. **Rebalance never moves what Evacuation must move.** The node and `nodeRebalanceCandidates`
   both require a persisted `originDeviceID`, so sessions started **Here** (on this device rather
   than dispatched through Hydrangea) never move. Autoship sessions and sessions whose user is
   typing a follow-up are excluded as well.
7. **The phone cannot ask.** The owner's `requireTransferPeer`
   ([ConnectionHandler.swift:993](../hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift))
   requires `.control` scope **and** `canOwnSessions`, so the phone's routed
   `requestSessionTransfer` is refused. There is no verb for asking a host to evacuate.
8. **Every move still streams the native (agent-memory) transcript.** The shard layer now
   mirrors it, but the importer adopts only the canonical transcript mirror. The largest item in
   the move is therefore sent at the worst possible moment.
9. **The roles a host holds are not handed over.** A host can be a project's lock authority
   ([SHARDING §17.3](HYDRANGEA_SHARDING.md#173-the-lock-authority)). If it leaves, sessions on
   other hosts show "Waiting for the lock authority (…) — it is currently unreachable"
   ([AppStore.swift:9983](../Sources/NucleicCore/AppStore.swift)) and wait until it returns,
   because the authority election is not built.
10. **No way to rehearse an emergency.** Every R4 trigger needs the real event: a battery drained
    to 10 %, a lid closed on battery, an OS shutdown, a runner scaled away. Every reactive path in
    AGENT_RESUSCITATION needs a host that really dies. The §1.1 seams are reachable only from
    `swift test`. A developer therefore cannot watch a running build go through an emergency
    without causing a real one.

---

## 2. Requirements

Each requirement ends with its acceptance test. Terms:
- **node**: `HydrangeaNode` in `hydrangea/`;
- **app**: Nucleic (`NucleicCore` / `NucleicApp`);
- **delegate**: a protocol the app implements for the node.

### R1. It lives in the SDK

- **Node code.** The sweep, the plan, the trigger policy, the departure notice and the budget
  live in the node, in a new directory `hydrangea/Sources/HydrangeaNode/Evacuation/` beside
  `Dispatch/HydrangeaNodeRebalance.swift`.
- **Pure code.** The host-condition value (R2), the trigger function (R4) and refuge ranking (R6)
  live in `HydrangeaProtocol` beside `MeshDispatchScorer`, so every platform and every test
  computes them identically.
- **Twins until the cutover.** Until [SDK_DESIGN §9](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#9-phasing-summary--risks)
  Phase 8 retires the app copies, each new node file needs:
  - a twin under `Sources/NucleicCore/Node/Evacuation/`;
  - an entry in the `NODE_FILES` manifest of
    [`tools/hydrangea-convergence/check.py`](../tools/hydrangea-convergence/check.py).
- **The app acts only through delegates.** A new optional `HydrangeaEvacuationDelegate` covers:
  - candidates, with their eligibility facts;
  - winding down a session mid-turn;
  - continuing the session after it arrives;
  - user-facing events.

  A nil delegate means the node neither evacuates nor advertises that it can.
- **The capability is keyed by the delegate, not by `HydrangeaNode.Profile`.** The profile
  deliberately governs dispatch only
  ([HydrangeaNodeConfiguration.swift:73](../hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift);
  [SDK_DESIGN §5.6](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#56-dispatch--parked-work--rebalance--hydrangeacontinuity)).
  - `nucleicd` embeds the full `AppStore` today
    ([SDK_DESIGN §5.10](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#510-hydrangead-daemon)), so it
    supplies the delegate exactly as the Mac app does. Once `hydrangead` replaces it (SDK_DESIGN §9
    Phase 11), the companion Nucleic executor supplies the delegate over the same reverse RPC that
    runs dispatched chats.
  - The phone profile (Phase 12) owns no sessions and never evacuates. It can **ask** a host to
    evacuate (R12).
- **Wire changes.** Every wire change follows the additive recipe in
  [HYDRANGEA_RUNNER §11.4](HYDRANGEA_RUNNER.md#114-the-additive-wire-change-recipe-used-for-all-runner-verbs-reuse-it),
  with golden fixtures under
  [SDK_DESIGN §7.3](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#73-fixture-corpus-v2).

*Accept:*
- `HydrangeaProtocol` and `HydrangeaNode` build and test on Linux.
- With a fake delegate and a fake condition source, the node evacuates a two-session fake mesh
  end to end.
- The convergence check passes with the twins in place.

### R2. A model of the host's condition

`HydrangeaHostCondition` is a value type in `HydrangeaProtocol`:

| Field | Values |
|---|---|
| `power` | `ac`, `battery`, `ups`, `unknown` |
| `batteryPercent`, `minutesRemaining` | optional; minutes come from the OS estimate when there is one |
| `lid` | `open`, `closed`, `none` (desktop or server) |
| `thermal` | `nominal`, `fair`, `serious`, `critical` |
| `lowPowerMode` | bool |
| `network` | `expensive` and `constrained` flags |
| `diskCriticallyLow` | bool |
| `pendingTransition` | optional `{kind: sleep / shutdown / restart / logout / terminate, deadline}` |

The host supplies a `HydrangeaHostConditionSource`, which delivers the condition to the node as
an `AsyncStream`. The host here is the macOS app, `nucleicd` / `hydrangead`, or the Windows
host. The node never polls the OS itself. A scriptable fake source ships with the tests. The same
seam lets drills overlay simulated values on a running build (R19.2).

*Accept:*
- The value round-trips through JSON.
- Missing fields decode as `unknown` or nil.
- The fake source drives every test in §7.

### R3. Sensing on each platform

This replaces the poll-only `PowerSource` as the source of truth; `PowerSource` then reads from
the condition. Every item marked **UNVERIFIED** must be measured in E0 before a trigger depends
on it.

| Signal | macOS | Linux (`nucleicd` / `hydrangead`) | Windows |
|---|---|---|---|
| Power source, %, time left | `IOPSNotificationCreateRunLoopSource` + `IOPSCopyPowerSourcesInfo` (push, not poll) | `/sys/class/power_supply` (UPower if present) | `RegisterPowerSettingNotification`: `GUID_ACDC_POWER_SOURCE`, `GUID_BATTERY_PERCENTAGE_REMAINING` |
| UPS | `IOPSGetProvidingPowerSourceType` reports "UPS Power" | UPower / NUT if present (best effort) | `GetSystemPowerStatus` (best effort) |
| Lid | IORegistry `AppleClamshellState`; `kIOPMMessageClamshellStateChange` | logind `LidClosed` | `GUID_LIDSWITCH_STATE_CHANGE` |
| Sleep about to happen | `IORegisterForSystemPower`. `kIOMessageCanSystemSleep` (idle sleep) can be vetoed. `kIOMessageSystemWillSleep` cannot, and must be acknowledged within ~30 s (UNVERIFIED on current macOS). | logind `Inhibit("sleep", "delay")` + `PrepareForSleep`; the delay is capped by `InhibitDelayMaxSec` (5 s by default) | `WM_POWERBROADCAST` / `PBT_APMSUSPEND`: about 2 s to react (UNVERIFIED) |
| Shutdown / restart / logout | `NSWorkspace.willPowerOffNotification`; `applicationShouldTerminate` → `.terminateLater` | logind `Inhibit("shutdown", "delay")` + `PrepareForShutdown`; SIGTERM | `WM_QUERYENDSESSION` + `ShutdownBlockReasonCreate` |
| Runner termination | — | SIGTERM within the pool's grace period (measured by the [CLOUD_RUNTIME §10](CLOUD_RUNTIME.md#10-phasing) Phase 2 spike: "empirical SIGTERM grace") | — |
| Thermal / Low Power Mode | `ProcessInfo.thermalState`, `isLowPowerModeEnabled` | `/sys/class/thermal` (best effort) | power-throttling state (best effort) |
| Network cost | `NWPathMonitor` `isExpensive` / `isConstrained` | NetworkManager `Metered` (best effort) | `NetworkInformation` connection cost |

The power helper is not ported to Windows
([WINDOWS_PORT D4](WINDOWS_PORT.md#0-locked-decisions-user-approved--do-not-relitigate); shims
per [§4.3](WINDOWS_PORT.md#43-windows-platform-shims-sourcesnucleiccorewindows)), so Windows gets
no bridge (R10).

*Accept:*
- On each platform, a test harness logs every transition above.
- E0 records the measured deadlines in this doc.

### R4. Triggers

The trigger policy is a pure function of three inputs: the condition history, the settings, and
the number of owned sessions. That keeps it testable as a truth table. The defaults are below;
every threshold is a setting (R16).

| Urgency | Trigger | Default action |
|---|---|---|
| **Explicit** | "Evacuate this Mac" from the menu or Settings (R11) | Show the plan; move on confirm. |
| | A request from a phone or another Mac (R12) | Same; the requester confirms. |
| | Leaving the mesh (`resetIdentityAndPairings`, [HydrangeaNode.swift:352](../hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift)) or retiring the Mac | **Offer** to evacuate first. Never block the reset on it. |
| **Imminent** | Shutdown, restart or logout announced | Evacuate within the OS deadline; strand the rest. |
| | Lid closed on battery power, in either order (lid then unplug, or unplug while the lid is closed) | Evacuate under the bridge (R10), then allow sleep. |
| | Battery critical: ≤ 10 % **or** ≤ 10 min left | Evacuate everything. |
| | Running on UPS power | Evacuate everything. A UPS buys minutes, not hours. |
| | Runner SIGTERM, scale-down or preemption notice | Evacuate within the grace period. |
| **Soon** | Battery low: ≤ 20 % while on battery | Evacuate quiescent sessions now; let running turns finish first (R7). |
| | Thermal `critical` | Same. |
| **Advisory** | AC power lost, battery above the thresholds | Pre-stage only (R9). |
| | Thermal `serious`, or Low Power Mode on | Pre-stage; stop accepting new dispatch. |
| | Expensive or constrained network | Pre-stage lightly; prefer refuges on the same LAN. |
| | Disk critically low | Stop being a refuge (R8). |

Rules:
- **Advisory never moves a session.** It prepares (R9) and changes what this host advertises.
- **Idle sleep is not a trigger by default.** Smart Sleep already keeps an idle Mac reachable. An
  optional `idleSleepTrigger` setting evacuates on `kIOMessageCanSystemSleep`, for users who don't
  run Smart Sleep.
- **A Sparkle relaunch is not a trigger.** Evacuate only when the host will be gone longer than a
  move takes. An app update is back in seconds, and so is a supervised `nucleicd` restart.
- **Hysteresis.** A battery trigger that has fired re-arms only when one of these happens:
  - the battery rises 5 points above its threshold;
  - AC power returns;
  - the lid opens.

  A cancelled evacuation does not fire again until the condition changes.
- **No refuge.** With no reachable refuge, every evacuee is recorded as stranded with reason
  `noRefuge` (R13). The departure notice is still published.

*Accept:* a truth-table test over the fake source covers:
- every row above, including both lid/unplug orders;
- hysteresis;
- "a Sparkle relaunch does nothing".

### R5. The node's evacuation sweep

API (names are indicative):

```swift
func evacuate(_ request: EvacuationRequest) async throws -> EvacuationRun  // scope, urgency, reason, refuge override
func cancelEvacuation(_ id: EvacuationID) async
func evacuationPlan(_ request: EvacuationRequest) async -> EvacuationPlan   // dry run, for the preview sheet
var evacuationEvents: AsyncStream<EvacuationEvent> { get }                  // planned / moving / moved / stranded / finished
```

- **Candidates.** `HydrangeaEvacuationDelegate.evacuationCandidates(scope:)` returns **every live
  owned session** with its eligibility facts: quiescent or mid-turn, editing, autoship, repo shape,
  estimated size. It deliberately includes what rebalance excludes:
  - **Sessions started Here.** No origin attribution is needed.
    [HYDRANGEA_QUEUE §7](HYDRANGEA_QUEUE.md#7-remote-environments-planned--added-2026-07-29) never
    auto-moves a Here session *for optimization*, because "Here" is an explicit choice of where to
    run. Evacuation is not optimization: the host is leaving. The user's choice is honoured by the
    return hand-off (R12).
  - **Autoship sessions.** The sweep waits for the post-turn merge pipeline to finish, then moves
    them.
  - **Sessions with a follow-up being typed.** The typing veto holds at Soon and is overridden at
    Imminent. The draft travels in the shared composer.
- **Eligibility stays with the app.** Each move still goes through
  `HydrangeaTransferPayloadDelegate.acquireTransferSourceLease`. The only relaxation is that the
  evacuation delegate may first bring a mid-turn session to quiescence (R7).
- **No margin and no cooldown.** Evacuation is not load balancing. The only peer excluded is this
  host. A session's origin device is therefore a valid refuge:
  [HYDRANGEA_QUEUE §1](HYDRANGEA_QUEUE.md#1-what-it-is) invariant 1 binds dispatch and rebalance,
  not evacuation.
- **One writer per session.** The sweep shares the rebalancer's single-flight `rebalancingSessions`
  set, and rebalance sweeps are suppressed while an evacuation runs.
- **Order.**
  1. Sessions mid-turn start winding down first (R7), because that takes longest.
  2. Sessions with unshipped work (uncommitted or unpushed changes).
  3. The rest.

  Within each class, the smallest payload goes first, so the most sessions reach safety if the
  window closes early.
- **Concurrency.** Moves run in parallel across refuges and one at a time per refuge.
- **In-flight arrivals.** A transfer arriving *at* the departing host finishes if it can commit
  within the budget; otherwise it is refused before accept. An arrival that commits becomes an
  evacuee.
- **Outcome for each evacuee:**
  - `moved`;
  - `movedAckPending`: committed but unconfirmed, counted as moved, exactly as in
    [HYDRANGEA_QUEUE §3](HYDRANGEA_QUEUE.md#3-between-turn-rebalancing-the-queues-scheduler);
  - `refused`: retried once on the next-ranked refuge;
  - `stranded(reason)`;
  - `cancelled`.
- **Persistence.** The run and every outcome are recorded in the node's durable store before and
  after each move. A relaunch mid-evacuation then neither repeats a committed move nor forgets a
  stranded session.
- **Never abort mid-commit.** Cancelling stops new moves from starting. A move already past its
  tombstone finishes, or rolls back through the existing recovery path.

*Accept:* on a fake mesh:
- A five-session evacuation across two refuges moves all five, with the order and per-refuge
  sequencing asserted.
- A Here session and an autoship session both move.
- Cancelling mid-run leaves no half-moved session.
- A relaunch after `movedAckPending` does not move the session again.

### R6. Choosing refuges

A new pure function, `MeshDispatchScorer.evacuationTargets(...)`, returns a **ranked list** of
refuges for each evacuee, not only the best one, so a refusal can fall through to the next.

Hard filters:
- reachable now, with `canReceiveSessionTransfer`;
- **already holds the project.** Like rebalance, evacuation never clones and never materializes,
  until `HydrangeaTransferMaterializationIntegration`
  ([MATERIALIZATION §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)) lands;
- can launch the session's backend, and passes the same readiness facts as dispatch
  (`placementFacts(pin: nil)`);
- is not departing, not on low battery, not in Low Power Mode, not critically low on disk (R8);
- has `acceptsMeshDispatch` on, unless the user picked this refuge explicitly.

Preferences, in order:
1. the user's preferred refuges (R16);
2. on AC power or always-on (a runner, a desktop);
3. already holds the session's shards, so there is least to send;
4. least loaded;
5. host ID, as a stable tie-break.

Capacity is a soft limit at Imminent: over-filling a refuge beats leaving a session behind.

*Accept:*
- Scorer unit tests cover every filter and the preference order.
- A battery-powered refuge is never chosen while one on AC qualifies.

### R7. Sessions that are mid-turn

Today a session mid-turn cannot move. Evacuation has to move it anyway, by winding it down to a
turn boundary first.

- **Policy by urgency.**
  - Explicit: the user chooses per session, wait or interrupt.
  - Soon: wait for the turn to finish; interrupt once half the evacuation budget has passed.
  - Imminent: interrupt immediately.
- **Flow.**
  1. Interrupt through the existing Stop action.
  2. Write a transcript marker ("Interrupted to evacuate from <Mac>").
  3. The session is now quiescent; run the 2PC transfer with an **evacuation context** on the
     offer.
  4. On arrival, the refuge sends an automatic continuation prompt ("You were interrupted while
     …; continue"), unless the user turned that off.
- **Evacuation context.** An additive, optional field on `TransferOffer`
  ([TransferMessages.swift:689](../hydrangea/Sources/HydrangeaProtocol/Sync/TransferMessages.swift))
  carrying `evacuationID`, `reason`, `interruptedTurn: Bool` and `continuation: Bool`. An old
  destination ignores it and imports an ordinary transfer.
- **Native resume** depends on the two-Mac `claude --resume` memory-carry spike, still open in
  [MESH_TRANSFER.md](MESH_TRANSFER.md) Phase 5. For any backend where the spike fails:
  - the session uses the fresh-context fallback (transcript header rewritten, `backendSessionID`
    dropped);
  - the continuation prompt carries a summary.
- **What does not move.**
  - Half-applied tool calls are flagged in the marker.
  - Pending approvals are asked again on the refuge.
  - Running processes, containers and MCP server state do not travel; the marker names them.

*Accept:* with a fake backend mid-tool-call:
- an Imminent evacuation interrupts the session, moves it and continues it on the refuge;
- an Explicit "wait" defers it until the turn ends.

### R8. The departure notice

New additive, optional fields on `RunnerPresence`
([MeshCastChannels.swift:305](../hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift)):
- `powerSource`: `ac`, `battery` or `ups`;
- `batteryBucket`: coarse only (`>50`, `20–50`, `10–20`, `<10`);
- `alwaysOn`;
- `hostStrain`: the strains the host shows, sorted and unique: `lowPowerMode`, `thermalSerious`,
  `thermalCritical`, `diskCriticallyLow`. *(Added 2026-10-09, owner-approved.)* R6's hard filters
  and R4's advisory rows exclude a host in Low Power Mode, hot, or critically low on disk, and
  peers can apply those rules only if presence carries the facts. A strained host takes no new
  dispatch and is never a refuge; a strain value an older build does not know counts for nothing;
- `departing`: `{reason, deadline, evacuationID, strandedSessionIDs?}`.

B1 also carries `failureDomain` (platform plan E-a) and `drill` (R19 I3) on the same card. Each
field is encoded only when it is non-default, so a card from a host without a condition source is
byte-identical to its pre-B1 encoding.

Rules:
- **Publishing.** Presence is change-driven, with a two-second debounce, and never a heartbeat
  (`schedulePresencePublication`,
  [HydrangeaNodePresence.swift](../hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodePresence.swift)).
  - The node overlays the new fields on the card that `HydrangeaDispatchDelegate.presenceCard()`
    composes, so a host cannot forget them.
  - A change to `departing` publishes at once through `publishPresenceNow`, skipping the debounce.
  - Every new field must also be added to `samePresenceContent`. That function lists fields
    explicitly, so a change to an unlisted field alone is deduplicated away and never sent.
  - Only a node with a dispatch delegate publishes presence. Every host that owns sessions today
    (the Mac app, `nucleicd`) has one.
- **Scorers.** Dispatch, rebalance and refuge scorers skip a departing host. It also refuses
  inbound transfers with a new `TransferRejectReason` value, `departing`. The type is
  raw-string-backed, so an older source decodes the new value instead of throwing, and shows its
  generic "can't be transferred" message.
- **Advisory only.** The notice never lets a peer seize a session, and never shortens `T_dead`. A
  peer honours `departing` only from that host's own card.
- **Stranded sessions.** The stranded session IDs let peers plan for resuscitation in advance. Full
  use waits for the fence (E7).
- **Old peers** ignore all of these fields.

*Accept:*
- Golden fixtures for the old and new encodings.
- A change to `departing` alone publishes a new card within the same second.
- A departing host receives no new dispatch.
- A peer cannot set another host's `departing`.

### R9. Budget and pre-staging

An evacuation succeeds only if its bytes fit in the time window.

- **Pre-staging on Advisory triggers:**
  - tighten the shard cadence, with a new "pre-departure" state in
    [SHARDING §6.4](HYDRANGEA_SHARDING.md#64-cadence-state-machine-d8);
  - flush the transcript mirror;
  - push pending git objects to likely refuges.

  An Imminent move then sends only a tail.
- **Native-transcript adoption.** A new importer capability lets a refuge adopt the native
  (agent-memory) transcript from the shard stream and receive only its tail, the way the canonical
  transcript mirror is adopted today. [SHARDING §15](HYDRANGEA_SHARDING.md#15-phasing-parallel-track-to-agent_resuscitation-10-per-d12-integration-at-phase-4)
  phase 4 needs the same capability for restore, so build it once.
- **Budget.** For each evacuee, estimate its payload divided by the measured link rate to its
  refuge. Strand anything that can't fit in the window up front, after flushing its final
  snapshot, rather than starting a move that will be cut off.

*Accept:*
- After an Advisory pre-stage, an Imminent move of an idle session streams less than a size bound
  that E0 sets.
- When the window is too short, the budget test strands the largest session.

### R10. Reconciling with Smart Sleep

When the lid closes, Smart Sleep and Evacuation pull in opposite directions:
- **Smart Sleep** can keep a closed laptop working. During a turn this holds even on battery,
  through the helper's `pmset disablesleep` lease.
- **Evacuation** assumes that a laptop closed and unplugged is being packed away, and may be about
  to leave network coverage.

| Lid | Power | Smart Sleep | Turn running | Today | With Evacuation (default) |
|---|---|---|---|---|---|
| closes | AC | on | yes | keeps working (lease) | unchanged |
| closes | AC | on | no | Dark Wake keeps the mesh reachable (AC-only, UNVERIFIED) | unchanged |
| closes | battery | on | yes | keeps working on battery (lease) | **evacuate under the bridge, then release the lease** |
| closes | battery | on | no | sleeps | **evacuate under the bridge, then sleep** |
| closes | battery | off | any | sleeps at once | best effort within the sleep window; the rest are **stranded by sleep** |
| stays closed; AC unplugged | → battery | on | any | as the matching rows above | same as lid closed on battery |

- **Setting `lidCloseOnBattery`:**
  - `evacuateThenSleep` (default);
  - `keepWorking`: today's Smart Sleep behaviour, with no evacuation;
  - `pause`: sleep without evacuating; sessions wait.
- **The bridge.**
  1. Take the helper's sleep lease for at most `bridgeSeconds` (90 by default).
  2. Run the evacuation.
  3. Release the lease.

  Abort the bridge at thermal `serious` or worse, because a closed laptop in a bag must not
  overheat. Also abort it at critical battery.
- **UNVERIFIED behaviour.** Two things are unknown:
  - whether taking the lease *after* the lid closes cancels a sleep that has already begun;
  - whether clamshell mode works on battery.

  If E0 shows the lease arrives too late, add a pre-arm variant: while on battery with owned
  sessions, hold the lease already, so a lid close lands inside the bridge. Build this only if it
  is needed.
- **Windows** has no helper (D4). Whether `ES_SYSTEM_REQUIRED` holds off lid sleep is UNVERIFIED,
  so Windows relies on the `PBT_APMSUSPEND` window and strands the rest.

*Accept:* on real hardware in E0:
- closing the lid on battery with two idle sessions evacuates both before sleep;
- with thermal state forced to `serious`, the bridge aborts.

### R11. "Evacuate this Mac"

- **Where.** An action in the menu bar and in Settings. Windows and `hydrangead` expose the same
  action on their own surfaces.
- **Plan-preview sheet.** It generalizes `HandoffSheet`
  ([RemoteAccessView.swift:610](../Sources/NucleicApp/RemoteAccessView.swift)) and shows:
  - each evacuee with its proposed refuge, changeable per row;
  - a "Send everything to …" choice;
  - sessions mid-turn, each with wait / interrupt;
  - stranded sessions with their reasons.
- **While it runs:** progress and a Cancel button. At the end, a summary such as "5 moved,
  1 stranded: part of a stack of dependent sessions".
- **One implementation.** The existing bulk hand-off (`transferableSessions` /
  `moveSessionsToPeer`) is rebuilt on this path, so there is only one mass-move implementation.

*Accept:*
- A UI test against the fake mesh.
- The bulk hand-off tests pass on the new path.

### R12. Asking from a phone, and coming home

- **New verb.** `ClientMsg.requestEvacuation(scope)`, gated by a new capability,
  `canEvacuateOnRequest`. Unlike `requireTransferPeer`, it accepts a `.control`-scope peer that
  **lacks** `canOwnSessions`, which is the phone.
- **Wire work.** Adding a `ClientMsg` case touches every exhaustive switch listed in the
  HYDRANGEA_RUNNER §11.4 recipe, and needs an iOS `xcodebuild`.
- **Flow.** The phone shows the plan that the owner computed and confirms it; the owner runs the
  sweep.
- **Return hand-off.** An evacuated host counts as home again when all of these hold:
  - it is on AC, or charged above the Soon threshold plus the hysteresis margin;
  - its lid is open;
  - it publishes no departure notice.

  The refuge then applies the user's `returnPolicy`:
  - `ask` (default);
  - `automatically`;
  - `never`.

  A return uses the existing `requestSessionTransfer`. It applies only to quiescent sessions, and
  only goes back to the host the session was evacuated from.

*Accept:*
- In a two-device test, the phone triggers an evacuation of a Mac.
- When the Mac comes back, `ask` prompts once per evacuation, not once per session.

### R13. Stranded sessions

A session that cannot leave is **stranded**, never silently dropped. Its reason is either the
`TransferRejectReason` that kept it home, or one of Evacuation's own.

- **Rejected by the transfer engine.** These are the reasons from `TransferClassifier.sourceReject`
  and `TransferGitProbe.repoShape`, reused rather than renamed:
  - `nvrsion`: a shared-trunk session has no per-session worktree or branch to bundle;
  - `nestedOrParent`: a nested session, or the parent of live children, cannot move on its own;
  - `noWorktree`;
  - `shallowRepo`, `partialClone`, `lfsRepo`, `submoduleRepo`: probed when the plan is made, not
    mid-move.
- **Evacuation's own:**
  - `noRefuge`: no qualifying peer was reachable;
  - `budget`: it would not fit in the window (R9);
  - `windDownFailed`: the turn would not stop (R7);
  - `sleep`: the host slept first.

For every stranded session:
- flush a final snapshot and the transcript mirror, if there is time;
- list it in the departure notice;
- tell the user where it is.

It stays owned by the departed host, and becomes a Resuscitation candidate once the fence exists.
A later refinement is **cooperative release**: the departing owner hands its generation to a
named survivor instead of waiting out `T_dead`. That needs the fence, so it belongs to E7.

*Accept:* each reason has a test that produces it and checks both the notice and the user
notification.

### R14. An evacuation interrupted part-way

The dangerous window is one the transfer engine already documents: after the tombstone, before
the destination confirms. If the host dies inside it:
- **Manual activation until the fence.** The refuge holds a staged, uncommitted import that it may
  not activate on its own. "Activate anyway" stays a manual action until the fence exists
  ([AGENT_RESUSCITATION §4](AGENT_RESUSCITATION.md#4-the-session-owner-generation-fence-the-one-new-safety-primitive)).
- **Keep the window short.** The source sends commit immediately after writing the tombstone, and
  the budget (R9) reserves time for it (`commitReserve`). A move that could not also commit in
  time is never started.
- **Fault injection.** Tests kill the source at every step of the 2PC. Afterwards, either exactly
  one host owns the session, or it is flagged for manual activation. The drill fault `cutAt(step)`
  (R19.3) runs the same matrix against a running build and a drill mesh.

*Accept:* the fault-injection matrix passes on a fake mesh.

### R15. Roles the host holds besides sessions

A host that leaves can take more than sessions with it.

- **Lock authority** ([SHARDING §17.3](HYDRANGEA_SHARDING.md#173-the-lock-authority)).
  - *The problem.* The authority election is not built. Only the off-roster case is handled today
    (`HydrangeaService.claimLockAuthority`). So when an authority departs, sessions on other hosts
    show "Waiting for the lock authority (…) — it is currently unreachable" and wait until it
    returns.
  - *The requirement.* A departing authority hands over, preferably to the refuge that received
    that domain's sessions:
    1. stop granting;
    2. let in-flight grants release, or re-queue them;
    3. publish the final ledger head;
    4. let the successor append `authorityChanged(gen+1)` itself, under the existing §10
       head-advance rule.
  - *Mechanism.* It needs a small handover verb, designed with the SHARDING §17 owners and added
    under §17.5.
- **Parked dispatches.** Parked work is persisted through the host's injected `dispatchStore`
  (`MeshDispatchPersisting`), so it survives the departure and stays parked. The departure notice
  lists it. Whether to hand it to a refuge is an open question (§6).
- **Shard replicas.** A temporary departure needs nothing; it is ordinary churn. Retiring or
  leaving the mesh (R4, Explicit) starts the replaced-device and ex-member backfill in
  [SHARDING §15](HYDRANGEA_SHARDING.md#15-phasing-parallel-track-to-agent_resuscitation-10-per-d12-integration-at-phase-4)
  phase 5.
- **Served environments** (planned in
  [HYDRANGEA_QUEUE §7](HYDRANGEA_QUEUE.md#7-remote-environments-planned--added-2026-07-29)). Once
  remote environments ship, a departing host that serves one revokes the lease with a reason, so
  the borrowing session can re-lease elsewhere instead of waiting on a dead host.

*Accept:* in a three-member loopback, an authority that evacuates hands off, and a session on a
third host acquires the lock without waiting for it to return.

### R16. Settings and what the user sees

Settings are node-owned and follow the `HydrangeaNodeSettings` pattern:
- frozen keys, defaults and ranges;
- a revisioned snapshot and a patch type;
- `applySettings` and the `settingsChanged` event.

Adding them is a schema change under
[SDK_DESIGN §6](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#6-persistence-design). Keys use a new
`nucleic.evacuation.*` prefix:

| Key | Default |
|---|---|
| `auto` | off in the first release (§6) |
| `batteryLowPercent` / `batteryCriticalPercent` | 20 / 10; 10 minutes left also counts as critical |
| `lidCloseOnBattery` | `evacuateThenSleep` |
| `preferredRefugeHostIDs` | empty |
| `bridgeSeconds` | 90 |
| `returnPolicy` | `ask` |
| `continueAfterEvacuation` | on |
| `idleSleepTrigger` | off |

What the user sees:
- **Provenance.** "Evacuated from <Mac> (battery low)". A new app migration stores the reason
  beside the existing transfer provenance (`arrived_from_device_id`, migration
  `v24-transfer-provenance`).
- **Messages.** A transcript line on both sides, and one notification per evacuation, not one
  per session.
- **Diagnostics.** Recent runs with their triggers and per-session outcomes, next to the rebalance
  diagnostics.

*Accept:*
- The settings round-trip and validate like the existing node settings.
- The refuge shows the provenance.

### R17. Privacy and security

- Battery level is published only as a coarse bucket, never a percentage.
- No location, SSID or network name ever enters presence.
- `requestEvacuation` requires `.control` scope, and each request is logged with its requester.
- A presence field is honoured only from the host that published it (R8).

*Accept:*
- Wire tests reject a `departing` field relayed on another host's behalf.
- The presence fixture carries no percentage.

### R18. Platforms and profiles

| Host | Evacuates? | Can be a refuge? | Notes |
|---|---|---|---|
| macOS app (full profile) | yes | yes | All triggers; the bridge uses the helper. |
| `nucleicd` runner (later `hydrangead`) | yes: SIGTERM, scale-down | yes, preferred (always on) | `nucleicd` embeds the full `AppStore` and supplies the delegate itself; `hydrangead` will get it from its companion executor. The grace period comes from [CLOUD_RUNTIME §3.5](CLOUD_RUNTIME.md#35-persistence-across-restarts-disk-is-fully-ephemeral). |
| Windows host | yes | yes | No bridge (D4); shutdown through `WM_QUERYENDSESSION`. |
| iPhone (phone profile) | no: it owns no sessions | no | Can **request** an evacuation (R12). |
| Node without the evacuation delegate | no | yes, if it runs sessions some other way | A nil delegate means no evacuation. |

### R19. Drills: rehearsing emergencies

Evacuation and Resuscitation exist for moments nobody causes on purpose: a dying battery, a laptop
packed into a bag, an OS shutdown, a host that simply vanishes. **Drills** let a Nucleic developer
cause those moments deliberately and safely, and watch what the mesh does. As in a fire drill, the
emergency is rehearsed without the fire. A drill:
- **fakes the host's condition** (R2) instead of draining a battery;
- **injects faults** instead of pulling cables;
- **plays scenarios**: scripted, repeatable timelines with expected outcomes;
- **reports** what each host decided, and why.

Drills cover every automatic transfer, reactive as well as proactive:

| Path | What a drill fakes or injects |
|---|---|
| Proactive triggers (R4) | Any `HydrangeaHostCondition` field, and an announced `pendingTransition` |
| Runner scale-down (R4, R18) | SIGTERM with a grace period |
| An evacuation cut short (R14) | A crash at a named 2PC step |
| Lock-authority departure (R15) | An authority that evacuates, or one that vanishes |
| Resuscitation ([AGENT_RESUSCITATION.md](AGENT_RESUSCITATION.md)) | Sudden loss, a frozen host, a partition |

#### R19.1 Safety invariants

A drill must never become the emergency it rehearses. Every drill surface keeps these invariants:

| | Invariant |
|---|---|
| **I1** | **Drill sessions only, by default.** A drill moves, interrupts or strands only the sessions it created (R19.4). A manual drill may opt a real session in, one at a time, after a confirmation. A scenario cannot, and nothing unattended ever does. |
| **I2** | **The machine is left alone.** A drill never sleeps, shuts down, restarts or logs out the host, and never changes `pmset` or any other power setting. "Then sleep" is recorded, not performed. There are two exceptions, both explicit and both for hardware testing: the real bridge (R19.2) and the crash fault (R19.3). |
| **I3** | **Everything is marked.** The drill's `drillID` is carried by every simulated value, fault, run record, event, transcript marker, provenance line and notification it causes. The host's presence card carries a `drill` marker, and peers show a drill badge on that host. |
| **I4** | **A drill always ends.** Every drill has a hard expiry, 10 minutes by default. Expiry, Stop, quitting and relaunching all drop every override and fault, and the node reads the real condition again. Run records persist, so the report survives. |
| **I5** | **Only the local developer can start one.** No mesh verb starts a drill on another host. The one exception is a drill mesh (R19.5), whose harness owns every node in it. |
| **I6** | **Absent from shipped builds.** The SDK seam is inert unless the host enables it through a `drills` option on `HydrangeaNode.Configuration` ([HydrangeaNodeConfiguration.swift:83](../hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift)), which is nil by default. Nucleic sets it only in `dev`-channel builds. The gate is the `NUCLEIC_DEV` define that `NUCLEIC_CHANNEL` selects ([Package.swift:26](../Package.swift)). `NucleicCore` already receives it, so the Mac app (`BuildChannel.local`, [BuildBanner.swift:7](../Sources/NucleicApp/BuildBanner.swift)) and `nucleicd` share one gate. The precedent is `RunnerSettings.isAvailable` ([Project.swift:1365](../Sources/NucleicCore/Project.swift)), which already keeps a dev-only feature out of every distributed channel and fails closed, so a setting left behind by an earlier build cannot revive it. Drills do the same, with one difference: that switch lists the shipped channels, while drills test `NUCLEIC_DEV` itself, so a channel added later starts without them. Canary, beta, release-candidate and stable builds expose no drill UI, endpoint or flag (§6 question 9). |

#### R19.2 Simulated conditions

- **An overlay, not a replacement.** `HydrangeaSimulatedConditionSource` wraps the host's real
  `HydrangeaHostConditionSource` (R2) and overrides it field by field. Any field the drill has not
  set passes the real value through. A developer on AC power can fake "battery at 8 %" while the
  lid, thermal state and network stay real.
- **Transitions.** A drill can announce a `pendingTransition` (sleep, shutdown, restart, logout or
  terminate) with a deadline. The node reacts exactly as it would to the OS, with the deadline on
  the drill's clock. When the deadline passes, the transition is recorded as having happened, and
  nothing else occurs (I2).
- **Ramps.** A field can change gradually instead of jumping. For example, the battery can fall
  from 40 % to 5 % over two hours, with minutes remaining derived from the slope. That walks
  through Advisory, Soon and Imminent in order, and exercises the hysteresis between them.
- **The bridge.** By default, a drill that reaches the R10 bridge takes a **simulated** lease. The
  timing, the thermal and battery aborts, and the release all run the real code; `pmset` is never
  called. A hardware tester can opt a single drill into the **real bridge** to measure it (E0).
- **What peers see.** A simulated condition changes this host's presence card exactly as the real
  one would, with the `drill` marker (I3). Peers stop dispatching to a host that is only pretending
  to depart, and exclude it as a refuge. They never plan a resuscitation from a simulated departure
  notice (§6 question 11).

#### R19.3 Faults

Faults come in two layers.

- **Fault points in the node.** They are consulted only while a drill runs.
  - `cutAt(step)`: abort a move at a named 2PC step. The steps are the states that
    `TransferDiagnostic.Status` already reports, from `offering` to `activated`
    ([HydrangeaNodeDiagnostics.swift:192](../hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift)).
    This is R14's fault matrix, run against a live build.
  - `refugeRefuses(reason)` and `refugeDeparts`: a refuge refuses the offer, or disappears
    mid-move.
  - `windDownHangs`: a mid-turn session will not stop, so R7 should end in `windDownFailed`.
  - `blackout(seconds)`: drop every mesh connection without a goodbye, then reconnect. To its peers,
    the host has simply vanished.
- **Faults in the harness.** These act on processes and the network, outside the node.
  - `crash`: SIGKILL, standing in for a kernel panic or a sudden loss of power.
  - `freeze` / `thaw`: SIGSTOP and SIGCONT, standing in for a laptop asleep in a bag. It exercises
    `T_dead`, the returning owner
    ([SHARDING §9.3](HYDRANGEA_SHARDING.md#93-returning-partitioned-owner)) and, once it exists,
    the fence.
  - `partition` / `heal`: cut a host off from some or all of its peers, with netns and nftables as
    in [scripts/nat-sim](../scripts/nat-sim/README.md).
  - `degrade`: limit bandwidth and add latency and loss with `tc netem`. The budget (R9) has to
    survive it.
  - `sigterm(grace)`: a runner scale-down.

Faults compose. "The battery estimate lies" is a ramp followed by a crash: the host reports 12 %
and 30 minutes left, then dies at once.

#### R19.4 Scenarios

A scenario is a versioned JSON file in a scenario library. It has five parts:
- **Roles**: `subject` (the host in trouble), `refuges`, `observers`, and optionally a `phone`.
- **Workload**: drill sessions created on the subject before the timeline starts. Each one is idle,
  mid-turn (a long fake-claude fixture), autoship, started Here, dirty (uncommitted edits), nested,
  large, or in an LFS repo. Together they reach every stranded reason in R13.
- **Timeline**: timed steps, each of which does one of these:
  - `set` or `ramp` a condition field;
  - `announce` a transition;
  - inject a `fault`;
  - `evacuate` explicitly;
  - `wait` for an event.
- **Expectations**: assertions on the outcome. Examples: "every idle session moved"; "the LFS
  session is stranded as `lfsRepo`"; "no dispatch reached the subject after its notice"; "exactly
  one owner per session".
- **`timeScale`**: how fast scenario time runs.

**One scenario, three runners.** The same file runs in three places:
1. **Pure.** The timeline's conditions go through the R4 trigger function and R6 ranking, with no
   mesh. It takes milliseconds.
2. **Node.** The scenario runs on the fake mesh in `HydrangeaNodeTests`, on virtual time through
   `NodeTestClockProbe`, so a two-hour drain finishes in under a second.
3. **Live.** A running dev build (R19.5), or a drill mesh.

The first two run in `make test`.

**One clock.** Every evacuation and resuscitation timer reads the node's injected
`HydrangeaNodeClock`, never `Task.sleep` or `Date()` directly. That includes:
- the budget and the bridge;
- the half-budget wind-down;
- hysteresis;
- `T_dead`;
- the drill expiry.

The presence debounce and the rebalance timers already follow this rule.

**Compressed time, real transfers.** In a live drill, `timeScale` speeds up only the scenario's
clock: its ramps, deadlines and waits. Transfers still move real bytes in real time, which is what
a live drill is for. A detection timer such as `T_dead` may be shortened only for drill sessions
or on a drill mesh.

#### R19.5 Surfaces

- **`hydrangea-drill`, a command-line tool.** It is the SDK package's first developer executable,
  next to the planned `hydrangead`
  ([SDK_DESIGN §9](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#9-phasing-summary--risks) Phase 11).
  - It talks to one running node over a local control endpoint that only the node's user can
    open: a Unix socket with mode 0600, or a named pipe with an owner-only ACL on Windows. The host
    chooses the path. Nucleic puts it in `NucleicPaths.runDirectory`
    ([NucleicPaths.swift:61](../Sources/NucleicCore/NucleicPaths.swift)), as `Nucleic/run/drill.sock`,
    beside the approval-server sockets.
  - The endpoint exists only while drills are enabled (I6).
  - Commands:
    - `status`;
    - `set` and `clear` for a condition field;
    - `announce` for a transition;
    - `plan`, a dry-run plan with its trigger explanation;
    - `run <scenario>`;
    - `fault <kind>`;
    - `stop`;
    - `record`;
    - `report`;
    - `mesh up` and `mesh down`.
  - `nucleicd` accepts `--drills` in dev-channel builds only.
- **A Drills section in the Hydrangea Mesh Viewer.** The viewer is `HydrangeaMeshViewerView`
  ([HydrangeaMeshViewerWindow.swift:104](../Sources/NucleicApp/Panels/HydrangeaMeshViewerWindow.swift)),
  opened from the Window menu ([NucleicApp.swift:515](../Sources/NucleicApp/NucleicApp.swift)).
  The section appears only in dev-channel builds, and has:
  - a **condition board**: every R2 field, the real value beside any override, each editable and
    clearable;
  - **Announce**: sleep, shutdown, restart, logout or terminate, with a deadline;
  - a **scenario player**: choose, play, pause, step, and set the time scale;
  - **Create drill sessions**, using the scenario workload vocabulary;
  - the in-process **faults**: `cutAt`, `refugeRefuses`, `windDownHangs`, `blackout`;
  - a **plan preview** with a **trigger explainer**. The explainer shows:
    - which R4 row matched;
    - the hysteresis state;
    - each evacuee's refuge ranking;
    - why each rejected refuge was filtered out;
  - a **run timeline**: each move's 2PC steps with timings, and bytes sent against the budget;
  - **Stop**, with the expiry countdown.

  While a drill runs, a persistent banner says so, styled like the `BuildChannel` banner. It stays
  visible when the viewer is closed, and it has its own Stop button.
- **A drill mesh**, for faults that need a real process to die.
  - Several `nucleicd` nodes, each in its own container or network namespace.
  - Each has a throwaway identity and data root (`NUCLEIC_DATA_DIR`), and is paired only with the
    others, never with the developer's own devices.
  - Backends are played by fake-claude, projects come from seeded fixtures, and `nucleic-smoke`
    plays the phone.
  - Network faults come from `scripts/nat-sim`, plus `tc netem`.

  It needs Linux and root, so it runs in a scratch container: for example,
  `scripts/drills/run.sh <scenario>`. It uses the Linux `nucleicd` build that already exists
  ([scripts/build-nucleicd-linux.sh](../scripts/build-nucleicd-linux.sh)).

#### R19.6 Recording, reports and invariant checks

- **Recording.** `hydrangea-drill record`, and a Record button in the Drills section, capture the
  host's real condition stream and the timing of its OS callbacks into a scenario file. E0 takes its
  measurements this way. The recordings become scenarios and fixtures, the same capture-to-fixture
  loop as [OBSERVABILITY §C](OBSERVABILITY_AND_TESTING.md#c-the-loop-that-ties-it-together).
- **Reports.** Every drill writes a report with:
  - the scenario, the build and the hosts;
  - a timeline for each host;
  - every trigger decision, with its explanation;
  - the plan, and the outcome for each session;
  - bytes sent against the budget, and the measured link rates;
  - stranded sessions with their reasons;
  - pass or fail for each expectation.

  Reports hold structural metadata only, never content
  ([OBSERVABILITY §A.1](OBSERVABILITY_AND_TESTING.md#a1-invariants)), and stay on the machine. They
  export with `hydrangea-drill report`, or with "Export Detailed Hydrangea Logs…" in Settings.
- **Invariant checks.** For the whole drill, the harness checks that:
  - each session has exactly one owner, or is flagged for manual activation (R14);
  - no drill session is lost: each one is owned, flagged, or stranded with a reason;
  - no real session was touched unless it was opted in (I1);
  - a relaunch never repeats a committed move;
  - no dispatch reaches a host after its departure notice.
- **Diagnostics.** `MeshDiagnosticsEvent.Category` gains `evacuation` in both twins
  ([MeshDiagnostics.swift:40](../hydrangea/Sources/HydrangeaContinuity/MeshDiagnostics.swift);
  [app twin](../Sources/NucleicCore/Cast/MeshDiagnostics.swift)). Every event gains an optional
  `drillID`.

#### R19.7 Where it lives

- **Pure code** (`HydrangeaProtocol`): the scenario model and codec, and the overlay of simulated
  fields on a real condition.
- **Node** (`hydrangea/Sources/HydrangeaNode/Drills/`): the simulated source, the fault points, the
  drill's state and expiry, and the control endpoint. Until Phase 8 each file needs an app twin and
  a `NODE_FILES` entry (R1).
- **App**: creating drill sessions (the node never creates sessions), the Drills section and its
  banner, and the `dev`-channel gate.
- **fake-claude**: a new `{"__fake__":"ignore_interrupt"}` directive, so a fixture can refuse the
  Stop action and produce `windDownFailed`.
- **Harness**: `scripts/drills/` for the drill mesh, following `scripts/nat-sim`.

#### R19.8 The scenario library

Every R4 row and every §5 risk has at least one scenario:

| Scenario | What it exercises |
|---|---|
| `explicit-evacuate` | R5, R6, R11 and R13: every workload type, two refuges |
| `battery-drain` | 40 % to 5 % over two hours, at 60×: Advisory, Soon, then Imminent; R9; hysteresis |
| `battery-lies` | 12 % and 30 minutes left, then a crash: the evacuation is cut short and Resuscitation takes over |
| `lid-then-unplug`, `unplug-then-lid` | Both orders of the R4 lid row; the R10 bridge, simulated |
| `bag-overheats` | Lid closed on battery, then thermal `serious`: the bridge aborts |
| `os-shutdown`, `os-restart`, `os-logout` | Imminent with a 20-second deadline: the R9 budget and stranding |
| `runner-sigterm` | R4 and R18 on a `nucleicd` subject, within its grace period |
| `office-outage` | Three hosts go onto UPS power at once: an evacuation storm in which departing hosts never choose each other |
| `slow-link` | 1 Mbit/s, 300 ms, 2 % loss: the largest session is stranded as `budget` |
| `refuge-vanishes` | A refuge leaves mid-move: R5 retries on the next refuge; R14 |
| `cut-at-<step>` | One scenario per 2PC step: the R14 fault matrix |
| `stuck-turn` | A turn that ignores Stop: R7 and `windDownFailed` |
| `authority-leaves` | The lock authority evacuates: R15's handover |
| `threshold-hover` | A battery hovering at a threshold: hysteresis, and no ping-pong with the return hand-off |
| `phone-asks` | `nucleic-smoke` asks the subject to evacuate: R12 |
| `sudden-death` | A crash with no warning: detection and election ([AGENT_RESUSCITATION §6](AGENT_RESUSCITATION.md#6-detection-election-and-the-reconstruction-sequence)) |
| `asleep-in-bag` | Frozen for ten minutes, then thawed: `T_dead`, the returning owner, the fence |
| `observer-partition` | Only an observer is cut off: it must **not** seize anything |
| `sparkle-relaunch` | An app update: nothing happens |

*Accept:*
- Every library scenario passes on the pure and node runners in `make test`.
- The R14 matrix and the reactive scenarios pass on a drill mesh.
- A shipped-channel build has no drill surface: no Drills section, no control endpoint, and no
  `--drills` flag.
- Expiry, Stop and relaunch each restore the real condition.
- A peer never plans a resuscitation from a simulated departure notice, and always shows a
  simulated one with the drill badge.

---

## 3. Dependencies on unfinished work

- **Blocking**: an Evacuation phase cannot ship without it.
- **Enhancing**: it ships without it, but worse.

| Milestone (and where it is tracked) | State | Needed by | Kind |
|---|---|---|---|
| Live two-Mac transfer run ([MESH_TRANSFER.md](MESH_TRANSFER.md) Phase 5) | ◐ pending | E2 | **Blocking.** Every evacuation is a series of these. |
| Two-Mac `claude --resume` memory-carry spike (MESH_TRANSFER Phase 5, *Remaining*) | open | E3 | **Blocking** for native resume after an interrupted turn. The fresh-context fallback applies otherwise. |
| iOS multi-host ([MESH_TRANSFER.md](MESH_TRANSFER.md) Phase 3) | ◐ foundation started | E6 | Enhancing. Without it, a phone paired only with the departing Mac loses sight of evacuated sessions. |
| Power fields in presence; a phone transfer verb ([HYDRANGEA_QUEUE §6](HYDRANGEA_QUEUE.md#6-honesty-notes--limits)) | open | E1, E6 | Specified here (R8, R12). |
| Remote environments ([HYDRANGEA_QUEUE §7](HYDRANGEA_QUEUE.md#7-remote-environments-planned--added-2026-07-29)) | planned | — | Enhancing. Lease revocation when a server departs (R15). |
| `HydrangeaTransferMaterializationIntegration` ([MATERIALIZATION §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)) | deferred | — | Enhancing. Lets a host that doesn't hold the project become a refuge. |
| Resuscitation integration ([SHARDING §15](HYDRANGEA_SHARDING.md#15-phasing-parallel-track-to-agent_resuscitation-10-per-d12-integration-at-phase-4) phase 4; [§9.2](HYDRANGEA_SHARDING.md#92-resuscitation-integration-agent_resuscitation-63-step-4-replacement)) | not started | E5, E7 | E5 shares its native-transcript adoption; blocking for E7. |
| Returning partitioned owner ([SHARDING §9.3](HYDRANGEA_SHARDING.md#93-returning-partitioned-owner)); consistency and fencing ([§10](HYDRANGEA_SHARDING.md#10-consistency--fencing-composes-with-agent_resuscitation-4--never-weakens-it)) | not started | E7 | Blocking for E7. |
| Cadence state machine ([SHARDING §6.4](HYDRANGEA_SHARDING.md#64-cadence-state-machine-d8)) | built | E5 | Gains a pre-departure state (R9). |
| Backfill, replaced-device flow, ex-member grace (SHARDING §15 phase 5) | see SHARDING | E4 | Enhancing, for Retire / Leave mesh (R15). |
| Lock authority election ([SHARDING §17.3](HYDRANGEA_SHARDING.md#173-the-lock-authority)) | not built | E4 | The cooperative handover in R15 avoids needing it for a planned departure. |
| Owner-generation fence, wire, monitor, election ([AGENT_RESUSCITATION §10](AGENT_RESUSCITATION.md#10-phasing-ordered-work-queue) items 1–4) | not started | E7 | Blocking for E7 only. Until items 2–4 land, the reactive drill scenarios (R19.8) can check only that nothing unsafe happens: no peer seizes a session, and the session is intact when its host returns. |
| Repo and ABI cutover ([SDK_DESIGN §9](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#9-phasing-summary--risks) Phase 8) | not started | — | Until then every node file needs an app twin (R1). |
| `hydrangead`, phone profile, Windows C ABI (SDK_DESIGN §9 Phases 11, 12, 13) | not started | E4, E6 | Reach on each platform. |
| Unified projection ([SDK_DESIGN §10](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#10-unified-projection-layering)) | approved 2026-09-03 | E2, E6 | Enhancing. Evacuation status becomes projection facets rather than bespoke messages. |
| Offline session lifecycle, "deferral, not refusal" ([OFFLINE_SESSION_LIFECYCLE §5.2](OFFLINE_SESSION_LIFECYCLE_OPUS-4-8.md#52-deferral-not-refusal-p5); [§8](OFFLINE_SESSION_LIFECYCLE_OPUS-4-8.md#8-phases) phase 4) | not built | E2 | Interaction. A delete or archive that arrives mid-evacuation must defer and follow the session to its refuge. |
| Windows power shims ([WINDOWS_PORT D4](WINDOWS_PORT.md#0-locked-decisions-user-approved--do-not-relitigate), [§4.3](WINDOWS_PORT.md#43-windows-platform-shims-sourcesnucleiccorewindows)) | partial | E4 | Windows gets no bridge. |
| Runner SIGTERM grace ([CLOUD_RUNTIME §10](CLOUD_RUNTIME.md#10-phasing) Phase 2; [§3.5](CLOUD_RUNTIME.md#35-persistence-across-restarts-disk-is-fully-ephemeral)) | spike checklist | E4 | **Blocking** for runner evacuation. |
| Additive-wire recipe ([HYDRANGEA_RUNNER §11.4](HYDRANGEA_RUNNER.md#114-the-additive-wire-change-recipe-used-for-all-runner-verbs-reuse-it)) | convention | all | Process. |
| Linux `nucleicd` ([scripts/build-nucleicd-linux.sh](../scripts/build-nucleicd-linux.sh); [HYDRANGEA_RUNNER §9](HYDRANGEA_RUNNER.md#9-nucleicd)) | built | E4 | The drill mesh's nodes (R19.5). |
| Root, netns, nftables, `tc netem` (the [scripts/nat-sim](../scripts/nat-sim/README.md) precedent) | available in a privileged Linux container | E4 | Harness faults on the drill mesh (R19.3). |

---

## 4. Phasing

Each phase ships on its own and leaves the tree working. **E1–E4 need nothing from
Resuscitation.** That is why Evacuation comes first.

Drills (R19) grow with the phases. A phase is not done until its drill scenarios pass. Each phase
below lists the drill work it adds.

- **E0: Validate and measure.** No product code. Blocks everything after it.
  *2026-10-09:* mid-turn resume spikes are in [docs/spikes](spikes/README.md). Claude works through
  a `PreToolUse` hook returning `permissionDecision: "defer"` ([F4_CLAUDE_RESUME](spikes/F4_CLAUDE_RESUME.md));
  Codex works through the app-server protocol (`thread/resume` then `turn/start`), verified against a
  mock model with the real-model run pending ([F4_CODEX_RESUME](spikes/F4_CODEX_RESUME.md)). Both take
  the adapter path; the two-Mac items below await the owner ([F4_TWO_MAC_PROCEDURE](spikes/F4_TWO_MAC_PROCEDURE.md)).
  1. Run the two-Mac transfer still pending in MESH_TRANSFER Phase 5.
  2. Run a bulk hand-off of five or more sessions.
  3. Run a move with the network pulled mid-way, and confirm recovery on both sides.
  4. Run the `claude --resume` memory-carry spike, and the equivalent for each backend that can
     resume.
  5. Measure every UNVERIFIED item in R3 and R10:
     - the will-sleep acknowledgement window;
     - the logind delay and `PBT_APMSUSPEND` window;
     - whether a lease taken after lid close cancels a sleep in progress;
     - clamshell mode on battery;
     - whether Dark Wake is AC-only;
     - `ES_SYSTEM_REQUIRED` versus the lid;
     - runner SIGTERM grace.
  6. Measure typical payload sizes and link rates for the budget (R9).
  7. Build a minimal drill recorder first (R19.6): a dev-only tool that logs each OS power
     callback with its timing, in the scenario format. Take the step 5 measurements with it, so
     the recordings become the first scenarios.

  *Exit:* the measurements are appended to this doc.
- **E1: Sense and publish.**
  - R2 and R3, macOS and Linux first; `PowerSource` reads from the condition.
  - R8's `powerSource`, `batteryBucket` and `alwaysOn` fields (not yet `departing`).
  - Dispatch and refuge scorers avoid low-battery hosts.
  - No session moves yet.
  - Drills: the simulated condition source (R19.2); the `dev`-channel gate and the expiry (I4,
    I6); the control endpoint with `status`, `set` and `clear`; the Drills section's condition
    board; the `drill` marker on presence and the peer badge.

  *Exit:* presence shows power state, and dispatch avoids hosts on low battery. A developer on AC
  power can show both by faking a low battery.
- **E2: Manual evacuation of quiescent sessions.**
  - The R1 skeleton; R5 for quiescent sessions only; R6; R11; R13; R14.
  - The R16 subset: preferred refuges and provenance.
  - Here and autoship sessions included.
  - The bulk hand-off rebuilt on this path.
  - Drills: the scenario model and the pure and node runners; drill sessions; `plan` and the
    trigger explainer; the run timeline; the node's fault points (`cutAt`, `refugeRefuses`,
    `refugeDeparts`); reports and invariant checks. `explicit-evacuate`, `refuge-vanishes` and the
    `cut-at-<step>` matrix pass.

  *Exit:* on real hardware, "Evacuate this Mac" moves every quiescent session across two refuges.
- **E3: Sessions mid-turn.** R7, with native resume or the fresh-context fallback depending on the
  E0 spike. Drills: long-turn fixtures, the `ignore_interrupt` directive and the `windDownHangs`
  fault. `stuck-turn` passes.

  *2026-10-13 (platform plan B2):* the step-boundary handoff mode now exists and replaces R7's
  interrupt-and-prompt for backends that can stop at a step. An evacuation's moves ask for a step
  handoff by default (`TransferRequest.stepHandoff`). A mid-turn session whose backend supports
  step boundaries is paused at its next durable step once the lease holds it, and moves with its
  `AgentStepCheckpoint` and pending approvals. The refuge continues the same turn with
  `resume(at:)`, with no continuation prompt and no approval asked again. The planner lifts
  `notQuiescent` when the candidate's eligibility facts report `supportsStepBoundaries` and
  `stepHandoffRequested`; the app's evacuation delegate still has to set both. A backend without
  the capability, or one with the default-off `stepBoundaries` flags, still strands mid-turn
  sessions as `notQuiescent`. The interrupt path remains for those. Drill: `mid-turn-move`
  (node runner, fake backend). See [MESH_TRANSFER](MESH_TRANSFER.md), Phase 5.
- **E4: Automatic triggers.**
  - R4.
  - The R10 bridge.
  - Shutdown / restart / logout hooks.
  - Runner SIGTERM.
  - R8 `departing`.
  - R15 lock-authority handover.
  - Drills: `announce` and ramps; the simulated bridge; the drill mesh (`scripts/drills/`) with
    the harness faults except `degrade`. One scenario per R4 row passes, and so do
    `runner-sigterm`, `authority-leaves`, `office-outage` and `sparkle-relaunch`.

  All of it sits behind `auto`, which is off by default in the first release.

  *Status (2026-10-13), platform plan B3:* built in the SDK, behind `auto`.
  - R4: `HydrangeaEvacuationTriggers` is the table as a pure function over the condition, the
    settings and the number of owned sessions, with the explanation the trigger explainer shows.
    Imminent: shutdown, restart, logout or termination announced; lid closed on battery in either
    order; battery at or under 10 % or 10 minutes; UPS. Soon: battery at or under 20 %; thermal
    critical. Advisory: AC lost, thermal serious, Low Power Mode, costly network, low disk. An
    announced sleep is a trigger only with `idleSleepTrigger`. A Soon or Imminent row latches when
    it fires and re-arms only five points above its threshold, when AC returns, or when the lid
    opens; a cancelled run stays cancelled. A fired row starts the sweep at its urgency, which
    sets the planner's capacity softness.
  - R8: the run publishes `departing` on presence at once, naming the stranded sessions, and holds
    it while the trigger stands. A drill marks it with the drill ID (I3).
  - R10: the sleep bridge is a power assertion for at most `bridgeSeconds`, ended by thermal
    `serious`, critical battery or the budget. `HydrangeaSleepBridge` runs on the node's clock, the
    host supplies the port (`DarwinPowerAssertion` on macOS), a drill takes a simulated lease, and
    `pmset` is never called. No move starts in the last three seconds of an OS deadline.
  - R15: lock authority hands over without a new verb. The departing authority refuses new grants,
    waits briefly for the moved sessions' releases and publishes its final head. The one host the
    others agree on (the lowest eligible host ID) drops a departed authority from its §17.3 roster
    and claims `authorityChanged(gen+1)` at once. **Follow-up:** the cooperative handover verb
    under SHARDING §17.5. It was deferred because it needs a `ClientMsg` case, the connection
    handler, `PeerClient` and golden fixtures in both ABI corpora, and because the no-verb version
    already meets R15's acceptance test. The verb would let the departing host name the refuge that
    received the domain's sessions instead of the lowest ID.
  - Runner SIGTERM: `nucleicd` calls `AppStore.evacuateForTermination` with the grace period
    (`NUCLEIC_RUNNER_TERM_GRACE_SECONDS`, default 20) and exits after it.
    `NUCLEIC_RUNNER_AUTO_EVACUATE=1` turns `auto` on for a runner.
  - *Inbound refusal and the setting (2026-10-13, wave 7).* A host whose own card says
    `departing` refuses an inbound transfer offer with the additive reject reason `departing`
    (R8), before it takes any claim; the reason rides the existing `TransferReject.reason` field,
    so no wire bytes change, and the sweep tries another refuge. The app has an "Automatic
    evacuation" toggle in Project Settings (one switch per Mac, default off, `UserDefaults` key
    `nucleic.evacuation.auto`) that sets `Configuration.evacuation.auto` at node construction.
  - Not built: the app's settings for the thresholds, the host feeds for shutdown and
    logout (`pendingTransition` from `willPowerOff`, logind, `WM_QUERYENDSESSION`), the app's
    adapter from `DarwinPowerAssertion` to the node's port, the R9 budget, `scripts/drills/` and
    the harness faults. A mid-turn session still follows B2's rules.
- **E5: Pre-staging and native-transcript adoption.** R9. The importer capability is shared with
  SHARDING phase 4. Drills: the `degrade` fault. `slow-link` passes.
- **E6: Phone requests and the return hand-off.** R12. Drills: `nucleic-smoke` plays the phone.
  `phone-asks` and `threshold-hover` pass.
- **E7: With the fence.** Starts after AGENT_RESUSCITATION §10 items 1–4 and SHARDING phase 4.
  - Interrupted evacuations activate automatically (R14).
  - Cooperative release of stranded sessions (R13).
  - Survivors plan resuscitation in advance from the departure notice.
  - Drills: `battery-lies`, `sudden-death`, `asleep-in-bag` and `observer-partition` pass against
    the fence. These reactive scenarios are first written with AGENT_RESUSCITATION §10 items 2–4,
    which need them as much as Evacuation does.

---

## 5. Risks

- **Battery estimates are unreliable.** The estimate can jump, and a battery reading 12 % can die.
  - *Mitigation:* trigger on either percentage or minutes left; pre-stage as soon as AC is lost;
    Resuscitation stays the net.
- **A hot laptop in a bag.** A bridge on a closed laptop makes heat in a confined space.
  - *Mitigation:* a bounded `bridgeSeconds`; abort at thermal `serious`; never extend a bridge.
- **Moving at the worst moment.** A host evacuates when it is weakest: low battery, perhaps a poor
  network. A large move can fail and burn what power is left.
  - *Mitigation:* the budget, smallest-first ordering, stranding up front, pre-staging.
- **Surprise.** A user who closes the lid to keep working with Smart Sleep finds their sessions
  have moved.
  - *Mitigation:* the `lidCloseOnBattery` setting, one notification, the return hand-off, and the
    §6 question on defaults for existing Smart Sleep users.
- **Interrupting a turn costs work.** The in-flight tool call is lost, and edits may be
  half-applied.
  - *Mitigation:* automatic interruption only at Imminent; markers in the transcript; the quiesce
    commit captures file state.
- **Evacuation storms.** Several hosts may leave at once: a power cut in an office on UPS, a runner
  pool scaling down. Refuges overload, and two departing hosts could pick each other.
  - *Mitigation:* departing hosts are excluded as refuges; capacity is soft only at Imminent;
    always-on hosts are preferred.
- **Ping-pong with the return hand-off.** A laptop hovering at a threshold could evacuate and
  return over and over.
  - *Mitigation:* hysteresis; `ask` as the default return policy; the return requires AC power, or
    charge above the Soon threshold plus the margin.
- **A refuge disappears mid-move.**
  - *Mitigation:* the existing 2PC handles a failed destination, and the sweep retries once on the
    next refuge.
- **Twin drift before the cutover.**
  - *Mitigation:* the convergence manifest (R1).
- **Battery state is visible to the whole mesh.**
  - *Mitigation:* publish a bucket only (R17).
- **A drill mistaken for the real thing, or leaking into it.** A forgotten drill could move real
  sessions, and peers could act on a pretend departure.
  - *Mitigation:* the R19.1 invariants. Drills touch drill sessions only by default, leave the
    machine alone, mark everything, always expire, start only locally, and are absent from shipped
    builds.
- **Drills pass while real hardware fails.** A simulated condition is only as good as its model of
  the OS.
  - *Mitigation:* scenarios are built from recordings of real hardware (R19.6), and the §7
    hardware list still runs before each release.

---

## 6. Open questions

Each question has a recommendation.

1. **Should `auto` default to on?** *Recommend:* off in the first release, with a one-time offer
   to turn it on after the user's first manual evacuation. Revisit once E0 and E4 have real data.
2. **What should existing Smart Sleep users get for `lidCloseOnBattery`?** *Recommend:*
   `evacuateThenSleep` for everyone, as the owner directed, plus a one-time notice to users who
   have Smart Sleep on. The notice explains the change and offers `keepWorking`.
3. **May a refuge materialize a project it doesn't hold,** once MATERIALIZATION §11 lands?
   *Recommend:* yes for Explicit evacuations, where the plan shows it; no for automatic ones.
4. **What should `returnPolicy` default to?** *Recommend:* `ask`.
5. **Who owns the OS monitors?** *Recommend:* the SDK ships a `HydrangeaHostConditionSource` for
   each platform (IOKit, logind/sysfs, Win32), in a platform target that respects the
   [SDK_DESIGN §10.9](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate) purity
   gate. An app may supply its own source instead.
6. **Nested session stacks:** move them as a unit, or strand them? *Recommend:* strand them in E2;
   moving them as a unit is follow-up work.
7. **Parked dispatches on a departing host:** hand them to a refuge, or keep them until the host
   returns? *Recommend:* keep them in E4 and list them in the departure notice. Hand them over once
   parked work is visible mesh-wide.
8. **Metered networks:** how much should an evacuation spend? *Recommend:* no cap at Imminent. At
   Soon, a per-evacuation cap (a setting), with sessions over the cap stranded as `budget`.
9. **Which builds carry drills?** *Recommend:* `dev`-channel builds only at first. Add a hidden
   toggle to canary only if canary testers need drills. Never beta, release candidate or stable.
10. **May a drill move real sessions?** *Recommend:* drill sessions only by default. A manual drill
    may opt real sessions in, one at a time, after a confirmation. Scenarios and unattended runs
    never may.
11. **Should peers act on a simulated condition?** *Recommend:* yes for dispatch avoidance and
    refuge exclusion, shown with the drill badge, because that is what a drill is testing. Never
    for resuscitation planning.
12. **May a developer's own Mac join a drill mesh?** *Recommend:* yes, later, under a throwaway
    identity in its own data root (`NUCLEIC_DATA_DIR`), never under its main identity.

---

## 7. Tests

- **Pure:**
  - the trigger truth table (R4);
  - refuge ranking (R6);
  - the budget (R9);
  - the condition codec (R2).
- **Node** (fake mesh + fake condition source + fake delegate):
  - sweep order, concurrency and outcomes (R5);
  - cancellation;
  - relaunch mid-run;
  - fault injection across the 2PC (R14);
  - rebalance suppressed during an evacuation;
  - lock-authority handover in a three-member loopback (R15).
- **Wire:**
  - old and new golden fixtures for the presence fields, the offer's evacuation context and
    `requestEvacuation`;
  - tolerance of the legacy encodings;
  - fields honoured only from their publisher (R8, R17).
- **App:**
  - candidate facts for Here, autoship and editing sessions;
  - wind-down and the continuation prompt (R7);
  - UI tests for the plan sheet (R11);
  - bulk hand-off regression.
- **Drills** (R19):
  - every library scenario on the pure and node runners, in `make test`;
  - the R14 matrix and the reactive scenarios on a drill mesh;
  - the safety invariants: no drill surface in a shipped-channel build; expiry, Stop and relaunch
    restore the real condition; a real session is never touched unless opted in; a simulated
    departure notice never starts resuscitation planning.
- **Hardware** (in E0 and before each release):
  - lid close on battery, in both orders;
  - shutdown, restart and logout;
  - battery critical, simulated with a drill (R19.2) rather than by draining a real battery;
  - runner SIGTERM;
  - a phone request;
  - the return hand-off.

---

## 8. Handoff anchors

Where to start reading:

| What | Where |
|---|---|
| Node transfer entry point | `HydrangeaNode.transferSession`, [HydrangeaNode.swift:422](../hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift) |
| The sweep to generalize | [HydrangeaNodeRebalance.swift](../hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodeRebalance.swift): cooldown at :59, the `rebalanceTransferOperation` seam at :118 |
| Delegates bundle | `HydrangeaNode.Delegates`, [HydrangeaNodeConfiguration.swift:140](../hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift) |
| Profile governs dispatch only | [HydrangeaNodeConfiguration.swift:73](../hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift) |
| Scorer | `MeshDispatchScorer.rebalanceTarget`, [MeshDispatch.swift:266](../hydrangea/Sources/HydrangeaProtocol/Sync/MeshDispatch.swift) |
| Presence card | `RunnerPresence`, [MeshCastChannels.swift:305](../hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift) |
| Transfer offer | `TransferOffer`, [TransferMessages.swift:689](../hydrangea/Sources/HydrangeaProtocol/Sync/TransferMessages.swift) |
| Transfer eligibility | `TransferClassifier.sourceReject`, [TransferClassifier.swift:36](../hydrangea/Sources/HydrangeaTransfer/TransferClassifier.swift) |
| Node settings pattern | [HydrangeaNodeSettings.swift:24](../hydrangea/Sources/HydrangeaNode/Persistence/HydrangeaNodeSettings.swift) |
| Transfer-peer gate | `requireTransferPeer`, [ConnectionHandler.swift:993](../hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift) (same line in the app twin) |
| App move path | `AppStore.moveSession` [:25132](../Sources/NucleicCore/AppStore.swift); quiesce commit [:25050](../Sources/NucleicCore/AppStore.swift); `transferableSessions` [:25229](../Sources/NucleicCore/AppStore.swift); `moveSessionsToPeer` [:25254](../Sources/NucleicCore/AppStore.swift); `nodeRebalanceCandidates` [:28102](../Sources/NucleicCore/AppStore.swift); `recoverInterruptedTransfers` [:24717](../Sources/NucleicCore/AppStore.swift); `sessionIsTransferClaimed` [:2621](../Sources/NucleicCore/AppStore.swift) |
| Bulk hand-off UI | `HandoffSheet`, [RemoteAccessView.swift:610](../Sources/NucleicApp/RemoteAccessView.swift) |
| Smart Sleep | [SleepBlocker.swift](../Sources/NucleicApp/SleepBlocker.swift); helper [main.swift:82](../Sources/NucleicPowerHelper/main.swift); Windows [PowerBlocker.swift:27](../Sources/NucleicCore/Windows/PowerBlocker.swift) |
| Power today | `PowerSource`, [AppleIntelligence.swift:1016](../Sources/NucleicApp/AppleIntelligence.swift) |
| App lifecycle hooks | [NucleicApp.swift:453](../Sources/NucleicApp/NucleicApp.swift) (`didWake`), [:468](../Sources/NucleicApp/NucleicApp.swift) (`willTerminate`) |
| Runner shutdown | [Nucleicd.swift:256](../Sources/nucleicd/Nucleicd.swift) |
| Phone routing | [RemoteStore.swift:3010](../ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift) |
| Fence placeholder | `ownerGeneration = 1`, [HydrangeaService.swift:250](../Sources/NucleicCore/Hydrangea/HydrangeaService.swift) (same line in the `hydrangea/` twin) |
| Twin manifest | `NODE_FILES` in [check.py](../tools/hydrangea-convergence/check.py) |
| Injected node clock (drills) | `HydrangeaNodeClock`, [HydrangeaServerLifecycle.swift:129](../hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift); held in `HydrangeaNodeServerDependencies.clock` (:146) |
| Virtual time and hold points in node tests | `NodeTestClockProbe` and `NodeTestSuspensionGate`, [HydrangeaNodeTestSupport.swift:495, :448](../hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift) |
| 2PC steps (for `cutAt`) | `TransferDiagnostic.Status`, [HydrangeaNodeDiagnostics.swift:192](../hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift) |
| Diagnostics categories | `MeshDiagnosticsEvent.Category`, [MeshDiagnostics.swift:40](../hydrangea/Sources/HydrangeaContinuity/MeshDiagnostics.swift) (same line in the [app twin](../Sources/NucleicCore/Cast/MeshDiagnostics.swift)) |
| Node configuration (the `drills` option) | `HydrangeaNode.Configuration`, [HydrangeaNodeConfiguration.swift:83](../hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift) |
| Mesh Viewer (the Drills section) | `HydrangeaMeshViewerView`, [HydrangeaMeshViewerWindow.swift:104](../Sources/NucleicApp/Panels/HydrangeaMeshViewerWindow.swift); Window menu item [NucleicApp.swift:515](../Sources/NucleicApp/NucleicApp.swift) |
| Build channel gate | `NUCLEIC_CHANNEL` → `NUCLEIC_DEV`, [Package.swift:26](../Package.swift); `BuildChannel`, [BuildBanner.swift:7](../Sources/NucleicApp/BuildBanner.swift); the dev-only precedent `RunnerSettings.isAvailable`, [Project.swift:1365](../Sources/NucleicCore/Project.swift) |
| Scripted agent | fake-claude fixture directives, [FakeClaude.swift](../Sources/fake-claude/FakeClaude.swift) |
| Headless phone | [`Sources/nucleic-smoke`](../Sources/nucleic-smoke) |
| Network-fault precedent | [scripts/nat-sim](../scripts/nat-sim/README.md) |
| Throwaway data roots and the socket directory | `NUCLEIC_DATA_DIR`, [NucleicPaths.swift:24](../Sources/NucleicCore/NucleicPaths.swift); `runDirectory`, [:61](../Sources/NucleicCore/NucleicPaths.swift) |

Line numbers are as of 2026-09-27. Re-find the symbol if a line has moved.
