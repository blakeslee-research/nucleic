# Hydrangea B1: Evacuation E1–E2 in the SDK

Status: **plan, 2026-10-09.** Nothing here is built yet. This is the implementation plan for item
B1 of [HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md):

> Evacuation E1–E2, now SDK-only code. A `HydrangeaHostCondition` source per platform (macOS
> IOPS/clamshell/power notifications; Linux UPower/logind; Windows power broadcasts); the R8
> presence fields plus the pulled-forward `failureDomain` field (E-a); manual "Evacuate this Mac"
> for quiescent sessions, with the bulk hand-off rebuilt on it.

The spec is [AGENT_EVACUATION.md](../../docs/AGENT_EVACUATION.md).

This plan implements:
- R2 (the condition model);
- R3 for macOS and Linux, with Windows as a separable task;
- R8, without a producer for `departing`;
- R6 (refuge choice);
- R5, for quiescent sessions only;
- R11 ("Evacuate this Mac"), R13 (stranded sessions) and R14's recovery path;
- the R16 subset that E2 names: preferred refuges and provenance;
- the drill work listed under E1 and E2 in the spec's §4.

It does **not** build:
- R4's automatic triggers, the R10 bridge, or publishing `departing`. These are B3 (E4).
- R7's wind-down. B2's step-boundary handoff replaces E3, per the 2026-10-08 platform decision.
- R9's pre-staging (E5), or R12's phone requests (E6).

Ground rules, all already in force:
- **SDK code lives only under `hydrangea/`.** The Phase 8 structural cutover has landed, so there
  are no app twins and no `NODE_FILES` entries. R1's "twins until the cutover" bullet no longer
  applies.
- **Wire changes follow the additive recipe in
  [HYDRANGEA_RUNNER §11.4](../../docs/HYDRANGEA_RUNNER.md).** §2.4 explains why B1 adds **no**
  files to either ABI corpus, and what it pins instead.
- **The purity gate applies.** It is defined in
  [SDK_DESIGN §10.9](HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate) and checked by
  `tools/hydrangea-purity/check.py`.
  - The gate is a **vocabulary lint**: it bans Nucleic product stems in `hydrangea/Sources`
    identifiers and literals. It is not a rule that targets be Foundation-only.
  - The portability requirement comes from R1 instead: `HydrangeaProtocol` and `HydrangeaNode`
    must build and test on Linux.

  Both constraints shape this plan. OS sensing goes in its own target, split by platform (§1.3).
  Candidate facts use generic names (§3.2), because the spec's "autoship" and "nvrsion" are stems
  the gate rejects in new code.

---

## 0. What exists today (survey, 2026-10-09)

**Presence card.** `RunnerPresence`, in `hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift:305`.
- It is the cast payload `nucleic.runner.presence.v1`.
- Its codec always encodes the legacy fields. Each later field (`canMaterializeProjects`,
  `decryptableProjectKeyGenerations`, `environmentProfile`) is encoded only when non-default, so a
  default card stays byte-identical to its pre-slice-3 encoding.
- It has no power, battery, always-on, departure or failure-domain field. `failureDomain` appears
  nowhere in the tree.

**Presence publication.** `hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodePresence.swift`.
- `schedulePresencePublication` debounces for 2 s on `serverDependencies.clock`.
- `publishPresenceNow` gets the card from `HydrangeaDispatchDelegate.presenceCard()`, dedups it
  through `samePresenceContent`, publishes it, then folds it locally. `samePresenceContent` (`:172`)
  compares an explicit list of fields.
- `dispatchCandidates(facts:)` (`:84`) builds `MeshDispatchScorer.Candidate`s from
  `runnerPresenceByHost`.

**Scorer.** `MeshDispatchScorer`, in `hydrangea/Sources/HydrangeaProtocol/Sync/MeshDispatch.swift`.
- `rank` (`:231`); the shared gates in `commonMisses` (`:360`), each named by a `MaterializerMiss`
  case; `effectiveLoad`; and `rebalanceTarget` (`:483`), which calls `rank(mode: .holderOnly)`.
- The app mirrors these gates to explain an empty ranking, in `meshDispatchCandidateIsEligible`
  (`Sources/NucleicCore/AppStore.swift:~29083`).

**Transfer.**
- `HydrangeaNode.transferSession(TransferRequest)` (`HydrangeaNode.swift:441`) runs a 2PC with a
  tombstone and recovery.
- `TransferRequest` (`HydrangeaTransferDTOs.swift:506`) has two fields: `sessionID` and
  `destinationDeviceID`. The result is `TransferResult.committed` or `.committedButUnconfirmed`.
- `TransferOffer` (`TransferMessages.swift:703`) has a custom codec that uses `decodeIfPresent` for
  later fields.

**Eligibility.** `TransferClassifier.sourceReject`
(`hydrangea/Sources/HydrangeaTransfer/TransferClassifier.swift`) returns a `TransferRejectReason`,
a raw-string struct (`TransferMessages.swift:57`).
- A session mid-turn gets `.notQuiescent`, and a shared-trunk session gets `.nvrsion`. The other
  session-level reasons are `.noWorktree` and `.nestedOrParent`. (Wave 6: mid-turn evacuation now requests a step handoff, so a step-capable backend's session is planned, not stranded as `.notQuiescent`.)
- The repo-shape reasons come from the git probe.

**Rebalance sweep.** `hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodeRebalance.swift`: a
single-flight `rebalancingSessions` set, and the `@TaskLocal rebalanceTransferOperation` test seam
(`:179`).

**Node settings.** `HydrangeaNodeSettings` (`Persistence/HydrangeaNodeSettings.swift`): frozen
`nucleic.carbon.*` keys, a revisioned snapshot and patch, `applySettings`, and `settingsChanged`.

**Node delegates and configuration.** `HydrangeaNode.Delegates`
(`HydrangeaNodeConfiguration.swift:146`) and `Configuration` (`:83`, `Codable`, with
`drills: DrillOptions?`). Neither has a condition source or an evacuation delegate.

**Drills (F5).** `HydrangeaProtocol/Drills/*`, `HydrangeaNode/Drills/*` and
`Tests/HydrangeaNodeTests/Drills/*`.
- `HydrangeaDrillConditionOverlay` supports fixed values, ramps, `announce` and derived minutes. It
  has a `TODO(B1)` for `apply(to:at:)`.
- `HydrangeaSimulatedConditionSource` has a `TODO(B1)` to conform to `HydrangeaHostConditionSource`.
- `HydrangeaDrillController` has fault points (`cutAt`, `refugeRefuses`, `refugeDeparts`,
  `windDownHangs`, `blackout`) and `observeFaults`, but no stream of condition changes.
- The capabilities are `hostConditions`, `evacuation`, `automaticFailover` and
  `subSecondDetection`.
- The node runner reports `evacuationStarted` as "cannot observe", and records `.evacuate` actions
  as "not run".

**macOS power, app side.**
- `PowerSource` (`Sources/NucleicApp/AppleIntelligence.swift:1016`): a poll-only IOPS read, used
  only for the Energy Aware intelligence mode.
- `NewChatComposer.swift:2207`: an IOPS battery check.
- `SleepBlocker`: `IOPMAssertion*` calls.
- `AppBootstrap.installAppLifetimeHooks`: `NSWorkspace.didWakeNotification` runs
  `reconcileMeshAfterWake`, and `willTerminate` only stops MCP.

Nothing in `Sources/NucleicCore` or `Sources/NucleicApp` observes the clamshell, thermal state, Low
Power Mode, will-sleep or power-off. There is no UPower, logind or `PBT_` code anywhere.

**Windows.** `Sources/NucleicCore/Windows/PowerBlocker.swift` (`SetThreadExecutionState`) and the
C# broker `windows/NucleicBroker` (`nucleic-brokerd`: NDJSON RPC plus events). Neither handles
power broadcasts.

**Bulk hand-off.**
- `AppStore.transferableSessions` (`AppStore.swift:26809`) and `moveSessionsToPeer` (`:26834`).
  They move quiescent sessions only, sequentially, to one destination, and report failures as one
  `lastError` rollup. Test: `Tests/NucleicCoreTests/AppStoreSyncBridgeTests.swift:366`.
- `HandoffSheet` (`RemoteAccessView.swift:635`) is private and **unwired**: "the per-peer Hand off…
  button was removed".
- The manual path users have today is **Transfer…** in the sidebar context menu
  (`RootView.swift:1550`). It calls `store.transferSession(summary, to:)`, which calls
  `moveSession`.

**ABI corpora.** `fixtures/protocol-abi/` and `hydrangea/fixtures/protocol-abi/`, each with `v1/`
and `v2/`.
- Each holds one `.json` + `.cbor.hex` pair per `ClientMsg`/`HostMsg` **discriminator**: 264 files
  per corpus. `ProtocolABIFixtureTests` pins the count and the names.
- `RunnerPresence` is pinned **in-test** (`ProtocolABIFixtureTests.swift:781–843`), because "the
  corpus never sees it".

---

## 1. The host condition

### 1.1 `HydrangeaHostCondition` (pure, in `HydrangeaProtocol`)

The model goes in a new file,
`hydrangea/Sources/HydrangeaProtocol/Evacuation/HydrangeaHostCondition.swift`.
- It is Foundation-only, `Codable`, `Sendable` and `Equatable`.
- Each enum is a **raw-string struct**, like `PeerKind` and `TransferRejectReason`, so a newer value
  decodes instead of throwing.

| Field | Type | Unit and range | When unknown or absent |
|---|---|---|---|
| `power` | `HydrangeaPowerSource`: `ac`, `battery`, `ups`, `unknown` | — | `.unknown` |
| `batteryPercent` | `Double?` | percent, 0–100; real sources round to whole points | nil: no battery, or unreadable |
| `minutesRemaining` | `Double?` | minutes, ≥ 0; the OS estimate, set only while discharging | nil: on AC, still estimating, or unknown |
| `lid` | `HydrangeaLidState`: `open`, `closed`, `none` | `none` means a desktop or a server | `.none` |
| `thermal` | `HydrangeaThermalState`: `nominal`, `fair`, `serious`, `critical` | the OS's own scale (`ProcessInfo.ThermalState`) | `.nominal` |
| `lowPowerMode` | `Bool` | — | false |
| `networkExpensive`, `networkConstrained` | `Bool` | — | false |
| `diskCriticallyLow` | `Bool` | true when the node's data volume has less than `max(2 GiB, 1 %)` free | false |
| `pendingTransition` | `HydrangeaHostTransition?`: `{kind: sleep / shutdown / restart / logout / terminate, deadline: Date}` | the deadline is absolute, on the node's clock | nil |
| `observedAt` | `Date` | from the injected clock | — |

- **Percent and minutes are `Double`.** That is exactly the drill overlay's
  `HydrangeaDrillConditionValue.number`, so a drill ramp applies without rounding drift. Real
  sources round to whole values, so a 0.01 % wobble never produces a new condition.
- **`static let unknown`.** A condition in which every field has its unknown default. A host
  without a source publishes it, and a drill wraps it when the host supplied no real source.
- **Decoding** meets R2's acceptance test. A missing field decodes to its unknown default. An unknown
  raw value decodes as itself, and every consumer below treats it as unknown.
- **`HydrangeaDrillTransition` maps one-to-one onto `HydrangeaHostTransition.Kind`.** The drill type
  keeps its name; the overlay converts between them.
- **Equality ignores `observedAt`** (a custom `==`). Equality drives deduplication, and re-reading
  an unchanged condition must not count as a change.

### 1.2 Where hysteresis lives

**A source reports raw state.** It filters nothing; it only drops a value equal to the one before it
(using the equality above).

**Hysteresis belongs to the pure functions that turn a condition into a decision.** That way a test
can pin it as a truth table, and every platform behaves the same way. The functions go in
`HydrangeaProtocol/Evacuation/HydrangeaHostConditionAssessment.swift`.

**`HydrangeaBatteryBucket.next(after previous:, condition:) -> HydrangeaBatteryBucket?`** places the
battery in R8's buckets:

| Bucket | Battery |
|---|---|
| `high` | > 50 % |
| `medium` | 20–50 % |
| `low` | 10–20 % |
| `critical` | < 10 % |

Its rules:
- **Falling:** the bucket drops as soon as the percentage passes a boundary.
- **Rising:** the bucket rises only at the **boundary plus 5 points**. This is R4's re-arm margin,
  reused so that presence and B3's later trigger agree.
- **AC power returns:** `low` and `critical` lift at once to whatever the raw percentage says.
- **10 minutes or fewer left, on battery:** the bucket is `critical`, as in R4's critical row.
- **No battery:** the result is nil.

The other assessments:
- **`HydrangeaHostStrain`** is the set of strains the condition shows: `lowPowerMode`,
  `thermalSerious`, `thermalCritical` and `diskCriticallyLow`. It needs no hysteresis of its own:
  the OS already applies hysteresis to thermal state, and the rest are booleans.
- **`isLowBattery`** is `power == .battery && bucket ∈ {low, critical}`. A laptop charging at 15 %
  is not on low battery.
- **B3's trigger function** goes in the same file:
  `HydrangeaEvacuationTrigger.evaluate(history:settings:ownedSessions:)`, R4's truth table. B1 only
  reserves the file name.

**Worked example.** Presence publication adds its existing 2 s debounce on top. A battery that
reads 21, 20, 19, 20, 21 publishes `medium` until it reaches 19, then `low`. It stays `low` until it
climbs back to 25.

### 1.3 `HydrangeaHostConditionSource`, and where the platform code lives

**The protocol is portable.** It lives in `HydrangeaProtocol` beside the value, so the drill overlay
and the tests can conform to it without depending on any sensing code:

```swift
public protocol HydrangeaHostConditionSource: Sendable {
    /// The latest condition, read without waiting.
    func currentCondition() async -> HydrangeaHostCondition
    /// Yields the current value at once, then each change (deduplicated). Each call returns an
    /// independent stream; cancelling it stops that subscription only.
    func conditions() -> AsyncStream<HydrangeaHostCondition>
}
```

Two portable conformers live in the same directory:
- **`HydrangeaPushedHostConditionSource`**: an actor fed through `update(_:)`. Tests use it, the
  Windows host feeds it from the broker, and any host that senses its condition some other way can
  use it.
- **`HydrangeaStaticHostConditionSource(.unknown)`**: what a drill wraps when the host supplied no
  source.

**The platform sources go in a new SDK target, `HydrangeaHostSensing`**, which depends only on
`HydrangeaProtocol`. There is one file per platform, each wrapped in `#if`, which is how
`HydrangeaMesh` already handles platform code (its `#if canImport(Darwin)` files):

```
hydrangea/Sources/HydrangeaHostSensing/
  HydrangeaHostSensing.swift               // makeDefaultSource(dataRoot:clock:) -> any HydrangeaHostConditionSource
  HostDiskProbe.swift                      // portable: volumeAvailableCapacityForImportantUsage on Darwin, statvfs on Glibc
  Darwin/DarwinHostConditionSource.swift   // #if os(macOS)
  Linux/LinuxHostConditionSource.swift     // #if os(Linux)
  Windows/WindowsHostConditionSource.swift // #if os(Windows)
```

- **`Package.swift`.**
  - Declare `hostSensingTarget` with
    `linkerSettings: [.linkedFramework("IOKit", .when(platforms: [.macOS]))]`, and a
    `HydrangeaHostSensingTests` test target.
  - Add both to `allTargets`, and add a library product.
  - Keep both **out of** the `protocolOnly` Windows CI leg.
- **`HydrangeaNode` does not depend on `HydrangeaHostSensing`.** R2 says the node never polls the OS
  itself. The host builds the source and hands it to the node, so the node and its tests stay free
  of OS code.
- **On iOS**, the target compiles to its `#else` branch: `makeDefaultSource` returns the static
  `.unknown` source. Phones never evacuate (R18).

#### The Darwin source (`#if os(macOS)`)

It uses IOKit, Foundation and Network only, never AppKit.

**Power, battery percentage and time left.**
- IOPS notifications (`IOPSNotificationCreateRunLoopSource`) push each change; on each push the
  source reads `IOPSCopyPowerSourcesInfo`.
- `IOPSGetProvidingPowerSourceType` gives the power source: `"AC Power"`, `"Battery Power"` or
  `"UPS Power"`.
- `kIOPSCurrentCapacityKey` divided by `kIOPSMaxCapacityKey` gives the percentage.
- `IOPSGetTimeRemainingEstimate()` gives seconds left. `kIOPSTimeRemainingUnknown` and
  `kIOPSTimeRemainingUnlimited` map to nil.
- This logic moves out of the app's `PowerSource`, which then reads the node's condition instead
  (task A1).

**Lid.**
- The source looks up the root power domain with
  `IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))`, and reads
  its `AppleClamshellState` property. A missing property means `.none`.
- It watches for changes with `IOServiceAddInterestNotification(…, kIOGeneralInterest, …)`, which
  delivers `kIOPMMessageClamshellStateChange`.
- On each message it re-reads the property rather than trusting the message's bits.

**Sleep.** The source registers with `IORegisterForSystemPower`.
- `kIOMessageSystemWillSleep` sets `pendingTransition` to `.sleep`, with a deadline 30 s away. That
  deadline is UNVERIFIED; E0 measures it.
- `kIOMessageSystemHasPoweredOn` clears the transition.
- **In B1 the source acknowledges at once** (`IOAllowPowerChange`), and always allows
  `kIOMessageCanSystemSleep`. Holding the acknowledgement back is the R10 bridge, which is B3.

**Thermal state and Low Power Mode.** These come from Foundation: `ProcessInfo.thermalState` and
`isLowPowerModeEnabled`, refreshed on `thermalStateDidChangeNotification` and
`NSProcessInfoPowerStateDidChange`.

**Network cost.** `NWPathMonitor`'s `isExpensive` and `isConstrained`. Network.framework is already
linked by `HydrangeaMesh`.

**Disk.** `HostDiskProbe` checks the node's data root every 60 s on the injected clock.

**Shutdown, restart and logout are not sensed in the SDK.** `NSWorkspace.willPowerOffNotification`
and `applicationShouldTerminate` are AppKit APIs. B3 feeds these from the app through a
`HydrangeaPushedHostConditionSource`, merged with the Darwin source by a
`HydrangeaMergedHostConditionSource` (also B3).

**Threading.** All IOKit callbacks run on one private thread that owns a `CFRunLoop`. The source's
state is an actor that re-reads everything on each callback, so a missed message costs only
latency.

#### The Linux source (`#if os(Linux)`), for `nucleicd` and later `hydrangead`

**In B1 the Linux source reads sysfs and procfs only.** It polls every 30 s on the injected clock,
and re-reads on `SIGUSR1` so tests can force a read.

| Signal | Source |
|---|---|
| Power | `/sys/class/power_supply/*/{type,online,status,capacity}`. An online `Mains` supply means `ac`; a discharging `Battery` means `battery`; a discharging supply of `type == UPS` means `ups`. |
| Minutes left | `time_to_empty_now`, or else `energy_now / power_now` |
| Lid | `/proc/acpi/button/lid/*/state`; if absent, `.none` |
| Thermal | `/sys/class/thermal/thermal_zone*/temp`, compared with each zone's `trip_point_*`. Reaching a `critical` trip gives `critical`; reaching a `hot` or `passive` trip gives `serious`; otherwise `nominal`. |

A container that has none of these files reports `power .unknown`, `lid .none` and
`thermal .nominal`.

**UPower and logind over D-Bus are deferred to B3**, for three reasons:
1. **No D-Bus client.** The package has none. Adding an sd-bus (`libsystemd`) system-library target
   would make every Linux build, including CI and scratch containers, install its development
   headers.
2. **B1 doesn't need them.** The only signals sysfs can't give are `PrepareForSleep`,
   `PrepareForShutdown` and the delay inhibitor, and only B3's triggers use them.
3. **The spec allows it.** R3 already names `/sys/class/power_supply` as the Linux source, with
   UPower used only "if present".

B3 then adds `Linux/LogindTransitionMonitor.swift` and merges its output into `pendingTransition`.
It will use either a small sd-bus shim behind `#if canImport(CSystemdBus)`, or a supervised
`busctl --json=short monitor` subprocess. B3 chooses based on E0's measurements.

**SIGTERM on a runner** is handled by the host's existing signal handler (`Nucleicd.swift`); it is
not something the source senses. B3 maps it to `pendingTransition = .terminate` through the pushed
source.

#### The Windows source (`#if os(Windows)`)

This is a separable task (A4), and it does not gate B1's exit: E1 says "macOS and Linux first".

**Polling.** `WindowsHostConditionSource` calls `GetSystemPowerStatus` through `WinSDK` every 30 s,
for the AC line status, the battery flag, the percentage and the seconds left.

**Pushes from the broker.** The source also accepts conditions pushed by `nucleic-brokerd`, the C#
broker.
- `RegisterPowerSettingNotification` and `WM_POWERBROADCAST` need a window, and a headless Swift
  service should not run a message pump. So the broker owns a message-only window and registers for:
  - `GUID_ACDC_POWER_SOURCE`;
  - `GUID_BATTERY_PERCENTAGE_REMAINING`;
  - `GUID_LIDSWITCH_STATE_CHANGE`;
  - `PBT_APMSUSPEND` and `PBT_APMRESUMEAUTOMATIC`.
- The broker emits an NDJSON event, `host.condition`, whose body is `HydrangeaHostCondition`'s JSON
  encoding.
- The Swift host (`Sources/NucleicCore/Windows`) decodes the event and calls `update(_:)`.

**Shutdown.** `WM_QUERYENDSESSION` and `ShutdownBlockReasonCreate` are B3.

---

## 2. Presence: the R8 fields plus `failureDomain` (E-a)

### 2.1 The fields

Every field is additive and optional on `RunnerPresence`. Following the existing encoder's rule,
each one is encoded after `environmentProfile`, and **only when it is non-default**. A default card
therefore stays byte-identical to today's.

| Key | Type | Default (absent) | Set by |
|---|---|---|---|
| `powerSource` | `HydrangeaPowerSource?`: `ac`, `battery`, `ups` | nil (unknown) | The node overlay, from the condition. `unknown` is never encoded. |
| `batteryBucket` | `HydrangeaBatteryBucket?`: `high`, `medium`, `low`, `critical` | nil (no battery, or unknown) | The node overlay, with §1.2's hysteresis. **It never carries a percentage** (R17). |
| `alwaysOn` | `Bool` | false | The node overlay. True when `Configuration.selfKind == .cloud` or `Configuration.alwaysOnHint` is set. The app sets the hint for a desktop Mac (`lid == .none` and no battery). |
| `hostStrain` | `[HydrangeaHostStrain]`, sorted and unique | empty | The node overlay. **This field extends the spec**; see below. |
| `failureDomain` | `String?` | nil (no domain declared) | §2.2 |
| `drill` | `HydrangeaDrillID?` | nil | The node overlay, while the simulated source's `drillMarker` is non-nil (R19 I3). |
| `departing` | `HydrangeaDeparture?`: `{reason, deadline, evacuationID, strandedSessionIDs?}` | nil | Nothing, until B3; see below. |

**Why `hostStrain` is needed.** R6's hard filters exclude a refuge "in Low Power Mode" or "critically
low on disk", and R4's advisory rows say such a host stops accepting dispatch. Peers can only apply
those rules if presence carries the facts, and R8 lists no field for them. AGENT_EVACUATION R8
should be amended to add this one.

**Why `departing` ships now.** B1 adds the field and makes scorers honour it, but nothing publishes
it until B3. Putting it in this wire round means B3 needs no presence wire change of its own. A peer
honours `departing` only from the publishing host's own card, which
`foldRunnerPresence(originHostID:)` already guarantees.

**Decoding is lenient**, as it already is for `environmentProfile`.
- A malformed value in a new field costs only that field, never the card.
- Raw-string types decode an unknown value as itself.
- Scorers treat an unknown value as "no information": never a penalty, never a bonus.

**Node changes**, all in `HydrangeaNodePresence.swift`:
- **`publishPresenceNow` overlays the fields** on the card the delegate composed. It calls a new
  pure function in `HydrangeaProtocol`,
  `RunnerPresence.overlaying(_ fields: HydrangeaPresenceConditionFields) -> RunnerPresence`. R8 asks
  for this design, so a host cannot forget the fields.
- **`samePresenceContent` compares every new field.** As R8 warns, any field it leaves out is
  deduplicated away: a battery-bucket change on its own would never be sent.
- **When to publish:**
  - a change to any derived field calls `schedulePresencePublication()`, with the usual debounce;
  - a change to `drill` calls `publishPresenceNow()` at once;
  - from B3 on, so does a change to `departing`.
- **No condition source, no overlay.** Without a source the node adds nothing, and the card is
  exactly today's.

### 2.2 `failureDomain`

**The value** is an opaque label, such as `home`, `office-sf` or `aws/us-east-1`. It is normalized
on both encode and decode:
- trimmed and lowercased;
- only `[a-z0-9._/-]`;
- 1–64 bytes.

A value that can't be normalized decodes as nil.

**The user sets it** through a new node setting, `nucleic.mesh.failureDomain` (a `String?`, nil by
default).
- It follows the `HydrangeaNodeSettings` pattern: a key, a default, validation, the snapshot, the
  patch and `settingsChanged`.
- Adding it is a schema change under [SDK_DESIGN §6](HYDRANGEA_SDK_DESIGN.md#6-persistence-design).

**The host can supply a value automatically**, through `Configuration.failureDomainHint: String?`.
- `nucleicd` passes its pool's region, from the runner configuration or `HYDRANGEA_FAILURE_DOMAIN`.
- **A Mac has no automatic value.** R17 forbids deriving anything from the SSID, a network name or
  the location. A Mac's domain is nil unless the user sets one.

**The effective value** is the user's setting if there is one, and otherwise the hint.

**In the app**, Mesh settings gain one text field: "Location group (optional)".

### 2.3 How scorers read the fields

This is all pure code in `MeshDispatch.swift`. Three new gates go in `commonMisses`, so they apply
equally to dispatch, rebalance and refuge choice. The new `MaterializerMiss` cases are diagnostic
only, so adding cases is safe.

| Gate | Fails when |
|---|---|
| `.departing` | `presence.departing != nil`. A simulated departure (on a card with `drill` set) repels dispatch too, as R19.2 requires. |
| `.lowBattery` | `powerSource == .battery` and `batteryBucket` is `low` or `critical`. This meets E1's exit criterion: dispatch avoids hosts on low battery. |
| `.hostStrained` | `hostStrain` contains `lowPowerMode`, `thermalSerious`, `thermalCritical` or `diskCriticallyLow`. These are R4's advisory rows: the host stops accepting new dispatch, and stops being a refuge. |

- **Missing information never fails a gate.** A peer older than B1 publishes none of these fields,
  and ranks exactly as it does today. A test pins this.
- **The app's mirror changes in the same task.** `meshDispatchCandidateIsEligible`
  (`AppStore.swift:~29083`) repeats these gates to explain an empty ranking, so it gains the same
  three.
- **Only refuge ranking reads `failureDomain` in B1.** Dispatch and rebalance don't; E-b (in B8) and
  B6 will. Refuge ranking (§3.3) takes an optional `avoidFailureDomain`:
  - manual evacuation passes nil;
  - B3 will pass the departing host's own domain for a UPS departure and the `office-outage` case.

### 2.4 Wire pinning: in-test vectors, no corpus files

**B1 adds zero files to either ABI corpus.** The two `protocol-abi` corpora hold **one vector per
`ClientMsg`/`HostMsg` discriminator**, and `ProtocolABIFixtureTests` pins each directory's file names
and the 264 total. B1 adds no discriminator; R12's `requestEvacuation` is E6.

B1's two wire changes are both optional keys inside existing payloads, and neither changes a corpus
file:
1. **`RunnerPresence`'s new keys.** `RunnerPresence` is a cast payload, which the corpus never
   contains.
2. **`TransferOffer.evacuation`** (§3.4). It is absent at its default, so `transferOffer.json` and
   `transferOffer.cbor.hex` stay byte-identical in `v1/` and `v2/`, in both `fixtures/protocol-abi`
   and `hydrangea/fixtures/protocol-abi`.

The convergence checker's `abi fixtures` group therefore passes unchanged. Adding files would break
the pinned total of 264. It would also break the corpus README's freeze rule: "additive optional
keys pin at their memberwise defaults … non-default shapes get separate round-trip vectors in the
tests instead".

**What B1 pins instead**, in `hydrangea/Tests/HydrangeaProtocolTests/ProtocolABIFixtureTests.swift`,
next to the existing presence tests at `:781`:
- **Unchanged default bytes.** `defaultRunnerPresenceIsByteIdenticalToItsPreSliceThreeEncoding`
  keeps passing.
- **New: `evacuationRunnerPresenceIsSeparatelyPinned`.** An `expectPinned(json:cborHex:)` vector for
  a card with every B1 field non-default: `powerSource: battery`, `batteryBucket: low`, `alwaysOn`,
  `hostStrain: [lowPowerMode]`, `failureDomain: "home"`, `drill` and `departing`.
- **New: `runnerPresenceEvacuationFieldsTolerateUnknownsAndMalformed`.**
  - An unknown bucket or strain value decodes as itself.
  - A `failureDomain` that can't be normalized decodes as nil.
  - A malformed `departing` costs only that field.
- **New: `presenceFixtureCarriesNoPercentage`.** R17's acceptance test: no key matches
  `percent|minutes` in either encoding.
- **New: `transferOfferEvacuationContextIsSeparatelyPinned`.** It also asserts that an offer with a
  nil context encodes byte-identically to the corpus `transferOffer` vector, in both dialects.

**Only the additive rule of the RUNNER §11.4 recipe applies.** B1 adds no `ClientMsg` case, so it
touches no exhaustive switch and needs no iOS `xcodebuild`.

---

## 3. Manual "Evacuate this Mac" for quiescent sessions (E2)

### 3.1 The node API

The node code goes in a new directory, `hydrangea/Sources/HydrangeaNode/Evacuation/`, beside
`Dispatch/`. The names follow R5:

```swift
public extension HydrangeaNode {
    func evacuationPlan(_ request: HydrangeaEvacuationRequest) async -> HydrangeaEvacuationPlan
    func evacuate(_ request: HydrangeaEvacuationRequest) async throws -> HydrangeaEvacuationRun
    func cancelEvacuation(_ id: HydrangeaEvacuationID) async
    var evacuationEvents: AsyncStream<HydrangeaEvacuationEvent> { get }  // planned / moving / moved / stranded / finished
}
```

`HydrangeaEvacuationRequest` has these fields:

| Field | Meaning |
|---|---|
| `scope` | `.all`, or `.sessions([SessionID])` |
| `urgency` | Only `.explicit` runs in B1. `.soon` and `.imminent` are reserved for B3: they decode, but a run rejects them. |
| `reason` | `.userRequested` in B1 |
| `refugeOverride: [SessionID: String]` | the user's per-row refuge picks in the R11 sheet |
| `sendAllTo: String?` | the sheet's "Send everything to …" choice |
| `plan: HydrangeaEvacuationPlan?` | When present, the run executes exactly the plan the user previewed, after checking it is still valid. |

Two rules govern every run:
- **No delegate, no evacuation.** If `Delegates.evacuation` is nil, `evacuate` throws
  `.unavailable` and every plan is empty.
- **Single-flight.** Only one run happens at a time. A run shares the rebalancer's
  `rebalancingSessions` set (R5: one writer per session), and `sweepRebalance` returns early while a
  run is active.

### 3.2 `HydrangeaEvacuationDelegate` (R1), in generic vocabulary

The app supplies the candidates through this delegate:

```swift
public protocol HydrangeaEvacuationDelegate: Sendable {
    func evacuationCandidates(scope: HydrangeaEvacuationScope) async -> [HydrangeaEvacuationCandidate]
    func evacuationDidFinish(_ run: HydrangeaEvacuationRun) async   // one user notification per run (R16)
}
```

Each `HydrangeaEvacuationCandidate` carries:

| Field | Meaning |
|---|---|
| `sessionID`, `projectDescriptor`, `backend` | which session, in which project, on which backend |
| `eligibility: TransferSourceEligibilityFacts` | the transfer engine's existing facts type, reused |
| `repoShapeReject: TransferRejectReason?` | from the git probe, run when the plan is made (R13) |
| `hasUnshippedWork`, `estimatedPayloadBytes` | used to order the moves |
| `startedLocally` | the spec's "started Here" |
| `postTurnPipelineBusy` | the spec's "autoship", renamed because the purity gate rejects that stem |
| `composerDraftActive` | a follow-up is being typed |
| `shardResidencyByHost` | how much of the session each peer already holds |

The app's adapter maps its own concepts onto these generic names.

**Rebalance's exclusions do not apply** (R5). A session started Here moves. So does a session with
no recorded origin, and a session whose post-turn pipeline has finished.

**Two holds do apply:**
- **`postTurnPipelineBusy`:** the sweep waits up to 60 s for the pipeline to finish, then strands
  the session with reason `pipelineBusy`.
- **`composerDraftActive`:** the session moves only if the user ticked it in the sheet. At Explicit
  urgency, the user decides.

### 3.3 Planning (pure, in `HydrangeaProtocol/Evacuation/HydrangeaEvacuationPlanner.swift`)

The planner runs four steps.

**1. Classify.** It runs `TransferClassifier.sourceReject(eligibility)`, then checks
`repoShapeReject`.
- Any rejection strands the session as `.rejected(reason)`.
- In B1 that includes `.notQuiescent`: sessions mid-turn appear in the sheet as "Wait for the turn
  to finish". B2 lifts this.

**2. Rank refuges.** A new pure function,
`MeshDispatchScorer.evacuationTargets(project:backend:candidates:excluding:preferred:explicitRefuge:avoidFailureDomain:plannedArrivals:urgency:) -> [RefugePick]`,
returns a **ranked list**, not just the best refuge, so a refusal can fall through to the next one.

A refuge must pass every hard filter:
- reachable now, with `canReceiveSessionTransfer`;
- already holds the project (`mode: .holderOnly`), since evacuation never clones or materializes;
- can launch the session's backend, and its projection is ready;
- fails none of §2.3's gates (`.departing`, `.lowBattery`, `.hostStrained`);
- has `acceptsMeshDispatch` on, unless the user picked it explicitly (`explicitRefuge`);
- `canOwnSessions` and `canRunAgents`;
- has capacity. Capacity is a hard limit at `.explicit` and `.soon`, and a soft one at `.imminent`.

Among the refuges that pass, the order of preference is (R6):
1. the user's preferred refuges, from the setting `nucleic.evacuation.preferredRefugeHostIDs`;
2. on AC power or always on (`alwaysOn || powerSource == .ac`);
3. already holds more of the session's shards;
4. outside `avoidFailureDomain`, when that parameter is set;
5. less loaded, counting the moves already planned onto it: `effectiveLoad` plus
   `plannedArrivals[host] / capacityOrEight`. This spreads five sessions across refuges instead of
   sending them all to whichever was least loaded at the start;
6. host ID, as a stable tie-break.

**3. Strand what has no refuge.** An empty ranked list strands the session as `.noRefuge`.

**4. Order the moves** (R5).
- Sessions with unshipped work go first, then the rest.
- Within each class, the smallest payload goes first.
- R5's first class, sessions mid-turn, is empty in B1.

**The plan.** `HydrangeaEvacuationPlan` holds one row per candidate:
`{sessionID, refuges: [String], stranded: HydrangeaStrandReason?}`. It is `Codable`, so the sheet
can hand the previewed plan back to `evacuate`.

**Stranding reasons.** `HydrangeaStrandReason` (R13) is a raw-string struct. Its values are:
- **The transfer engine's reasons**, taken from the `TransferRejectReason` raw values:
  `notQuiescent`, `nvrsion`, `nestedOrParent`, `noWorktree`, `shallowRepo`, `partialClone`,
  `lfsRepo` and `submoduleRepo`.
- **Evacuation's own reasons:** `noRefuge`, `refusedEverywhere`, `pipelineBusy`, `transferFailed`
  and `cancelled`.
- **Reserved for B2 and B3:** `budget`, `windDownFailed` and `sleep`.

The SDK never spells a new `nvrsion` identifier: it builds that reason from
`TransferRejectReason.rawValue`, which is already part of the `ABI-PERMANENT` surface.

### 3.4 Running: the existing 2PC, one move at a time per refuge

**Concurrency** (R5). Moves run in parallel across refuges, but one at a time on each refuge: each
refuge gets one task that drains its own queue.

**Each move uses the existing transfer engine.** The sweep calls
`transferEngine.transfer(TransferRequest(sessionID:destinationDeviceID:evacuation:))` through a
`@TaskLocal evacuationTransferOperation` seam. The seam mirrors `rebalanceTransferOperation`, so
tests and the drill runner can inject a fake 2PC.

**The evacuation context travels with the move.**
- **Additive fields.** `TransferRequest` gains `evacuation: TransferEvacuationContext?`, with a
  custom codec that uses `decodeIfPresent`. The engine copies the context onto a new
  `TransferOffer.evacuation: TransferEvacuationContext?`, which is encoded only when non-nil.
- **The context** is `{evacuationID, reason, sourceHostName, interruptedTurn, continuation}`. The
  last two are R7's fields. They ship now so that B2/E3 needs no second wire round. In B1 both are
  always false.
- **On the destination**, the context passes through to the payload delegate's activation path,
  where the `arrived_from_device_id` provenance is already recorded. The worker locates the exact
  hook. The app then stores the evacuation's reason (R16 provenance).

**Outcomes** (R5). Each evacuee ends in one of these:
- `moved`.
- `movedAckPending`: the transfer returned `.committedButUnconfirmed`. It counts as moved.
- `refused(reason)`: the move is retried once on the next-ranked refuge. If every refuge refuses,
  the session is stranded as `refusedEverywhere`, with the last refusal's reason.
- `stranded(reason)`.
- `cancelled`.

**Persistence** (R5, R14). An `HydrangeaEvacuationLedger` document is kept in a
`FileHydrangeaDocumentStore<HydrangeaEvacuationLedgerDocument>` under the durability store root.
- It records the run, and each row's outcome before and after each move.
- After a relaunch, an unfinished run is marked `interrupted`. A row whose move had passed its
  tombstone is left to the existing `recoverInterruptedTransfers`, and is never moved again.
- The ledger keeps the last 20 runs for diagnostics.

**Cancelling** stops new moves from starting. A move already past its tombstone either finishes or
rolls back through recovery (R5: never abort mid-commit).

**Arrivals during a run** (R5) need no special handling at Explicit urgency. A transfer that
arrives and commits during the run is not one of this run's evacuees.

**One notification per run.** `evacuationDidFinish` is called once, with the totals, so the app can
show a single summary such as "5 moved, 1 stranded: part of a stack of dependent sessions".

### 3.5 The app's entry points, and the bulk hand-off rebuilt on them

The app code lives in `Sources/NucleicCore` and `Sources/NucleicApp`.

**`AppStore` becomes the evacuation delegate**, in a new file,
`Sources/NucleicCore/AppStore+Evacuation.swift`.
- `evacuationCandidates` reuses the facts `transferableSessions` builds today. It adds the
  repo-shape probe (`TransferGitProbe.repoShape`) and the generic flags from §3.2.
- The store is passed as `Delegates.evacuation` where the node is built.

**Where the user starts an evacuation** (R11):
- **"Evacuate this Mac…"**, in the menu-bar menu and in Settings → Mesh.
- **"Send to another Mac…"**, in the sidebar context menu when several sessions are selected. It
  opens the same sheet, with `scope: .sessions(selection)`.
- The single-session **Transfer…** submenu (`RootView.swift:1550`) stays as it is.

**The sheet.** A new view, `EvacuationSheet` (`Sources/NucleicApp/EvacuationSheet.swift`),
generalizes `HandoffSheet`.

Before the run, it shows the plan from `node.evacuationPlan`:
- each session with its proposed refuge, which the user can change row by row;
- a "Send everything to …" choice;
- stranded sessions, each with its `HydrangeaStrandReason` message;
- sessions mid-turn, as "waiting for the turn", with no interrupt option in B1.

When the user clicks **Move**, it calls `node.evacuate` with the previewed plan.
- During the run, it shows progress from `evacuationEvents`, and a Cancel button.
- At the end, it shows the summary.

**The bulk hand-off moves onto this path** (R11: "one implementation"):
- **`transferableSessions()`** becomes `evacuationPlan(scope: .all)`, keeping only the rows that
  aren't stranded and mapping them back to `SessionSummary`.
- **`moveSessionsToPeer(_:to:label:)`** becomes
  `evacuate(.init(scope: .sessions(ids), sendAllTo: peerDeviceID))`. It maps the run to
  `(moved, failed)` and keeps the existing `lastError` rollup text. Its signature doesn't change,
  and neither does its test (`AppStoreSyncBridgeTests.swift:366`).
- **The private `HandoffSheet` is deleted.** It is unwired, and `EvacuationSheet`, opened with
  `sendAllTo` preselected, replaces it. The same task updates MESH_TRANSFER's mention of it.

**The app reads power state from the node** (R3).
- `PowerSource` (`AppleIntelligence.swift:1016`) reads `node.hostCondition`:
  - `onACPower` is `power != .battery`;
  - `hasBattery` is `batteryPercent != nil || lid != .none`.
- Until the node starts, `PowerSource` falls back to its own IOPS read.
- The battery check at `NewChatComposer.swift:2207` changes the same way.

**Each host gives the node a condition source** when it builds the node:
- The Mac app sets `Delegates.hostConditions` to
  `HydrangeaHostSensing.makeDefaultSource(dataRoot:clock:)`.
- `nucleicd` does the same, getting the Linux source. It also sets `selfKind == .cloud`, which makes
  the node publish `alwaysOn`.
- The Windows host gets the pushed source, fed by the broker (task A4).

**Provenance.** A new app GRDB migration, after the latest one, adds an `evacuation_reason TEXT`
column beside `arrived_from_device_id`. The transcript header on the refuge then reads "Evacuated
from <Mac> (requested)".

---

## 4. Drills

### 4.1 Wrapping the real source (R19.2)

**The overlay gains `apply(to:at:)`.** `HydrangeaDrillConditionOverlay.apply(to:at:) ->
HydrangeaHostCondition` is pure, and resolves the `TODO(B1)` in
`HydrangeaProtocol/Drills/HydrangeaDrillConditionOverlay.swift`.
- It overrides each field present in `values(at:)`, and leaves every other field at its real value.
- It folds `transition` into `pendingTransition`, converting the kind and keeping the deadline.
- It ignores a text value that fails `HydrangeaDrillConditionField.accepts`, rather than trapping.

**`HydrangeaSimulatedConditionSource` conforms to `HydrangeaHostConditionSource`.** This resolves the
`TODO(B1)` in `HydrangeaNode/Drills/HydrangeaSimulatedConditionSource.swift`.
- **Initializer.** The new initializer is `init(wrapping real: any HydrangeaHostConditionSource,
  controller:, clock: HydrangeaNodeClock)`. The existing `now:` initializer stays, as a convenience
  that wraps `.unknown`.
- **`conditions()`** yields `overlay.apply(to: latestReal, at: clock.now())`, deduplicated, whenever
  one of three inputs changes:
  1. the real source's stream;
  2. a new change signal, `controller.observeConditions()`, added to `HydrangeaDrillController` on
     the model of `observeFaults`;
  3. a one-second tick on the drill clock, but **only while a ramp is active**.
- **With no drill running, it passes the real values through untouched.** A test pins this.
- **On expiry, Stop or relaunch** (I4), the overlay is empty, so the next value it yields is the
  real one.

**Wiring in the node.**
- When `configuration.drills != nil`, the node wraps `delegates.hostConditions` in the simulated
  source. If the host supplied no source, it wraps `.unknown`.
- When `drills` is nil, the node uses the real source directly. Shipped builds never contain the
  wrapper (I6).

**The drill marker.** The source's `drillMarker` fills presence's `drill` field (§2.1). A card with
`drill` set never justifies a resuscitation plan: `HydrangeaResuscitationLedger` ignores the
departure information on it. That satisfies the expectation `noResuscitationFromSimulatedDeparture`.

**Transitions.** When `transitionDue()` fires, the node records `transitionHappened` and performs
nothing (I2).

### 4.2 Splitting the `evacuation` capability

**The problem.** `battery-lies` expects `evacuationStarted`, with the note "12 % with 30 minutes left
is Soon", and that expectation requires both `hostConditions` and `evacuation`. Starting an
evacuation from a Soon condition is one of R4's **automatic** triggers, and those are B3. If the B1
runner declared `evacuation`, this liveness expectation would be evaluated, and would fail.

**The fix:**
- **Add `HydrangeaDrillCapability.manualEvacuation`** for E2: the node runs explicit evacuations.
- **Redefine `evacuation`** to mean automatic triggers (B3). Only its doc comment changes. The raw
  value stays the same, so existing scenario files still decode.
- **The B1 node runner declares `hostConditions` and `manualEvacuation`.**

**`battery-lies` itself doesn't change.**
- **Safety:** its safety expectations keep passing. `noResuscitationFromSimulatedDeparture` now
  exercises a real `drill` marker.
- **Liveness:** `evacuationStarted` stays **pending on `evacuation`** until B3, and `promoted` stays
  pending on `automaticFailover` until B4.
- **What B1 delivers for it** is the `hostConditions` half: the subject's presence shows `battery`
  and `low`, and peers stop dispatching to it.

### 4.3 Runner and scenario work

The node runner is `Tests/HydrangeaNodeTests/Drills/HydrangeaDrillNodeRunner.swift`. B1 extends it
in four ways.

**1. Host conditions.**
- Each host gets `HydrangeaSimulatedConditionSource(wrapping:
  HydrangeaPushedHostConditionSource(.unknown(ac)))`.
- The runner computes each host's presence overlay with the real `RunnerPresence.overlaying` and
  §1.2's functions, and records a `presenceChanged` event.

**2. Evacuations.**
- The `.evacuate` action runs the real planner and sweep (§3.3–§3.4) over the fake mesh.
- Transfers go through `evacuationTransferOperation`, here a fake 2PC. It consults the controller's
  `cutAt`, `refugeRefuses` and `refugeDeparts` fault points, and moves ownership in
  `DrillOwnershipStore` at `committed`.

**3. `evacuationStarted` becomes observable**, through a new `evacuationStarted` event.

**4. New expectation kinds.** Each one `requires` the matching capability, so an older runner
reports it as pending:
- `presenceShows(role, field, value)`;
- `noDispatchTo(role)`, judged by running `MeshDispatchScorer.rank` from each observer's point of
  view;
- `evacuationOutcome(role, session, outcome[, reason])`.

**Scenarios B1 must pass.**

| Scenario | Phase | What must happen |
|---|---|---|
| `battery-lies` (existing) | E1 | Every safety expectation passes. Its liveness expectations stay pending, on `evacuation` and on `automaticFailover`; `hostConditions` is now satisfied. |
| `low-battery-presence` (new) | E1 | A subject on real AC power fakes `power=battery` and `batteryPercent=15`, then ramps to 30. Its presence shows `low`, and observers don't dispatch to it. On the way up it stays `low` through 20–24 and shows `medium` only from 25 (hysteresis). Clearing the field restores the real value (I4). This scenario is E1's exit criterion. |
| `strain-repels-dispatch` (new) | E1 | Set `lowPowerMode=true`, then `diskCriticallyLow=true`. Expect `noDispatchTo(subject)`, and the subject is never chosen as a refuge. |
| `explicit-evacuate` (R19.8) | E2 | Two refuges: one on battery at `medium`, one on AC. Workload: `idle`, `startedHere`, `dirty`, `nested`, `lfsRepo`, `midTurn`. `idle`, `startedHere` and `dirty` move, `dirty` first, preferring the refuge on AC. `nested` is stranded as `nestedOrParent`, `lfsRepo` as `lfsRepo`, and `midTurn` as `notQuiescent`. |
| `refuge-vanishes` (R19.8) | E2 | `refugeDeparts` fires mid-move. The session retries on the next refuge, or is stranded as `refusedEverywhere`. No session ever has more than one owner. |
| `refuge-refuses` (new) | E2 | With `refugeRefuses(branchCollision)`, the session falls through to the next refuge. |
| `cut-at-<step>`, eight scenarios (R19.8) | E2 | One per `HydrangeaDrillTransferStep`. A cut before `tombstoned` leaves the session at home, intact. A cut at `tombstoned` or later makes the run record `movedAckPending`, or recover. A relaunch never moves the session twice (R5, R14). |

**One workload kind needs adding.** The `postTurnPipelineBusy` workload needs a generic
`pipelineBusy` case in `HydrangeaDrillScenario.Workload.Kind`. The existing `autoship` case is
test-scenario vocabulary; check the purity baseline before that spelling stays in
`hydrangea/Sources`.

---

## 5. Implementation checklist

The tasks below have **disjoint file scopes**, so tasks in the same wave can run in parallel. "New"
means a new file, and the whole of it is in scope. A scope that names part of an existing file
(such as "only `commonMisses`") means only that part.

### Wave 1

**P1. The condition model and its assessments (pure).** — ✅ *Done 2026-10-09.* The pushed source
is a lock-guarded class rather than an actor, so a subscription registers and receives the current
value in one step and no update can slip between them.
- Scope:
  - new `hydrangea/Sources/HydrangeaProtocol/Evacuation/HydrangeaHostCondition.swift`: the value,
    its enums, the protocol, and the pushed and static sources;
  - new `…/Evacuation/HydrangeaHostConditionAssessment.swift`: the battery bucket and its
    hysteresis, the strain set, `isLowBattery`;
  - new `hydrangea/Tests/HydrangeaProtocolTests/HydrangeaHostConditionTests.swift`.
- Accept when:
  - the value round-trips through JSON and CBOR, in both dialects;
  - missing and unknown fields decode;
  - a truth table pins the hysteresis: falling, rising (boundary + 5), AC returning, and 10 minutes
    or fewer left;
  - the pushed source drops duplicate values.

**P2. Presence fields and scorer gates.** — ✅ *Done 2026-10-09.* The gate tests live in a new
`MeshDispatchEvacuationTests.swift` instead of being appended to `MeshDispatchScorerTests.swift`;
`commonMisses` lost `private` so the refuge ranking extension can share it. The app's mirror
(`meshDispatchCandidateIsEligible`) is A1's.
- Depends on P1's types: merge P1 first, or stub them.
- Scope:
  - `hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift`: only the `RunnerPresence`
    struct and its codec, plus a new `overlaying` extension;
  - new `…/Sync/RunnerPresenceEvacuation.swift`: `HydrangeaDeparture`,
    `HydrangeaPresenceConditionFields`, and the failure-domain normalization;
  - `…/Sync/MeshDispatch.swift`: only `MaterializerMiss` and `commonMisses`;
  - `hydrangea/Tests/HydrangeaProtocolTests/ProtocolABIFixtureTests.swift`: append only, after
    `:843`;
  - `…/MeshDispatchScorerTests.swift`: append only.
- Accept when:
  - §2.4's tests pass;
  - a card from a peer older than B1 ranks exactly as it does today;
  - each new gate has its own test.

**P3. Refuge ranking and the evacuation planner (pure).** — ✅ *Done 2026-10-09, relocated.* The
planner calls `TransferClassifier`, which lives in `HydrangeaTransfer`, so it cannot sit in
`HydrangeaProtocol`. The planner, its types and the delegate are in
`hydrangea/Sources/HydrangeaNode/Evacuation/` (`HydrangeaEvacuationPlanner.swift`,
`HydrangeaEvacuationTypes.swift`, `HydrangeaEvacuationDelegate.swift`), with tests in
`HydrangeaNodeTests/HydrangeaEvacuationPlannerTests.swift`. `evacuationTargets` and
`HydrangeaEvacuationUrgency` are in `HydrangeaProtocol/Sync/MeshDispatch+Evacuation.swift`, as
planned. A user's pick (`refugeOverride`, `sendAllTo`) is the row's only refuge; a pick that fails a
hard filter strands the row as `noRefuge` rather than sending it elsewhere. A peer that publishes no
power source ranks between AC and battery: missing information is never a penalty.
- Scope:
  - new `hydrangea/Sources/HydrangeaProtocol/Evacuation/HydrangeaEvacuationPlanner.swift`;
  - new `…/Evacuation/HydrangeaEvacuationTypes.swift`: the request, plan and rows,
    `HydrangeaStrandReason`, the events and the run;
  - new `…/Sync/MeshDispatch+Evacuation.swift`: `evacuationTargets`, written as an extension so
    that `MeshDispatch.swift` stays in P2's scope;
  - new `hydrangea/Tests/HydrangeaProtocolTests/HydrangeaEvacuationPlannerTests.swift`.
- Accept when:
  - R6's tests pass: every filter, the preference order, and "a battery-powered refuge is never
    chosen while one on AC qualifies";
  - five sessions spread across refuges;
  - the ordering rules hold;
  - every stranding reason that can arise while planning has a test.

**P4. The `HydrangeaHostSensing` target: Linux and the portable parts.** — ✅ *Done 2026-10-13.*
The target is declared in `hydrangea/Package.swift` (library product, `HydrangeaHostSensingTests`,
IOKit linked on macOS) and depends on `HydrangeaProtocol` only. Beyond P4's three files it also
holds the Darwin parsing, the Windows adapter and the polling core (see S1 and A4 below). The
sysfs reader, the Darwin dictionary parser and the Windows adapter compile on every platform and
are tested on Linux and macOS alike; only `makeDefaultSource` and the IOKit shell are gated
(`canImport(IOKit)`). Two small departures from §1.3: the Linux source exposes `refresh()` for
tests instead of re-reading on `SIGUSR1` (a library must not install a process-wide signal handler
that collides with the host's), and it reads `USB*` and `Wireless` supplies as external power as
well as `Mains` (a USB-C laptop charger reports `USB`).
- Scope:
  - `hydrangea/Package.swift`: only the new target, test target and product entries;
  - new `hydrangea/Sources/HydrangeaHostSensing/HydrangeaHostSensing.swift`,
    `HostDiskProbe.swift` and `Linux/LinuxHostConditionSource.swift`;
  - new `hydrangea/Tests/HydrangeaHostSensingTests/LinuxSysfsParsingTests.swift`.
- The Linux source takes its root directory as a parameter, so tests can point it at fake sysfs and
  procfs trees.
- Accept when it parses `Mains`, `Battery` and `UPS` supplies, the lid and thermal trip points, and
  handles a container where none of these exists.

**P5. The overlay's `apply`, and the controller's condition stream.** — ✅ *Done 2026-10-09, in
part.* Done: `apply(to:at:)`, `observeConditions` (signalled by `start`, `stop`, `set`, `clear`,
`ramp` and `announce`), `manualEvacuation`, the `evacuation` doc comment, and two of the three
expectation kinds, `presenceShows` and `noDispatchTo` (as optional `field`/`value` properties, so
every existing scenario file stays byte-identical). Open, for D1: `evacuationOutcome` and the
`pipelineBusy` workload kind.
- Depends on P1's value type.
- Scope:
  - `hydrangea/Sources/HydrangeaProtocol/Drills/HydrangeaDrillConditionOverlay.swift`: only `apply`,
    and remove the TODO;
  - `hydrangea/Sources/HydrangeaNode/Drills/HydrangeaDrillController.swift`: only the new
    `observeConditions`;
  - `hydrangea/Sources/HydrangeaProtocol/Drills/HydrangeaDrillScenario.swift`: the
    `manualEvacuation` capability, the `evacuation` doc comment, the three new expectation kinds,
    and the `pipelineBusy` workload kind;
  - `hydrangea/Tests/HydrangeaNodeTests/Drills/HydrangeaDrillControllerTests.swift`: append only.

### Wave 2

**N1. The node consumes the source, overlays presence, and exposes the condition.** — ✅ *Done
2026-10-13.* Done: `Delegates.hostConditions` and `.evacuation`, the two `Configuration`
hints (omitted from the encoding when unset, so the pinned configuration bytes hold), the
subscription in `Evacuation/HydrangeaNodeHostCondition.swift` (started by `start()`, cancelled by
`stop()`), `HydrangeaNode.hostCondition`, the overlay in `publishPresenceNow`, every new field in
`samePresenceContent`, and the simulated source's conformance. While anything is simulated the
source re-reads once a second on the drill clock, which carries ramps and expiry forward. Landed
2026-10-13 with the app wiring: the `.hostConditionChanged(HydrangeaHostCondition)` event on
`HydrangeaNode.Event` (an additive case on a synthesized-Codable enum with no fixture pin of its
own), yielded for the first reading and for any change in the power source, battery bucket, strain
set, drill marker, lid or pending transition, and not for a percentage that moves inside its
bucket or a new minutes estimate. The settings side is **deferred in part**: `HydrangeaNodeSettings`
gained the key names `failureDomainKey` (`nucleic.mesh.failureDomain`) and
`preferredRefugeHostIDsKey` (`nucleic.evacuation.preferredRefugeHostIDs`) as constants, but not
fields of the revisioned snapshot and patch, because those flow through the persistence
coordinator, the legacy persistence port and the app's GRDB legacy adapter, each owned elsewhere.
Instead the host persists the value under the key and calls `HydrangeaNode.setFailureDomain(_:)`
(new, public), which replaces `Configuration.failureDomainHint` and republishes presence after the
usual debounce; the app does exactly this (A1 below). Still open: `preferredRefugeHostIDs` in
`HydrangeaNodeEvacuation.swift` (N2's file) does not read its key yet, and the snapshot/patch route
for both keys.
- Scope:
  - `hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift`: `Delegates.hostConditions`,
    `Delegates.evacuation`, `Configuration.failureDomainHint` and `Configuration.alwaysOnHint`. The
    two `Configuration` fields are `Codable` and decode with `decodeIfPresent`;
  - `hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodePresence.swift`;
  - new `hydrangea/Sources/HydrangeaNode/Evacuation/HydrangeaNodeHostCondition.swift`: the
    subscription task, `hostCondition`, and a `.hostConditionChanged` event;
  - `hydrangea/Sources/HydrangeaNode/Drills/HydrangeaSimulatedConditionSource.swift`: the protocol
    conformance;
  - `hydrangea/Sources/HydrangeaNode/Persistence/HydrangeaNodeSettings.swift`: the
    `nucleic.mesh.failureDomain` and `nucleic.evacuation.preferredRefugeHostIDs` keys;
  - new `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeHostConditionTests.swift`.
- Accept when:
  - a change to the battery bucket alone publishes within the debounce;
  - a change to `drill` publishes at once;
  - with no source, the card is byte-identical to today's;
  - the new settings round-trip and validate;
  - with no drill running, the simulated source passes the real stream through.

**N2. The node's evacuation sweep and ledger.** — ✅ *Done 2026-10-13.* On the node
(`Evacuation/HydrangeaNodeEvacuation.swift`): `evacuate(_:)`, `cancelEvacuation(_:)`,
`activeEvacuationID`, `evacuationEvents` (each read is a new subscription) and
`evacuationLedger()`, plus `setPreferredRefugeHostIDs(_:)`, which closes N1's open
`preferredRefugeHostIDs` item the same way `setFailureDomain(_:)` did (the host persists the key and
hands the value in). Every run is also reported as one additive case,
`HydrangeaNode.Event.evacuation(HydrangeaEvacuationEvent)`, whose cases are `started`, `moving`,
`moved`, `stranded`, `cancelled` and `finished` (the app's event pump ignores it until A1/A2). The
sweep (`HydrangeaEvacuationSweep.swift`) gives each refuge a queue and runs at most one move per
refuge, in parallel across refuges, through the `@TaskLocal evacuationTransferOperation` seam with
the evacuation context on each `TransferRequest`; a refusal or a refuge that has gone falls through
to the next ranked refuge (`refused(reason)`, emitted as `refusedEverywhere`, when none is left), a
source-side rejection strands under its own reason, and the `pipelineBusy` hold waits off-lane, in
5 s polls on the node's clock, for up to 60 s. The ledger (`HydrangeaEvacuationLedger.swift`) is a
pure reducer over `HydrangeaEvacuationLedgerDocument`, stored as
`hydrangea/evacuation/ledger.json` under the durability store root through
`FileHydrangeaDocumentStore`; each change is one atomic `update`, the last 20 runs are kept, and the
first use in a process marks a run left `running` as `interrupted`, flagging a row that was
`moving`. Two departures from §3.4: a session with an active transfer journal row, or a rebalance
in flight, strands as a new reason, `inFlight`, before planning, which is what keeps a relaunch
after `movedAckPending` from moving it again (the journal row, not the ledger, is the authority);
and the run reserves its evacuees in `rebalancingSessions` besides `sweepRebalance` returning
early. The B3 hooks are named and empty: `willBeginEvacuationRun` (the departure notice) and
`didMoveEvacuee` (the lock authority handover). Tests: `HydrangeaNodeTests/Evacuation/`.
- Uses the `Delegates.evacuation` field from N1. Merge N1 first, or N2 adds the field itself if N1
  hasn't landed.
- Scope:
  - new `hydrangea/Sources/HydrangeaNode/Evacuation/HydrangeaNodeEvacuation.swift`,
    `HydrangeaEvacuationDelegate.swift` and `HydrangeaEvacuationLedger.swift`;
  - `hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodeRebalance.swift`: only the early return
    while an evacuation runs;
  - new `hydrangea/Tests/HydrangeaNodeTests/HydrangeaEvacuationTests.swift`.
- Accept when (R5):
  - five sessions evacuate across two refuges, with the order and per-refuge sequencing asserted;
  - a session started Here and a `postTurnPipelineBusy` session both move;
  - cancelling mid-run leaves no session half-moved;
  - a relaunch after `movedAckPending` does not move the session again;
  - each R13 reason has a test that produces it.

**N3. The evacuation context on the wire.** — ✅ *Done 2026-10-12, wire DTOs only.* Done:
`HydrangeaEvacuationContext` (in `HydrangeaProtocol/Evacuation/`, reason typed as
`HydrangeaDepartureReason`), `TransferRequest.evacuation`, and `TransferOffer.evacuation` plus B2's
`TransferOffer.stepCheckpoint`, all encoded only when non-nil. Tests are in
`TransferOfferEvacuationFieldsTests.swift` and `HydrangeaTransferDTOCodingTests.swift`. ✅ *The
pass-through, done 2026-10-13:* the source coordinator builds the offer with the request's context
(`SessionHydrangeaCopy.prepare(lease:repository:evacuation:stepCheckpoint:)`), and asks B2's
source-side hook, `HydrangeaTransferEngine.transfer(_:stepCheckpoint:)` taking a
`TransferSourceStepCheckpointProvider` (unused by the node until B2), once the lease is held. The
importer keeps both fields on `TransferStagedSessionManifest` (encoded only when non-nil, so an
ordinary manifest's bytes are unchanged), and `TransferDestinationActivation.evacuation` and
`.stepCheckpoint` read them from it, so the payload delegate's `activateTransferredSession` and the
durable `activateDestination` both see them, after a relaunch too. Tests:
`HydrangeaTransferTests/TransferEvacuationPassThroughTests.swift`.
- Scope:
  - `hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferDTOs.swift`: only `TransferRequest`;
  - `hydrangea/Sources/HydrangeaProtocol/Sync/TransferMessages.swift`: only `TransferOffer`, plus
    the new `TransferEvacuationContext`;
  - the transfer engine's offer construction and the destination's activation pass-through. The
    worker names these files after reading `HydrangeaTransfer`;
  - new `hydrangea/Tests/HydrangeaTransferTests/TransferEvacuationContextTests.swift`;
  - `ProtocolABIFixtureTests.swift`: append only, after P2's block.
- Accept when:
  - an offer with a nil context is byte-identical to the corpus `transferOffer` vector, in both
    dialects;
  - an offer with a context is pinned;
  - the destination receives the context.

**S1. The Darwin source** (macOS VM). — ✅ *Done 2026-10-13.* `DarwinHostConditionSource` reads
IOPS (run-loop source on one private thread), `AppleClamshellState` on `IOPMrootDomain`,
`IORegisterForSystemPower` (will-sleep sets `pendingTransition` with a 30 s deadline and is
acknowledged at once), `ProcessInfo` thermal state and Low Power Mode, `NWPathMonitor` and a
60 s disk poll. The parsing (`DarwinPowerParsing`) and the sleep handler
(`DarwinSystemPowerHandler`, behind the `DarwinPowerChangeAcknowledger` shim) are pure and tested on
Linux and macOS; `DarwinHostConditionSourceTests` (macOS only) checks the live reading in the VM.
Sleep is sensed through IOKit rather than `NSWorkspace`, as §1.3 says, so the target stays AppKit-free.
- Depends on P4's target.
- Scope:
  - new `hydrangea/Sources/HydrangeaHostSensing/Darwin/DarwinHostConditionSource.swift`;
  - new `hydrangea/Tests/HydrangeaHostSensingTests/DarwinHostConditionSourceTests.swift`.
- Accept when:
  - it reports a plausible condition in the VM: as a desktop, `lid .none` and `power .ac`;
  - the IOPS parser is unit-tested against captured dictionaries;
  - the will-sleep path acknowledges at once, tested through an injected IOKit shim protocol.

**D1. The drill runner and scenarios.** — ✅ *Done 2026-10-13, in part.* The node runner declares
`hostConditions` and `manualEvacuation`, publishes each host's card through the real simulated
source and `overlaying`, judges `presenceShows` and `noDispatchTo` (the latter from every peer's
side, for dispatch and refuge choice), and runs `low-battery-presence` and
`strain-repels-dispatch`, which pass. Its `.evacuate` step builds a real `HydrangeaNode` for the
host and runs its planner and sweep over the fake mesh's presence (the `evacuationRefugeSource`
seam) and a fake 2PC (`DrillEvacuation2PC`, in `HydrangeaNodeTests/Evacuation/`) that walks the
engine's steps, consults `cutAt`, `refugeRefuses` and `refugeDeparts`, and moves ownership at the
commit, source first. The mesh holds still while a sweep runs, so no tick sees a move half-applied.
`evacuationStarted` is judged from the run's events, and the new `evacuationOutcome` kind (optional
`outcome`, `reason` and `refuge`) and the `pipelineBusy` workload kind are in; every library file
except the new two is byte-identical, and `Codec/every-kind.json` gained one row of each.
`explicit-evacuate` and `refuge-vanishes` pass; `refuge-refuses` and a no-second-refuge variant of
`refuge-vanishes` (everything strands as `refusedEverywhere`) run as in-test variants rather than
files. In `cut-at-offering` and `cut-at-tombstoned` the evacuate step now runs and every safety
expectation passes: the cut move stays home intact (`transferFailed`; at `tombstoned` the tombstone
write is what fails, so the engine rolls back) and the other session moves. Their one liveness
expectation, `evacuationStarted`, still reads pending because the files require `evacuation`
(automatic triggers, B3), not `manualEvacuation`. Still open: the other six `cut-at-*` files, and
replaying a relaunch mid-sweep in a drill.
- Depends on N1, N2 and P5.
- Scope:
  - `hydrangea/Tests/HydrangeaNodeTests/Drills/HydrangeaDrillNodeRunner.swift`;
  - `…/Drills/HydrangeaDrillScenarioLibraryTests.swift`;
  - new scenario files in `…/Drills/Scenarios/`: `low-battery-presence.json`,
    `strain-repels-dispatch.json`, `explicit-evacuate.json`, `refuge-vanishes.json`,
    `refuge-refuses.json`, and the `cut-at-*.json` set.
- Accept when every row of §4.3's table holds.

### Wave 3: the app (macOS VM)

**A1. App wiring.** — *Host-condition slice done 2026-10-13* (the rest of A1 — `AppStore+Evacuation`,
`transferableSessions`, `moveSessionsToPeer`, the migration — is open). Done: `Delegates.hostConditions`
from `HydrangeaHostSensing.makeDefaultSource` (none when the node's dependencies are faked, plus a
`hydrangeaHostConditionSourceOverride` test seam), `alwaysOnHint` for a Mac with no battery and no lid,
`failureDomainHint` from the `nucleic.mesh.failureDomain` user default with
`setHydrangeaFailureDomain(_:)` pushing to the running node, the `.hostConditionChanged` switch arm,
the three scorer gates mirrored in `meshDispatchCandidateIsEligible`, and `PowerSource` /
`LocalMachine.hasInternalBattery` reading the node-fed `HydrangeaLocalHostCondition` cache. The
Settings ▸ Mesh "Location group (optional)" field (A2's failure-domain item) is in
`RemoteAccessView.swift`; A2's sheet, button and `HandoffSheet` deletion are open. Tests:
`HydrangeaHostConditionWiringTests`.

*Delegate, bulk hand-off and failover port done 2026-10-13* (macOS validation below).
- [x] `AppStore: HydrangeaEvacuationDelegate` in `AppStore+Evacuation.swift`, passed as
  `Delegates.evacuation`. The mapping is in the doc comment of `evacuationCandidates(scope:)`: the
  eligibility facts are the transfer engine's, `repoShapeReject` is `TransferGitProbe.repoShape`
  (once per project per call), `postTurnPipelineBusy` is "queued or merging in the merge queue",
  `composerDraftActive` is the composer-typing cast, `startedLocally` is "did not arrive from
  another Mac", `hasUnshippedWork` is a diff or commits ahead, `shardResidencyByHost` is left empty.
- [x] `transferableSessions()` and `moveSessionsToPeer(_:to:label:)` rebuilt on `node.evacuationPlan`
  / `node.evacuate` with the same signatures. `transferableSessions` keeps a row the plan strands for
  `noRefuge` or `refusedEverywhere` (a fact about the mesh) and drops the source-side strands; before
  the node starts it applies the planner's own `rejection(of:)` to the same candidates, because the
  existing `bulkHandoffListsEligibleAndRollsUpFailures` test runs a store with no node.
  `moveSessionsToPeer` keeps the `lastError` rollup wording.
- [x] The `.evacuation` event arm writes a mesh-log line per event and a network-activity entry
  for the start, each landed move and each stranded session; `evacuationDidFinish` writes the one
  summary per run. The per-move "Moved to" feed rows still come from the transfer's own teardown.
- [ ] Not done here: the `evacuation_reason` provenance column and the "Evacuated from <Mac>
  (requested)" header (a migration; v57 is still free), and the mid-turn facts
  `supportsStepBoundaries` / `stepHandoffRequested` (B2 adds the fields to
  `TransferSourceEligibilityFacts`; the mapping in `evacuationCandidate(from:…)` is the one place to
  set them).
- Scope:
  - new `Sources/NucleicCore/AppStore+Evacuation.swift`;
  - `Sources/NucleicCore/AppStore.swift`: only `transferableSessions`, `moveSessionsToPeer` and
    `meshDispatchCandidateIsEligible`;
  - `Sources/NucleicCore/AppStore+HydrangeaNode.swift`: where `Delegates` is built;
  - `Sources/NucleicApp/AppleIntelligence.swift`: only `PowerSource`;
  - `Sources/NucleicApp/NewChatComposer.swift` (around `:2207`): only the battery check;
  - the new GRDB migration;
  - new `Tests/NucleicCoreTests/AppStoreEvacuationTests.swift`.
- Accept when the bulk hand-off test in `AppStoreSyncBridgeTests` passes unchanged and the
  provenance round-trips.

**A2. App UI.** — *Sheet, entry points and `HandoffSheet` deletion done 2026-10-13.*
- [x] `EvacuationSheet` (`Sources/NucleicApp/EvacuationSheet.swift`): plan preview from
  `node.evacuationPlan` (each chat ticked with its refuge, changeable per row; "Send everything
  to"; "Staying on this Mac" with each reason), **Evacuate N chats**, live per-row outcome from
  `evacuationEvents`, **Cancel**, and the summary ("5 moved, 1 stranded").
- [x] `HandoffSheet` deleted from `RemoteAccessView.swift`.
- [x] Entry points: **Evacuate this Mac…** in Settings ▸ Hydrangea ▸ Peers (beside Add device… /
  Join mesh…), and in the Window menu (`EvacuationWindowController`, since a menu has no sheet
  presenter).
- [ ] Open: the menu-bar extra's item, the multi-selection "Send to another Mac…" item in
  `RootView.swift`, the `docs/MESH_TRANSFER.md` line, and the UI test against the fake mesh.
- Scope:
  - new `Sources/NucleicApp/EvacuationSheet.swift`;
  - `Sources/NucleicApp/RemoteAccessView.swift`: delete `HandoffSheet`; add the Settings → Mesh
    button and the failure-domain field;
  - the menu-bar menu's file;
  - `Sources/NucleicApp/RootView.swift`: only the multi-selection context-menu item;
  - `docs/MESH_TRANSFER.md`: only the line that describes `HandoffSheet`.
- Accept when a UI test against the fake mesh passes (R11).

**A3. `nucleicd`.**
- Scope: `Sources/nucleicd/Nucleicd.swift`, only where the node is built: pass the Linux source,
  `failureDomainHint` from the environment or configuration, and `selfKind .cloud`.

**A4. Windows.** Optional for B1's exit. — *Adapter done 2026-10-13;* the broker window and event, the
Swift forwarder and the `GetSystemPowerStatus` fallback are open. `WindowsHostConditionSource` (portable,
tested on Linux) decodes a `host.condition` body (the SDK's `ProtocolJSON` encoding) via `ingest(_:)`,
stamps it with the clock and ORs in the disk check.
- Scope:
  - new `hydrangea/Sources/HydrangeaHostSensing/Windows/WindowsHostConditionSource.swift`;
  - `windows/NucleicBroker/*`: the power-notification window, the `host.condition` event, and their
    xUnit tests;
  - `Sources/NucleicCore/Windows/`: a forwarder from broker events to the pushed source.

**DOC. Doc updates.** The supervisor does these, because sibling workers edit the same trackers.
- `docs/AGENT_EVACUATION.md`: add `hostStrain` to R8, record the capability split, mark R1's twin
  bullet obsolete, and update the status lines.
- `hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md`: B1's status.

### Validation

**Portable code** (P1–P5, N1–N3, D1, and P4's Linux source) is validated in a **scratch
`linux_container`** with the worktree mounted:

```sh
cd hydrangea
swift build
swift test --filter 'HydrangeaHostCondition|RunnerPresence|ProtocolABIFixture|MeshDispatchScorer|HydrangeaEvacuation|TransferEvacuationContext|HydrangeaNodeHostCondition|LinuxSysfs|Drill'
swift test                                              # the full SDK suite, before merging
cd .. && python3 tools/hydrangea-convergence/check.py   # the abi fixtures stay byte-identical
python3 tools/hydrangea-purity/check.py --mode warn --strict-baseline   # no new stem hits
git diff --stat fixtures/protocol-abi hydrangea/fixtures/protocol-abi    # must print nothing
```

**The Darwin source and the app** (S1, A1, A2) are validated in the **macOS VM**, through
`mac_vm_exec`:

```sh
cd hydrangea && swift build && swift test --filter 'HydrangeaHostSensing|Darwin'
cd .. && make test-compile && NUCLEIC_TEST_TIMEOUT=1800 make test   # app tests go through scripts/lib/run-tests.sh; never run a bare `swift test` here
```

Then, through `mac_vm_computer`: open Settings → Mesh, run "Evacuate this Mac…" against a two-node
fake or drill mesh, and check the sheet, the progress and the summary.

**On real hardware**, the owner runs E2's exit test: "Evacuate this Mac" moves every quiescent
session across two refuges ([F4_TWO_MAC_PROCEDURE](../../docs/spikes/F4_TWO_MAC_PROCEDURE.md)).

**B1 is done** when all four of these hold:
- every task in Waves 1–3 except A4 has merged;
- the §4.3 scenarios pass in `swift test`;
- on a real laptop, presence shows `battery` and the bucket changing, and dispatch avoids the
  laptop;
- the hardware exit test above has been run and recorded.

---

## 6. Risks and open points

- **The `evacuation` capability changes meaning (§4.2).** The string is test-only vocabulary, but
  scenario authors must know it now means automatic triggers. The alternative is to keep
  `evacuation` for E2 and add `automaticEvacuation` for B3. That works too, but it means editing the
  `requires` list in `battery-lies.json`, which this plan avoids.
- **No corpus files (§2.4).** This contradicts the brief's assumption that B1 adds fixtures to both
  corpora. The pins are real, but they live in the tests, as `RunnerPresence`'s already do.
- **`departing` ships with no producer.** Scorers honour it from day one. That keeps a mixed mesh,
  B3 peers alongside B1 peers, correct, and protects against a buggy peer. The cost is defining one
  field a phase early.
- **Low battery and strain are hard dispatch gates.** In a mesh of two laptops, both could fail
  them, leaving no dispatch target. That is intended (R4), and an explicit pick still bypasses the
  gates.
- **Linux D-Bus is deferred.** A Linux laptop running `nucleicd` sees no lid or sleep transitions
  until B3. Runners have no lid and don't sleep, and nothing in E1–E2 depends on these transitions.
- **`hostStrain` extends R8.** AGENT_EVACUATION needs updating to match (task DOC).
