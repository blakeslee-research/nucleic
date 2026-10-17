# Hydrangea SDK Phase 8 cutover runbook

Platform plan item **F2** ([HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md)). Design:
[HYDRANGEA_SDK_DESIGN.md](HYDRANGEA_SDK_DESIGN.md) §7.2, §7.4 step 3, §7.5, §8.3, and the §9
Phase 8 row. Written 2026-10-08 against `dev` at `5edb4dbd7`.

**Owner decision (2026-10-08).** Prepare the whole cutover on one branch and validate it on Linux
(scratch container) and in a macOS VM. Then **hold the merge** until the owner confirms the fleet
gate (§1.4). Nothing in this runbook merges to `dev` on its own authority.

**What the cutover is.** The monorepo stops compiling its own copies of the SDK. These go away:

- the `NucleicProtocol`, `NucleicTailnet`, and root `HydrangeaProjectionStore` targets;
- the twinned files under `Sources/NucleicCore/{Sync,Transfer,Mirror,Cast,Node,Hydrangea}`;
- their test twins.

The root package then takes a SwiftPM path dependency on `hydrangea/`, and every importer moves to
the `Hydrangea*` modules. In the same release, negotiated v2 wire emit and the three safe local
dual-writes turn on, each behind its own runtime kill switch. The convergence gate shrinks to the
pairs that remain twinned.

**How to use this document.**

- Work top to bottom, and tick §10 as you go.
- A **Verify during execution** note marks a fact that could not be established without building.
  Settle it with the command the note names.
- If the result differs from what the note expects, stop and ask the supervisor. Do not improvise.
- All counts were measured with grep and the appendix scripts on 2026-10-08. They are a plan. After
  the import flip, the compiler is the authority.

---

## 1. Pre-flight checks

Run all of these on the cutover branch **before changing any code**. Every one must pass. If one
fails, the cutover is not ready: stop, because fixing it is another task.

### 1.1 Convergence checkers green

```sh
python3 tools/hydrangea-convergence/check.py
bash scripts/check-hydrangea-mirror.sh
```

Expected output:

- `check.py` ends with `SUMMARY <N> PASS, 0 DRIFT, <N> checked (0 missing, 0 unmapped); <M> documented exclusions`.
- The mirror script prints `hydrangea/ mirror in sync: <K> file pair(s) match modulo import lines.`

On 2026-10-08 neither was green, and a sibling worker is reconciling them. `check.py` reported
`348 PASS, 11 DRIFT, 359 checked (0 missing, 7 unmapped)`, and the mirror script reported 2
problems. This is what each problem item needs before the cutover can start:

| Item | Needed for pre-flight |
| --- | --- |
| `WireMessageTests.swift`, `HydrangeaService.swift`, `DirectStartChatSyncTests.swift`, `MeshDispatchSyncTests.swift` | Reconcile the content drift into `hydrangea/`. |
| `Sources/NucleicProtocol/JSONValueDecoder.swift` | Port it to `hydrangea/Sources/HydrangeaProtocol/JSONValueDecoder.swift` and map it. It is generic `JSONValue` decoding with no product vocabulary. |
| `Sources/NucleicCore/Sync/CredentialLineage.swift` | Either map it into `HydrangeaMesh`, or add it to the mesh mapping's `monorepo_ignored` as app-only. Either is fine, but it must be classified. |
| `HydrangeaChunkerTests.swift`, `HydrangeaExpectations.swift` (core and node test trees) | Map them. |
| Mirror script: `GitRunnerTimeoutTests.swift` reported as extra in the mirror | Allow-list it or reconcile it. |

Once both checkers are green, the SDK is a **superset** of every twin. That property is what makes
deleting the monorepo copies safe.

### 1.2 Fixture corpora identical

```sh
diff -rq fixtures/protocol-abi hydrangea/fixtures/protocol-abi && echo IDENTICAL
find fixtures/protocol-abi/v1 -type f | wc -l   # 264 on 2026-10-08
find fixtures/protocol-abi/v2 -type f | wc -l   # 264 on 2026-10-08
git log -3 --format='%h %ad %s' --date=short -- fixtures/protocol-abi/v1 hydrangea/fixtures/protocol-abi/v1
```

Expected: the `diff` prints `IDENTICAL`. Every v1 change in the log must be an owner-reviewed
additive regeneration, of the kind the SDK_DESIGN §7.4 slices record. The v1 corpus is byte-frozen
(§7.3, README); never regenerate it to make something pass.

### 1.3 Persistence and upgrade gates green

§7.4 step 2 requires three things:

- all eight §6 source IDs verified;
- the frozen envelope-v1 Phase-6-write/Phase-7-read gate passing;
- upgrade→downgrade→upgrade passing for files, real GRDB, UserDefaults, and secrets, with host-key
  fingerprints preserved.

The eight IDs are the `HydrangeaPersistenceSourceID` cases in
`hydrangea/Sources/HydrangeaNode/Persistence/HydrangeaPersistenceModels.swift`: `meshDispatch`,
`sessionAttribution`, `sessionMirror`, `settings`, `credentialTombstones`, `pairedDevices`,
`hostIdentity`, and `relayCredential`.

In the Linux scratch container (setup in §8.1):

```sh
swift test --package-path hydrangea --scratch-path "$WT/.build-cutover-sdk" \
  --filter 'HydrangeaPersistence|HydrangeaIdentitySecretImport|HydrangeaPairedDeviceImport|HydrangeaSessionAttribution|MeshDispatchUpgradeRoundTrip|MeshDispatchDualWrite|HydrangeaStoreLocation|HydrangeaCrypto'
```

In the macOS VM, because GRDB and the real Keychain are Darwin-only in `NucleicCoreTests`:

```sh
swift test $(bash scripts/lib/build-scratch.sh) \
  --filter 'HydrangeaPersistenceGRDBRoundTrip|GRDBMetadataStore|AppStoreHydrangeaPersistence|HydrangeaSecretStoreIntegration'
```

Expected: zero failures in both. A failure here blocks the cutover.

> **Verify during execution:** these filters come from today's test file names. If
> `swift test --list-tests` shows a suite was renamed, use its new name. Never drop a suite from
> the filter.
>
> **Outcome (2026-10-09):** every filter name still matches a suite: 8 SDK prefixes (6 files for
> `HydrangeaPersistence*`, 1 file each for the rest) and 4 root suites. On Linux, the full SDK run
> (§8.1) covered them. On Darwin, the root filter ran 72 tests in 5 suites, with no failures.

### 1.4 Fleet gate (owner confirms; the merge waits on this)

The owner confirms **all** of the following and records the date under F2 in
`HYDRANGEA_PLATFORM_PLAN.md`:

1. **The decode gate passes on every participating release channel.**
   - Where to read it: in the app, open **Hydrangea Mesh Viewer**, then the **Fleet gate** section
     (`HydrangeaFleetGateSection` in `Sources/NucleicApp/Panels/HydrangeaFleetGateView.swift`). It
     shows `HydrangeaFleetGateSummary.decodeGate`, both overall and per release channel.
   - What passing means: zero **unattested** and zero **regressed** devices. A channel showing
     `notApplicable` is fine.
   - Check it on each Mac that holds pairings. The summary lists only devices paired to the host
     you are looking at.
2. **All eight persistence sources show `verified`** on every owner Mac.
   > **Verify during execution:** no Mac UI shows `HydrangeaPersistenceSourceStatus` today. The only
   > grep hit outside `Node/` is `Sources/NucleicCore/Persistence/HydrangeaLegacyPersistenceAdapter.swift`.
   > Until a readout exists, the owner can read the import-marker documents under
   > `<durabilityStoreRoot>/hydrangea/`, or the node diagnostics log. Ask the supervisor which
   > readout to give the owner.
   >
   > **Outcome (2026-10-09):** still true. Outside `Node/`, `HydrangeaPersistenceSourceStatus`
   > appears only in the legacy adapter. The cutover does not add a readout, and the choice of
   > readout is raised with the supervisor in the execution report as an owner action.
3. **The §7.2 start-verb pair is settled.** It was resolved and implemented on 2026-08-22.
4. **Fixture corpus v2 is final.** §1.2 passes, and there are no unreviewed v2 changes.
5. **The owner accepts the result of the two-Mac drill** (§8.4).

The same view also shows `cryptoFloor` and `retainedRestoreRoots`. These are **not** Phase 8 gates:
they gate Phase 9 and the `.full` GC mode. Do not wait on them, and do not act on them.

---

## 2. `Package.swift` changes

### 2.1 Root `Package.swift`

**Add the dependency.** Add this to `packageDependencies`, on every platform:

```swift
        // Phase 8 cutover (hydrangea/docs/HYDRANGEA_CUTOVER_RUNBOOK.md): the SDK is consumed from
        // the projected prefix as a path dependency; hydrangea/ stays the single source of truth.
        .package(path: "hydrangea"),
```

SwiftPM names the package `hydrangea`, after its directory. Every product reference below therefore
uses `package: "hydrangea"`.

**Delete these:**

| Delete | Where it is today |
| --- | --- |
| `protocolTarget` (`NucleicProtocol`) and `protocolTestsTarget` (`NucleicProtocolTests`) | Their `let` declarations, plus their entries in `crossPlatformTargets`. |
| The `NucleicTailnet` target | Inline in `crossPlatformTargets`. |
| `projectionStoreTarget` (`HydrangeaProjectionStore`) and `projectionStoreTestsTarget` | Their `let` declarations, plus their entries in `crossPlatformTargets`. **This must happen in the same commit**: two modules named `HydrangeaProjectionStore` in one graph is a SwiftPM error. |
| The `NucleicHydrangeaTests` test target | Inline in `crossPlatformTargets`. |
| The `NucleicProtocol`, `NucleicTailnet`, and `HydrangeaProjectionStore` products | `coreProducts`. |
| `tailscaleKitAvailable` and the root `TailscaleKit` `.binaryTarget` | The top of the file, and the end of `targets:`. The SDK now supplies the binary target (§2.3). |
| The whole `windowsProtocolOnly` branch | `let windowsProtocolOnly`, plus both ternaries in `Package(products:targets:)`. The Windows M0 leg moves to the SDK package (§7.2). |
| `"Sync/LANTransport.swift", "Sync/LANBrowser.swift", "Sync/LANAddress.swift", "Sync/MeshPathMonitor.swift"` | `computeNucleicCoreExcludes().appleOnlyEngineFiles`. These files are deleted, and a stale exclude makes SwiftPM warn. |

No other root test target exists only to test twins. Two test targets stay:

- `NucleicRemoteProjectionTests`, because `NucleicRemoteProjection` survives until Phase 12.
- `NucleicProtocolCTests`, which the Windows build needs.

**App-only protocol files: do NOT create a `NucleicPullRequests` target (owner decision, 2026-10-09).**
`PullRequestHandoff.swift` and `PullRequestReview.swift` are app-domain types. They must not go into
`HydrangeaProtocol` (§10.9 purity: product vocabulary, i.e. the `nucleic:pr-handoff` marker and the
`nucleic_pull_request_review` tool name, plus GitHub review semantics). An earlier draft of this
runbook proposed a new root target `NucleicPullRequests` so the iPhone could keep linking them. The
owner rejected that. Do not create `NucleicPullRequests`, `NucleicPullRequestsTests`, a
`NucleicPullRequests` product, or the iPhone pbxproj entries `PD00000000000000000005` and
`BF00000000000000000006`. Do this instead:

1. **Mac side: the types go into `NucleicCore`.** `git mv` the two sources into
   `Sources/NucleicCore/PRReview/` and the two tests into `Tests/NucleicCoreTests/`. Add
   `import HydrangeaProtocol` to `PullRequestReview.swift` (it uses `JSONValue`). Keep the
   declarations `public`: `NucleicApp` uses them. The `NucleicCore` files that use the types need no
   new import, and every `Sources/NucleicApp` file that uses them already has `import NucleicCore`.
   In both tests, change `@testable import NucleicProtocol` to `@testable import NucleicCore`, and
   add `import HydrangeaProtocol` to the review test. §4.2's `git mv` lines move them there.
2. **iPhone side: already done.** The phone has its own decode-only copies in
   `ios/NucleicRemote/NucleicRemote/PullRequests/PullRequestTypes.swift`. That folder is a
   file-system-synchronized group, so no pbxproj edit was needed. These are not sync-envelope message
   kinds. The handoff is JSON in a first-line HTML-comment marker inside a user message's text, and
   the review is the `input` of the `nucleic_pull_request_review` tool call, parsed leniently from a
   `JSONValue`. The handoff's JSON spellings are pinned by an explicit `CodingKeys` in the phone copy.
   The three iPhone call sites (`TranscriptRow.swift`, `PullRequestHandoffCard.swift`,
   `PullRequestReviewCard.swift`) were not edited; unqualified names now resolve to the local types.
   The iOS app target built clean for `generic/platform=iOS Simulator` with this change. The Mac and
   phone copies must be kept in sync by hand.
3. **One iPhone edit remains at the cutover.** `PullRequestTypes.swift` has `import NucleicProtocol`
   (for `JSONValue`). Change it to `import HydrangeaProtocol` together with the other iPhone imports (§7.1).
4. **After the cutover the iPhone must not import `NucleicProtocol` anywhere.** The only symbols in
   `NucleicProtocol` that `HydrangeaProtocol` lacks are `PullRequestHandoff` and `PullRequestReview`.
   `diff -rq Sources/NucleicProtocol hydrangea/Sources/HydrangeaProtocol` lists exactly those two
   files; every other file is byte-identical. The phone no longer takes them from the shared module,
   so no iPhone-used symbol is missing. Re-run that `diff -rq` before the cutover. Any newly listed
   file whose symbols the iPhone uses is a cutover blocker. One non-import reference also needs
   changing: `typealias WireSessionSummary = NucleicProtocol.SessionSummary` at
   `ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:13` must become
   `HydrangeaProtocol.SessionSummary`.

**Repoint every remaining dependency.** In this table, `P(x)` means
`.product(name: "x", package: "hydrangea")`.

| Target | Dependencies after cutover |
| --- | --- |
| `NucleicCore` | Replace `"NucleicProtocol"`, `"NucleicTailnet"`, and `"HydrangeaProjectionStore"` with `P(HydrangeaProtocol)`, `P(HydrangeaTailnet)`, `P(HydrangeaCore)`, `P(HydrangeaMesh)`, `P(HydrangeaContinuity)`, `P(HydrangeaTransfer)`, `P(HydrangeaMirror)`, `P(HydrangeaNode)`, and `P(HydrangeaProjectionStore)`. (The pull-request types now live in NucleicCore itself, `Sources/NucleicCore/PRReview/`.) Keep `NucleicMDM`, `NucleicProjection`, `NucleicLiveViews`, GRDB, SwiftTerm, containerization, and NIO. |
| `NucleicProjection` | `P(HydrangeaProtocol)`, `P(HydrangeaProjectionStore)` |
| `NucleicProjectionTests` | `"NucleicProjection"`, `P(HydrangeaProtocol)`, `P(HydrangeaProjectionStore)` |
| `NucleicLiveViews`, `NucleicLiveViewsTests` | `P(HydrangeaProtocol)` replaces `"NucleicProtocol"` |
| `NucleicRemoteProjection` (`projectionTarget`) | `P(HydrangeaProtocol)` |
| `NucleicRemoteProjectionTests` (both declarations: the Darwin list and `linuxProtocolCTargets`) | `"NucleicRemoteProjection"`, `P(HydrangeaProtocol)` |
| `NucleicProtocolC` (`protocolCTarget`) | `P(HydrangeaProtocol)`, `"NucleicRemoteProjection"` |
| `NucleicProtocolCTests` | `"NucleicProtocolC"`, `P(HydrangeaProtocol)`, `"NucleicRemoteProjection"`. The NIO products are unchanged. |
| `nucleic-smoke`, `nucleic-punch-harness` | `P(HydrangeaProtocol)` |
| `nucleicd`, `nucleic-hostd`, `nucleic-spike`, `fake-claude`, `fake-grok`, and the other spikes | `NucleicCore`, unchanged. Add a `P(...)` only where a source file needs a new import. Appendix C lists 1 file each for `nucleicd`, `nucleic-hostd`, and `nucleic-spike`. |
| `NucleicApp` | Add `P(HydrangeaProtocol)`, `P(HydrangeaCore)`, `P(HydrangeaMesh)`, `P(HydrangeaContinuity)`, `P(HydrangeaTransfer)`, and `P(HydrangeaNode)`. Prune any the compiler shows are unused. Appendix C lists 29 NucleicApp files. |
| `NucleicCoreTests` | Replace `"NucleicTailnet"` with `P(HydrangeaTailnet)`. Add every SDK product its files import; Appendix C lists 90 files. *As executed:* also `P(HydrangeaTestSupport)`, the test-only fixtures product added at the cutover (§2.2 item 5). |
| `NucleicAppTests` | Add the SDK products used by its 7 files in Appendix C. |

**Do not re-export SDK modules from NucleicCore with `@_exported import`.** A re-export would bring
the SDK's `HydrangeaCore.GitRunner`, `TransferGitProbe`, and `RepoTransferShape` into every
NucleicApp file. NucleicCore declares its own types with those names. Inside NucleicCore, the local
declarations simply shadow the SDK's. In NucleicApp, with both in scope, every use becomes an
ambiguity error (§3.4). Use explicit imports instead, as §8.3 step 3 prescribes.

### 2.2 `hydrangea/Package.swift`

**1. Pass the channel define through (required).** The SDK's `HydrangeaMesh` reads
`NUCLEIC_STABLE`, `NUCLEIC_RC`, `NUCLEIC_BETA`, and `NUCLEIC_CANARY` in two places:

- `LANTransport.swift:17`, for `LANListener.channelPreferredPort` (43760–43764)
- `TailnetTransport.swift:95`, for `channelSuffix`, which goes into the tailnet node name

The SDK manifest defines none of them. Without a define, a stable build would listen on the
*local* port (43764) and register on the tailnet as `nucleic-local-<mac>`. Channels would then
collide on both the LAN and the tailnet.

Add this, and set `swiftSettings: [.define(channelDefine)]` on `hydrangeaMeshTarget`:

```swift
// The embedding app's build channel (the monorepo's NUCLEIC_CHANNEL). HydrangeaMesh keys its
// per-channel LAN port and tailnet node name on it so coexisting channels do not contend.
// Absent (standalone SDK builds, child CI) means the dev channel.
let channelDefine: String = {
    switch (Context.environment["NUCLEIC_CHANNEL"] ?? "dev").lowercased() {
    case "stable", "prod", "release": return "NUCLEIC_STABLE"
    case "rc", "candidate": return "NUCLEIC_RC"
    case "beta": return "NUCLEIC_BETA"
    case "canary": return "NUCLEIC_CANARY"
    default: return "NUCLEIC_DEV"
    }
}()
```

Keep this mapping identical to the root manifest's mapping at `Package.swift:27–35`.

> **Verify during execution (critical).** Prove two things:
>
> 1. SwiftPM evaluates a path dependency's manifest with the same `Context.environment` as the root.
> 2. SwiftPM re-evaluates that manifest when `NUCLEIC_CHANNEL` changes.
>
> To check both, build in the macOS VM with
> `NUCLEIC_CHANNEL=beta swift build -c release --product nucleic-beta`. Then confirm at runtime that
> `LANListener.channelPreferredPort == 43_762`, or that the tailnet node name contains
> `nucleic-beta-`.
>
> If the dependency manifest does not see the variable, or the manifest cache serves a stale result,
> **stop and ask**. The fallback is to make the port and the node-name suffix a
> `HydrangeaNode.Configuration` value that the app supplies. That is purer, but a larger change.
>
> **Outcome (2026-10-09): both hold; no fallback needed.**
>
> - **Setup.** The proof ran in the macOS VM with one scratch path: first
>   `NUCLEIC_CHANNEL=dev swift build --product nucleic-local`, then
>   `NUCLEIC_CHANNEL=beta swift build --product nucleic-beta`. The beta build finished with
>   `Build complete! (205.97 sec)`. It is a debug build, because `.define` applies to every
>   configuration. The proof reads the compiled `HydrangeaMesh` objects and the linked binary.
> - **Dev.** `static HydrangeaMesh.LANListener.channelPreferredPort.getter` compiled to
>   `mov w0, #-0x550c`, which is 43764 (the local port). `TailnetTransport.o` held the literal
>   `-local`, and `manifest.pif` carried 16 × `NUCLEIC_DEV`.
> - **Beta, same scratch path.** The getter compiled to `mov w0, #-0x550e`, which is 43762, in both
>   `LANTransport.o` and the linked `Products/Debug/nucleic-beta`. `TailnetTransport.o` held
>   `-beta`, and `manifest.pif` carried 16 × `NUCLEIC_BETA`.
> - **Conclusion.** The path dependency's manifest sees the root's `Context.environment`, and
>   SwiftPM re-evaluated it when only the variable changed.
> - **Not verified.** `TailnetSupport.isBuiltIn` needs a staged TailscaleKit artifact (§2.3). That
>   check is an owner action with `make app-canary`.

**2. Windows protocol-only leg.** Add an `HYDRANGEA_PROTOCOL_ONLY=1` narrowing that applies only
when the manifest is evaluated on Windows:

- `products` becomes `[.library(name: "HydrangeaProtocol", …)]`.
- `targets` becomes `[protocolTarget, protocolTestsTarget]`.

This mirrors the root's `windowsProtocolOnly`, which is being deleted (§7.2).

**3. TailscaleKit.** No change. The binary target is declared only when
`hydrangea/third_party/TailscaleKit/TailscaleKit.xcframework` exists, and `hydrangea/.gitignore`
already ignores that path. See §2.3.

**4. Dependencies.** Add none. `hydrangea/Package.resolved` must stay valid for the child repo's
`swift test --disable-automatic-resolution`.

**5. `HydrangeaTestSupport` (test-only product, added at the cutover; owner decision 2026-10-09).**
Found during execution: about twenty surviving `NucleicCoreTests` files used fixtures that lived only
in deleted twin test files — `SyncTestSupport.swift`'s in-memory channels, listeners and dialers,
`FakeSyncBridge`, `EventRecorder` and `poll`, plus `meshDispatchTestRoot/Record`. A root test target
cannot import the SDK's test targets, and re-creating the twins was ruled out, so the SDK gained one
library target and product, `HydrangeaTestSupport` (`hydrangea/Sources/HydrangeaTestSupport/`,
depending on Protocol, Core, Mesh and Continuity). `SyncTestSupport.swift` was `git mv`'d into it
and the two dispatch helpers moved out of `MeshDispatchStoreTests.swift`; the only changes are
access levels (`public`, explicit `public init`s, `nonisolated` on `FakeSyncBridge`'s constants) and
plain instead of `@testable` imports, which it never needed. `HydrangeaMeshTests`,
`HydrangeaContinuityTests` and root `NucleicCoreTests` depend on it. **No production target may
depend on it** (both manifests say so), and the purity gate scans it only under `--include-tests`.

*As executed, also:* `hydrangeaMeshTarget` gained `HydrangeaContinuity` (§3.4 `CastTip`), and
`hydrangeaMeshTestsTarget` gained `HydrangeaContinuity` and `HydrangeaTestSupport`.

### 2.3 TailscaleKit and the Linux build

After the cutover, the only `HydrangeaTailnet` in the build is the SDK's. Its manifest looks for
the framework under **`hydrangea/third_party/TailscaleKit/`**. Today the tooling stages it
somewhere else:

- `scripts/build-tailscalekit.sh` stages it under the root's `third_party/TailscaleKit/` (`STAGE`,
  line 29).
- The Makefile's `TAILSCALE_XCFRAMEWORK` points at the same root path.

Left as is, every `canary`, `beta`, `rc`, and `stable` build would silently compile Tailnet out
(`TailnetSupport.isBuiltIn == false`). Make these changes in the same commit:

1. In `scripts/build-tailscalekit.sh`, set `STAGE="$ROOT/hydrangea/third_party/TailscaleKit"`, and
   update the header comment, which names the old path.
2. In the `Makefile`, set
   `TAILSCALE_XCFRAMEWORK := hydrangea/third_party/TailscaleKit/TailscaleKit.xcframework`.
3. Move any already-built artifact instead of rebuilding it:
   `mkdir -p hydrangea/third_party/TailscaleKit && mv third_party/TailscaleKit/TailscaleKit.xcframework hydrangea/third_party/TailscaleKit/`.
4. Leave `scripts/package-app.sh` alone. It finds `TailscaleKit.framework` in `$BIN_DIR`, and a
   dependency package's binary target is staged in that same products directory. *Verify:*
   `make app-canary` prints `embedded TailscaleKit.framework`.
5. Keep the `-rpath @loader_path/../../..` flag on `NucleicCoreTests`. It exists for this framework.

**Linux.** The artifact never exists on Linux, so neither manifest declares the binary target, and
`HydrangeaTailnet` compiles its `#if canImport(TailscaleKit)` fallback, just as `NucleicTailnet`
did.

**Static musl `nucleicd`.** `scripts/build-nucleicd-linux.sh` runs
`swift build --swift-sdk <static> --product nucleicd`. It needs no change: the graph now includes the
SDK targets, and those already build and test on Linux.

### 2.4 Other compile-time defines

`grep -rnE '#(if|elseif).*NUCLEIC_' hydrangea/Sources` finds nothing outside the two
`HydrangeaMesh` files covered in §2.2.

The root's `appDisableIsolationChecks` `unsafeFlags` apply only to `NucleicApp`. The twins never
received them, so moving the code changes nothing there.

---

## 3. The import flip

### 3.1 Counts

Measured on 2026-10-08. Files that this cutover deletes are not counted. The counts are a snapshot:
sibling work was changing the tree while they were taken, so they move by a few files. The
appendices are what to work from.

**`import NucleicProtocol` → `import HydrangeaProtocol`** (including `@testable`): **281** files.
The full list is Appendix A.

| Directory | Files |
| --- | --- |
| NucleicCore | 88 |
| NucleicCoreTests | 71 |
| ios | 57 |
| NucleicApp | 15 |
| NucleicProjection | 11 |
| NucleicLiveViews | 10 |
| NucleicProjectionTests | 10 |
| NucleicAppTests | 6 |
| NucleicLiveViewsTests | 6 |
| NucleicRemoteProjectionTests | 3 |
| NucleicProtocolC, nucleic-smoke, nucleic-punch-harness, NucleicProtocolCTests | 1 each |

**`import NucleicTailnet` → `import HydrangeaTailnet`**: **6** files. The list is Appendix B.

**New SDK-module imports.** Today, code in NucleicCore uses the twin code without any import,
because the twins compile into the same module. After the cutover those files need
`import HydrangeaCore`, `HydrangeaMesh`, `HydrangeaContinuity`, `HydrangeaTransfer`,
`HydrangeaMirror` or `HydrangeaNode`. A heuristic count gives **270** files. The list is Appendix C.

| By module | Files | By directory | Files |
| --- | --- | --- | --- |
| HydrangeaMesh | 238 | NucleicCore | 141 |
| HydrangeaCore | 92 | NucleicCoreTests | 90 |
| HydrangeaNode | 52 | NucleicApp | 29 |
| HydrangeaContinuity | 51 | NucleicAppTests | 7 |
| HydrangeaTransfer | 18 | nucleicd, nucleic-hostd, nucleic-spike | 1 each |
| HydrangeaMirror | 4 | | |

A file can need several modules, so the module column sums to more than 270.

**`import HydrangeaProjectionStore`**: unchanged in all 18 files. The module name stays the same;
it now comes from the SDK product.

**How Appendix C was built.** The script collected every public top-level symbol under
`hydrangea/Sources/<Module>`, dropped names that the app also declares, and matched the rest
against each remaining file's identifiers. This over-counts common words and misses members. Use
it to seed imports, then let the compiler prune and complete them.

### 3.2 Mechanical commands

Run these **after** the §4 deletions, so that no deleted file gets rewritten. Run them from the
repository root. They do not touch `hydrangea/`.

```sh
FILES=$(git ls-files 'Sources/*.swift' 'Tests/*.swift' 'ios/*.swift')

# 1. Module imports (plain, @testable, @_exported, and `import struct NucleicProtocol.X` forms).
perl -pi -e 's/^(\s*(?:@testable\s+|@_exported\s+)?import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?)NucleicProtocol\b/${1}HydrangeaProtocol/' $FILES
perl -pi -e 's/^(\s*(?:@testable\s+|@_exported\s+)?import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?)NucleicTailnet\b/${1}HydrangeaTailnet/' $FILES

# 2. Module-qualified references. Measured code hits: NucleicProtocol.SessionSummary (3),
#    .TranscriptFetchUpdate, .PurposeVerdict, .PromptPurpose, .IntelligenceSliderMath,
#    .IntelligenceLevel, .HeuristicPurposeClassifier (1 each).
perl -pi -e 's/\bNucleicProtocol\.(?=[A-Z])/HydrangeaProtocol./g' $FILES
perl -pi -e 's/\bNucleicTailnet\.(?=[A-Z])/HydrangeaTailnet./g' $FILES

# 3. Step 2 also rewrites comments and string literals. Review and revert non-code hits (git add -p).
git diff -U0 | grep -E '^\+.*Hydrangea(Protocol|Tailnet)\.' | grep -vE '^\+\s*(@testable )?import'

# 4. SDK-module imports for NucleicCore-internal users, seeded from Appendix C.
sed -n '/^<!-- appendix-c-begin -->/,/^<!-- appendix-c-end -->/p' \
  hydrangea/docs/HYDRANGEA_CUTOVER_RUNBOOK.md | grep -P '^\S+\.swift\t' > /tmp/appendix-c.tsv
python3 - <<'PY'
import re, pathlib
for line in open("/tmp/appendix-c.tsv"):
    path, mods = line.rstrip("\n").split("\t")
    p = pathlib.Path(path)
    if not p.exists(): continue
    text = p.read_text()
    have = set(re.findall(r'^\s*(?:@testable\s+)?import\s+(\w+)', text, re.M))
    add = [m for m in mods.split() if m not in have]
    if not add: continue
    lines = text.split("\n")
    last = max(i for i, l in enumerate(lines) if re.match(r'\s*(@testable\s+)?import\s', l))
    lines[last+1:last+1] = [f"import {m}" for m in add]
    p.write_text("\n".join(lines))
PY
```

After step 4, re-sort each touched import block to match the order that file already uses. Do not
commit `/tmp/appendix-c.tsv`.

Some files carry `@testable` imports:

- Step 1 rewrites three files to `@testable import HydrangeaProtocol`:
  `ConversationCompactionTests.swift`, `RemoteSessionRoutingTests.swift`, and
  `WorktreeNecessityTests.swift`.
- Step 1 rewrites `FDFrameChannelTests.swift` to `@testable import HydrangeaTailnet`.
- Tests that used `@testable import NucleicCore` to reach twin internals also need an SDK
  `@testable` import. See §3.5.

Appendix A also covers the five `NucleicRemoteProjection` sources under
`ios/NucleicRemote/NucleicRemote/Views/Transcript/`.

### 3.3 Access-level changes (the largest manual step)

Today the twins compile **into NucleicCore**, so app code can reach their `internal` and `package`
declarations. After the flip, those declarations live in another package:

- `internal` declarations are invisible to the app.
- `package` declarations are invisible as well, because `package` access stops at the package
  boundary.

This holds even though the files are byte-identical. `hydrangea/Sources` has 136 `package`-level
declarations.

**Production references, which cannot use `@testable`.** Each symbol below must become `public` in
the SDK, with the smallest surface that works: make the type public, plus only the members the app
actually calls. For an embedding seam rather than API, `@_spi(Embedding) public` is acceptable. On
the app side that needs `@_spi(Embedding) import <Module>`.

| SDK symbol (module, current access) | App users |
| --- | --- |
| `ConnectionHandler` (Mesh, internal actor) | `AppStore.swift`, `NucleicAppCommandDispatcher.swift` |
| `HydrangeaDurabilityEscrowSeam`, `HydrangeaDurabilityRuntimeFactory`, `HydrangeaNodeCastMigrationPort`, `HydrangeaNodeClientDependencies`, `HydrangeaNodeGenerationStopNotice`, `HydrangeaNodeMigrationHook`, `HydrangeaNodeRevertMigrationPort`, `HydrangeaNodeServerDependencies`, `HydrangeaNodeServerLease`, `HydrangeaNodeTransferTransport` (Node, internal) | `AppStore+HydrangeaNode.swift` |
| `HydrangeaNodeClientLease`, `HydrangeaOwnerDeviceIDProvider`, `HydrangeaPersistencePreparation`, `HydrangeaPersistenceRuntime`, `HydrangeaPersistenceServingControl`, `HydrangeaServerBridgeAdapter` (Node, internal) | `AppStore.swift`, `AppStore+HydrangeaNode.swift` |
| `HydrangeaNodeDurabilityPort`, `HydrangeaPinPlacementEvidence` (Node, internal) | `AppStore.swift`, `AppStore+ProjectConvergence.swift`, `AppStore+ProjectKeySharing.swift` |
| `HydrangeaProjectMutationFence` (actor), `HydrangeaProjectWriterLease`, `HydrangeaProjectWriterBlockers` (Core, `package`) | `AppStore.swift`, `AppStore+ProjectConvergence.swift` |
| `ClosureHydrangeaTransferMirrorSource`, `HydrangeaExclusiveSessionLease`, `HydrangeaTransferClaimProjection`, `HydrangeaTransferMirrorSource` (Transfer, `package`) | `AppStore.swift` |
| `TransferHash` (Transfer, internal) | `LiveViews/FilesViewProducer.swift` |
| `HydrangeaStreamingInstrumentation` (Core, internal; declared in `HydrangeaPayload.swift`) | `Git/GitRunner.swift` (the app's own GitRunner) |
| `GeneratedOutputGuard` (Core, internal; declared in `HydrangeaSnapshotter.swift`) | `Git/WorktreeManager.swift` |
| `lockLog` (Core, internal `let`) | `AppStore.swift`. Prefer an app-local logger over exporting it. |
| `logCastError` (Continuity, internal func) | `AppStore.swift`. Same advice: prefer an app-local helper. |

That table lists **top-level** names only. **Members are not enumerated**: methods, initializers,
stored properties, and `package` or `internal` extension members. They show up as
`'x' is inaccessible due to 'internal' protection level`. Rebuild and fix until no such errors
remain:

```sh
swift build --scratch-path "$WT/.build-cutover-root" 2>&1 \
  | grep -E "inaccessible due to '(internal|package|private|fileprivate)'" | sort -u
```

Fix each hit by raising the SDK declaration to `public` (or `@_spi(Embedding) public`). **Never copy
SDK code into the app to get around an access error.**

**Swift 6 `Sendable` trap.** Swift infers `Sendable` for non-public structs and enums, but **not**
for `public` ones seen from another module. So every type you promote that crosses an actor
boundary in app code must declare `Sendable` explicitly. Mark a class `@unchecked Sendable` only if
it already was. Expect a second wave of errors after the access wave:
`type 'X' does not conform to the 'Sendable' protocol`.

**Initializers.** Swift never makes a memberwise initializer `public`. Any SDK struct the app
constructs needs an explicit `public init`.

*As executed (2026-10-09):* three compiler waves on Linux (with the two pre-existing Linux
NucleicCore blockers neutralized locally), then Darwin. Beyond the table above, the app also needed:
the node's stored seams as `public nonisolated let` (`durabilityRuntimeBox`, `persistenceCoordinator`,
`serverDependencies`, `transferClaimAuthority`, `projectMutationFence`; across modules an actor's `let`
needs `nonisolated` for synchronous access) and `public internal(set) var configuration`; the
server-dependency factories it passes (`HydrangeaNodeIdentityLoader`, `HydrangeaPairedStoreFactory`,
`HydrangeaListenerFactory`, `HydrangeaTailnetFactory`, `HydrangeaRelayFactory`, `HydrangeaHostFactory`,
`HydrangeaNodeClock`, each with only its `.live`/`.continuous` constructor public) and an explicit
`public init` on `HydrangeaNodeServerDependencies`; the whole `HydrangeaDurabilityRuntime` protocol
(its `HydrangeaService` witnesses and default implementations followed); `HydrangeaService`'s
`rearmStartupLatch` and `projectKeyInventory`; `Data(base64URLNoPad:)`/`base64URLNoPadEncoded`;
`HydrangeaAcquisitionJournalPhase.ladderRank`; and an init on `HydrangeaResuscitationLedger.Changes`.
`HydrangeaNodeTransferTransport`'s two `HydrangeaTransferTransport` witnesses became `package`
(the protocol stays package). `lockLog` and `logCastError` became app-local helpers in
`AppStore.swift`. `ConnectionHandler` and `HydrangeaServerBridgeAdapter` stayed internal: their only
production mentions are comments. No `` was needed; no `Sendable` wave appeared.

**SDK-internal names the app also declares (no action).** In each of these cases the app keeps its
own declaration and cannot see the SDK's:

- `NucleicPaths`, a Mesh shim. The app keeps `Sources/NucleicCore/NucleicPaths.swift`.
- `ConflictDetector`, a Core shim. The app keeps `Sources/NucleicCore/Conflict.swift`.
- `KeychainOwnedAccess` and `LinuxSecretStore`. The app copies are kept under §4.3.
- File-private helpers that only share a name, such as `CStringVector` and `ProcessBox`.

`ResumeOnce` (Tailnet, internal) also matched `Claude/MCPApprovalServer.swift` and
`NucleicMDM/NucleicMDMServer.swift`.

> **Verify during execution:** both of those files should declare their own `ResumeOnce`. If either
> does not, give that file a local copy. Do not export Tailnet's.
>
> **Outcome (2026-10-09):** both declare their own `private final class ResumeOnce`
> (`MCPApprovalServer.swift:6123`, `NucleicMDMServer.swift:478`). No action; Tailnet's stays internal.

### 3.4 Type-name collisions and module/type name clashes

#### SDK types declared publicly in two SDK modules

The app imports both modules in each pair, so an unqualified use of these names is ambiguous. Fix
them in `hydrangea/`, *after* §4 deletes the twins, so the convergence checker is not involved.

| Name | Declared in | Fix (SDK side) |
| --- | --- | --- |
| `SecretFile`, `SecretFileError` | `HydrangeaCore/Support/SecretFile.swift`, `HydrangeaMesh/Support/SecretFile.swift` | Delete the Mesh copy. Mesh already depends on Core, so it uses Core's. |
| `Logger` (non-Darwin only) | `HydrangeaCore/Support/PortableLogging.swift`, `HydrangeaMesh/Support/PortableLogging.swift` | Delete the Mesh copy. The clash appears only on Linux and Windows. On Darwin both files compile to nothing (`#if !canImport(os)`). |
| `FilePermissions` (internal in both, so no clash) | Core and Mesh `Support/FilePermissions.swift` | Optional: make Core's `package` and delete Mesh's. |
| `SessionTransferError` | `HydrangeaTransfer/SessionTransferCoordinator.swift:4`, plus an extraction shim at `HydrangeaMesh/Support/SyncHostBridgeTypes.swift:33` | Delete the Mesh shim and use `HydrangeaTransfer`'s. Mesh already depends on Transfer. |
| `CastTip` | `HydrangeaContinuity/CastPersistence.swift:24` (Codable), and a shim at `HydrangeaMesh/Support/SyncHostBridgeTypes.swift:9` (not Codable) | See below. |
| `WireSessionSummary` (typealias) | `HydrangeaContinuity/WireSessionSummary.swift:4`, `HydrangeaMesh/SyncHostBridge.swift:700` | Both alias `HydrangeaProtocol.SessionSummary`. *Verify:* if Swift still reports "ambiguous for type lookup", keep one. Continuity's is the natural one once Mesh depends on Continuity. |

**`CastTip` is two different types today.** The monorepo has only one `CastTip`, and AppStore passes
it straight from cast persistence into the `SyncHostBridge` conformance. After the flip, that code
stops type-checking. Recommended fix:

1. Add `"HydrangeaContinuity"` to `hydrangeaMeshTarget`'s dependencies. Continuity depends only on
   Protocol, so this creates no cycle.
2. Delete the Mesh shim.

*Verify* that the two declarations match field for field before you unify them. If they differ,
stop and ask.

*Outcome (2026-10-09):* identical fields (`originHostID`, `channel`, `mode`, `tipSeq`, `floorSeq`) and
initializer; the only difference was the Mesh shim lacking `Codable`, which unifying onto
Continuity's type only adds. Executed as recommended: `HydrangeaContinuity` added to
`hydrangeaMeshTarget`, `Support/SyncHostBridgeTypes.swift` (the `CastTip` and `SessionTransferError`
shims) deleted, and `SyncHostBridge.swift` imports Continuity and Transfer. The Mesh
`SecretFile`/`PortableLogging`/`FilePermissions` copies and the `NucleicProtocolNamespace` shim went
too (`SyncHostBridge` names `HydrangeaProtocol.SessionSummary` directly). `WireSessionSummary` was
never ambiguous — files importing both Mesh and Continuity already compiled — so both aliases stay.

#### App types that shadow SDK public types

Inside NucleicCore, the local declaration wins. In NucleicApp, and in test targets that import both
NucleicCore and the SDK module, the name is ambiguous. **At SDK API boundaries the two are also
different types.**

**`GitRunner`, `GitError`, `GitCommandResult`, `GitStreamingInputSink`** — the most dangerous case.

- The app declares them in `Sources/NucleicCore/Git/GitRunner.swift` (public).
- The SDK declares them in `HydrangeaCore/Support/GitRunner.swift` (public). This is a
  deliberately divergent shim.
- **Calls that pass the app's runner into the SDK stop compiling.** `TransferRepository.init(git:)`
  (`HydrangeaTransfer/TransferRepository.swift:96`) and the `init(git:)` at
  `HydrangeaCore/HydrangeaService.swift:4022` now require **`HydrangeaCore.GitRunner`**.
- **Error handling breaks silently.** A `catch let e as GitError` around an SDK call **still
  compiles but never matches**, because the SDK throws `HydrangeaCore.GitError`.
- Audit every site with `grep -rnE '(as\??|is) GitError|catch .*GitError' Sources Tests`.
- *As executed (2026-10-09):* no app code constructs `TransferRepository` or `HydrangeaService`
  (the node's `.live` factories build both with SDK runners). The one boundary call was
  `WorktreeManager`'s `GeneratedOutputGuard.stageAll`, which now gets
  `HydrangeaCore.GitRunner(executable: git.executable)` (it only lists and stages). The only
  `as? GitError` (`AppStore.gitRemoteErrorMessage`) classifies the app runner's own errors, so it is
  correct; the `catch GitError` sites in `GitRunnerTimeoutTests`/`SpawnArgumentLimitTests` test the app
  runner. Two real divergences of the shim were closed (owner decision): the app's runner now spawns
  on `HydrangeaCore.GitRunner.spawnQueue`, so the pipe-create → fork/exec serialization stays
  process-wide, and `AppStore.init` installs `GitRunner.searchEnvironmentAugmenter =
  LoginShellPATH.augment` so SDK git resolves the same binary as the app's on a GUI launch.
  Credential splicing is not a divergence for SDK verbs: snapshot `commit-tree` passes
  `-c commit.gpgsign=false` (which the app's policy also leaves alone), and the only transport verb is
  a local-bundle `fetch`.

**`TransferGitProbe`, `RepoTransferShape`.**

- The app declares them in `Sources/NucleicCore/Transfer/TransferGit.swift` (public and app-only;
  non-transfer callers need it).
- The SDK declares them in `HydrangeaCore/Support/TransferGit.swift` (a public shim).
- The hazard is the same ambiguity outside NucleicCore. Qualify the few NucleicApp and test uses as
  `NucleicCore.X`.

**`SessionSummary`.**

- The app declares it in `Sources/NucleicCore/AppStore.swift:255`. This is the app's row model.
- The SDK's `HydrangeaProtocol.SessionSummary` is the wire DTO.
- This collision already exists, and `WireSessionSummary` handles it today. Check that no NucleicApp
  file that newly imports `HydrangeaProtocol` relied on `SessionSummary` meaning the app type.

**`IntelligenceLevel`, `PromptPurpose`, `IntelligenceSliderMath`, `HeuristicPurposeClassifier`,
`PurposeVerdict`.**

- The app declares them in `Sources/NucleicCore/IntelligenceVocabulary.swift` as **public
  typealiases** to the protocol types.
- §3.2 step 2 rewrites the aliases to point at `HydrangeaProtocol.X`. An alias and its target are
  the same type, so this should be fine.
- *Verify:* no ambiguity error appears. If one does, delete the aliases and import
  `HydrangeaProtocol` wherever it is needed.
- *Outcome (2026-10-09):* no ambiguity on Linux or Darwin; the aliases stay.

#### Module and type with the same name

The `HydrangeaNode` module contains `public actor HydrangeaNode`. The `HydrangeaProjectionStore`
module contains `public actor HydrangeaProjectionStore`. In any file that imports either module,
`HydrangeaNode.Foo` resolves to the **actor's** nested `Foo`, never to a module-level `Foo`. So never
module-qualify symbols from these two modules. To disambiguate, use one of these instead:

- `import struct HydrangeaNode.Foo`. Import declarations look up modules, so this works.
- A typealias declared in a file that imports only that one module.

The convergence README already records this trap.

#### The `NucleicProtocol` namespace shim

`HydrangeaMesh/Support/NucleicProtocolNamespace.swift` declares
`public enum NucleicProtocol { public typealias SessionSummary = … }`. An app file that still wrote
`NucleicProtocol.SessionSummary` would silently resolve through this shim. §3.2 step 2 rewrites all
such uses. Afterwards, confirm that `grep -rn 'NucleicProtocol\.' Sources Tests ios --include=*.swift`
returns comments only.

### 3.5 `@testable import` in tests

Tests that reached twin internals through `@testable import NucleicCore` now also need
`@testable import HydrangeaNode`, or the matching Mesh, Core, or Transfer module. These are the
measured users of now-foreign internal symbols in `Tests/NucleicCoreTests`:

| Test files | Symbols they use |
| --- | --- |
| `HydrangeaNodeLifecycleTestSupport.swift`, `MacToMacPairingEndToEndTests.swift`, `UnifiedProjectionEndToEndTests.swift` | Node internals: `HydrangeaHostFactory`, `HydrangeaLANDiscoveryFactory`, `HydrangeaLANDiscoveryRuntime`, `HydrangeaLANListenerCandidate`, `HydrangeaListenerFactory`, `HydrangeaNodeClock`, `HydrangeaNodeIdentityLoader`, `HydrangeaPairedStoreFactory`, `HydrangeaPathMonitorFactory`, `HydrangeaPathMonitorRuntime`, `HydrangeaPeerClientRuntime`, `HydrangeaPeerRuntimeFactory` |
| `AppStoreMeshDispatchOfferTests.swift`, `CredentialMeshTests.swift`, `HydrangeaMaterializationMacVerticalSliceTests.swift`, `HydrangeaProvisionRedrainTests.swift`, `AppStoreProjectMaterializationTests.swift` | `HydrangeaDurabilityRuntime`, `HydrangeaDurabilityRuntimeBox`, `HydrangeaDurabilityRuntimeFactory`, `HydrangeaDurabilityEscrowSeam`, `HydrangeaOwnerDeviceIDProvider` |
| `GRDBMetadataStoreTests.swift`, `HydrangeaPersistenceGRDBRoundTripTests.swift` | `HydrangeaPersistencePreparation`, `HydrangeaPersistenceRuntime`, `HydrangeaPersistenceServingControl` |
| `AppStoreHydrangeaPersistenceTests.swift` | `package`-level: `HydrangeaProjectReaderLease`, `HydrangeaTransferClaimAuthority` |
| `AppStoreHydrangeaNodeLifecycleTests.swift` | `HydrangeaNodeTransferMirrorSource` (`package`), `ConnectionHandler` |
| `ShellLiveViewTests.swift` | `HydrangeaLiveViewProducerAdapter` |
| `PushRelayTests.swift` | `RelayHostCredential` |
| `HydrangeaSecretStoreIntegrationTests.swift` | `KeychainSecretStore` |
| `FilesLiveViewTests.swift` | `TransferHash` |

> **Verify during execution**, on the first macOS test build:
>
> 1. SwiftPM compiles **dependency-package** targets with `-enable-testing` in debug, so
>    `@testable import HydrangeaNode` works from root test targets. `--enable-testable-imports` is
>    on by default, but confirm it.
> 2. `@testable` exposes `package` declarations across package boundaries.
>
> If either fails, promote the affected symbol to `@_spi(Testing) public` and import it with
> `@_spi(Testing) import`. This is a fallback, not the default.
>
> **Outcome (2026-10-09, Xcode 27 / Swift 6.4, SwiftBuild):** both hold. The SDK targets build with
> `ENABLE_TESTABILITY = YES` in debug, test files reach node internals (`HydrangeaPeerClientRuntime`,
> `HydrangeaServerBridgeAdapter`, …) through `@testable import HydrangeaNode`, and
> `AppStoreHydrangeaNodeLifecycleTests` uses the still-`package` `HydrangeaNodeTransferMirrorSource`
> the same way. No `@_spi(Testing)` was needed. About twenty test files gained `@testable` SDK
> imports; app helpers that shadow SDK internals (`NucleicPaths`, `ConflictDetector`, …) cause no
> ambiguity in them. Four tests that meant the app's `GitRunner` while also importing HydrangeaCore
> now say `NucleicCore.GitRunner` (`WorktreeManagerTests` uses a scoped
> `import enum HydrangeaCore.HydrangeaGitWorktreeStateProbe` instead). One real regression surfaced
> here: `HydrangeaPersistenceGRDBRoundTripTests` located its marker fixtures under the deleted
> `Tests/NucleicHydrangeaTests/Node/Fixtures/Persistence`; it now reads the byte-identical canonical
> copy in `hydrangea/Tests/HydrangeaNodeTests/Fixtures/Persistence`.

### 3.6 Darwin-only regions only a macOS compile catches

A Linux build cannot see these:

- **Darwin-only targets.** `NucleicCoreTests`, `NucleicAppTests`, and `NucleicApp`.
- **Gated regions in app files.** 46 of the Appendix C files contain
  `#if canImport(Security|Network|Darwin|os|CryptoKit|Containerization|Virtualization)` or
  `#if os(macOS)` regions. Appendix D lists them.
- **Gated regions in the SDK.**
  - Mesh: `LANTransport`, `LANBrowser`, `MeshPathMonitor`, `WideAreaDiscovery`, `PeerDialer`,
    `Support/SecretStore`, `Support/KeychainOwnedAccess`, `Support/LinuxSecretStore`.
  - Node: `HydrangeaClientRuntime`, `HydrangeaTransportManager`, `HydrangeaDurabilityRuntime`.
  - Core: `HydrangeaCrypto`, which holds the Security adapter for
    `HydrangeaProjectKeyServiceMigration`.

SDK_DESIGN §7.4 records two past breaks of exactly this kind: the non-`@Sendable` escrow-seam
closure that broke the macOS build under `canImport(Security)`, and the `578d54295` class of Mac
break that Linux cannot see. **The macOS VM build in §8.2 is mandatory. "Linux green" is not done.**

### 3.7 Other behavior-level hazards

- **No module-name-sensitive runtime code.** `hydrangea/Sources` has no `Bundle.module`,
  `NSClassFromString`, `@objc(` names, `String(reflecting:)`, or `NSKeyedArchiver`. So moving code
  between modules changes no persisted bytes:
  - Codable JSON keys never include module names.
  - Keychain service and account strings, UserDefaults keys, and file paths are literals, and they
    move byte-for-byte.
- **Retroactive conformances.** An app extension that conforms an SDK type to a protocol from a
  third module (for example SwiftUI's `Identifiable`, or `Hashable`) now triggers the warning
  `extension declares a conformance of imported type…`. It stays a warning, because the project does
  not use warnings-as-errors. Add `@retroactive` where the conformance is intended.
- **Cross-module calls.** Calls that used to stay inside one module now cross module boundaries.
  SwiftPM's default cross-module optimization covers most of the cost. During the drill (§8.4), watch
  the CBOR, projection, and diff hot paths. This is an observation, not a gate.

---

## 4. Deletions

### 4.1 How the deletion list is derived

The deletion list starts from `tools/hydrangea-convergence/check.py`. It takes the monorepo-side
path of every file in `TREE_MAPPINGS` and every row in `EXPLICIT_FILE_MAPPINGS`. Two kinds of path
are then removed from it:

- pairs that stay twinned (§6.2);
- app-retained helpers (§4.3).

Regenerate the list after pre-flight has reconciled the manifest, but **before** you edit
`check.py`. Save the script below as `/tmp/cutover-deletions.py`:

```python
import importlib.util, sys
spec = importlib.util.spec_from_file_location("chk", "tools/hydrangea-convergence/check.py")
m = importlib.util.module_from_spec(spec); sys.modules["chk"] = m; spec.loader.exec_module(m)
keep_groups = {"projection sources", "projection tests"}          # §6.2: stay twinned
keep_files = {                                                     # §4.3: app-retained
    "Sources/NucleicCore/KeychainOwnedAccess.swift",
    "Sources/NucleicCore/LinuxSecretStore.swift",
    "Sources/NucleicCore/Windows/FilePermissions.swift",
    "Sources/NucleicCore/Windows/WindowsFileIO.swift",
    "Tests/NucleicCoreTests/GitRunnerTimeoutTests.swift",
}
out = set()
for g in m.TREE_MAPPINGS:
    if g.label in keep_groups: continue
    out |= {f"{g.monorepo_root}/{f}" for f in g.files}
for _label, _h, mono, _r in m.EXPLICIT_FILE_MAPPINGS:
    out.add(mono)
print("\n".join(sorted(out - keep_files)))
```

**Expected output.** Appendix E records the list as last generated. Diff your output against it.
Every difference must trace to a manifest change you can name. Two kinds are known:

- Pre-flight newly maps files such as `JSONValueDecoder.swift` and `HydrangeaChunkerTests.swift`.
- Sibling work adds twins. One example is the F5 drill harness's `Node/Drills` and
  `NucleicProtocol/Drills` files, which appeared while this runbook was being written.

### 4.2 Commands

```sh
mkdir -p Sources/NucleicCore/PRReview

# The app-only protocol files move first, into NucleicCore (§2.1, owner decision 2026-10-09).
git mv Sources/NucleicProtocol/PullRequestHandoff.swift Sources/NucleicCore/PRReview/PullRequestHandoff.swift
git mv Sources/NucleicProtocol/PullRequestReview.swift  Sources/NucleicCore/PRReview/PullRequestReview.swift
git mv Tests/NucleicProtocolTests/PullRequestHandoffTests.swift Tests/NucleicCoreTests/PullRequestHandoffTests.swift
git mv Tests/NucleicProtocolTests/PullRequestReviewTests.swift  Tests/NucleicCoreTests/PullRequestReviewTests.swift

# Guard: every file left in the two protocol directories must be a mapped twin. This prints nothing
# when that holds. Any path it prints is unmapped app code that pre-flight must classify first.
comm -23 <(git ls-files Sources/NucleicProtocol Tests/NucleicProtocolTests | sort) \
         <(python3 /tmp/cutover-deletions.py | sort)

# Remove exactly the generated list. The prefix filter stops a list generated from the wrong tree.
python3 /tmp/cutover-deletions.py \
  | grep -E '^(Sources/(NucleicProtocol|NucleicTailnet|HydrangeaProjectionStore|NucleicCore)/|Tests/(NucleicProtocolTests|NucleicHydrangeaTests|HydrangeaProjectionStoreTests|NucleicCoreTests)/)' \
  | xargs git rm

# Leftovers in the fully retired test directories that the manifest does not map, such as
# HydrangeaExpectations.swift (if still unmapped) and any non-Swift residue.
git rm -r --ignore-unmatch Tests/NucleicHydrangeaTests Tests/HydrangeaProjectionStoreTests
```

After this step:

- These directories no longer exist:
  - `Sources/NucleicProtocol`, `Sources/NucleicTailnet`, `Sources/HydrangeaProjectionStore`
  - `Sources/NucleicCore/{Cast,Node,Hydrangea,Mirror}`
  - `Tests/NucleicProtocolTests`, `Tests/NucleicHydrangeaTests`, `Tests/HydrangeaProjectionStoreTests`
- `Sources/NucleicCore/Sync/` holds only `CredentialProvider.swift`, `DiscoveryDomainSetting.swift`,
  `RemoteIntelligence.swift`, `RunnerCredentialVault.swift` and `RunnerPoolClient.swift`.
  `CredentialLineage.swift` is also there if pre-flight classified it as app-only.
- `Sources/NucleicCore/Transfer/` holds only `TransferGit.swift`.

### 4.3 Files that must NOT be deleted

**App-only by documented exclusion.** These are already outside the convergence gate:

- `Sources/NucleicCore/Sync/{CredentialProvider,RemoteIntelligence,RunnerCredentialVault,RunnerPoolClient,DiscoveryDomainSetting}.swift`.
  These are the §8.2 carve-out plus the `UserDefaults` facade.
- `Sources/NucleicCore/Transfer/TransferGit.swift`. It has non-transfer callers, and the mapping
  lists it in `monorepo_ignored`.
- `PullRequest{Handoff,Review}.swift` and their tests. These **move** (§2.1), into
  `Sources/NucleicCore/PRReview/` and `Tests/NucleicCoreTests/`, rather than being deleted.
- `ios/NucleicRemote/NucleicRemote/Views/Transcript/**` and `Tests/NucleicRemoteProjectionTests/**`.
  The projection twins survive until Phase 12 (§8.3 step 1).
- `Sources/NucleicCore/IncrementalTranscriptProjection.swift` and
  `Sources/NucleicCore/TranscriptProjection.swift`. These are the Mac's own projection, not twins.
- `Tests/NucleicCoreTests/MacToMacPairingEndToEndTests.swift`. Its divergence is deliberate.

**App-retained helpers.** These are explicit twins today. The SDK copy is `internal`, and the app
needs them:

| File | Why the app keeps it |
| --- | --- |
| `Sources/NucleicCore/KeychainOwnedAccess.swift` | Used by `Git/GitHubCredentials.swift` and `NucleicPaths.swift`. |
| `Sources/NucleicCore/LinuxSecretStore.swift` | Used by `ControlAuth.swift` and `Windows/WindowsSupport.swift`. |
| `Sources/NucleicCore/Windows/FilePermissions.swift`, `Sources/NucleicCore/Windows/WindowsFileIO.swift` | Compiled only on Windows (the `Windows/` exclude), where `nucleic-hostd` uses them. |
| `Tests/NucleicCoreTests/GitRunnerTimeoutTests.swift` | Its twin tests the SDK's divergent GitRunner *shim*. This copy is the only timeout coverage of the app's own `Git/GitRunner.swift`, which stays. |

**Root fixtures.** Keep `fixtures/protocol-abi/`. The SDK copy at `hydrangea/fixtures/protocol-abi/`
becomes canonical, and the root copy becomes a byte-identical twin that the reduced checker
enforces (§6.2). The root copy has to stay because three things depend on its path:

- `Tests/NucleicProtocolCTests/NucleicProtocolCTests.swift:36–42` resolves `fixtures/protocol-abi`
  from the repo root.
- The Windows C# suites find the repo root by searching for it (`windows/NucleicApp.Tests/Fakes.cs:116`,
  `ProtocolInteropTests.cs:11`).
- `docs/WINDOWS_PORT.md` documents it.

The root copy is deleted at Phase 13, when `HydrangeaProtocolC` moves.

---

## 5. Kill switches

### 5.1 Mechanism (follows existing precedent)

This follows two existing patterns.

- **Runtime switch: `DirectPathSetting`**
  (`hydrangea/Sources/HydrangeaProtocol/Sync/Direct/DirectUpgrade.swift:11–33`). It reads an
  environment variable first, then `UserDefaults`. The values `off`, `0`, `false` and `no` turn it
  off. Anything else, including no value, leaves it on. `SyncTransportSetting` uses the same
  precedence.
- **Launch snapshot: `HydrangeaGarbageCollectionActivation.shippingMode`.** It is read once and stays
  fixed for the life of the process.

Add one file, `hydrangea/Sources/HydrangeaProtocol/Sync/HydrangeaCutoverSwitch.swift`. It lives in
the lowest layer, so every SDK module can read it.

**As executed (2026-10-09, split cutover — owner decision: every switch ships OFF).** This runbook's
draft had each switch default *on*, with off-words as the only setting. The structural cutover
instead ships all four dark, so with no setting every activation keeps its pre-cutover behavior byte
for byte, and turning one on later is a defaults change. The file declares:

- `enum HydrangeaCutoverSwitch: String, CaseIterable, Sendable` with the cases `v2Emit`,
  `keychainDualWrite`, `refDualWrite` and `scratchIndexName`; `envKey`
  (`NUCLEIC_HYDRANGEA_{V2_EMIT,KEYCHAIN_DUAL_WRITE,REF_DUAL_WRITE,SCRATCH_INDEX}`) and `defaultsKey`
  (`nucleic.hydrangea.<case>`).
- `defaultEnabled` — the compiled default: **`false` for all four as first shipped; `true` for all
  four since 2026-10-10**, when the fleet gate was confirmed. The flip was a change to this property
  alone.
- `explicitSetting(environment:defaults:) -> Bool?` — tri-state, environment first, then
  `UserDefaults` (`DirectPathSetting`'s precedence). `on`, `1`, `true` and `yes` (any case) mean on;
  `off`, `0`, `false` and `no` mean off; anything else, including no value, is `nil` (no setting). A
  `-bool` default reads back as `1`/`0` and counts.
- `isEnabled(...)` = `explicitSetting ?? defaultEnabled`.
- `isForcedOff(...)` = `explicitSetting == false` — the kill switch proper. It is the host-side
  v2 refusal trigger: only an explicit off-word refuses a v2 offer.
- `enum HydrangeaCutoverActivation` — the launch snapshot (lazy `static let`s, read once per
  process): `v2Emit`, `v2Refused` (= `v2Emit.isForcedOff()`), `keychainDualWrite`, `refDualWrite`
  and `scratchIndexName`.

Since the 2026-10-10 flip an off-word, e.g. `defaults write <bundle id> nucleic.hydrangea.v2Emit
off` (or the env var), is that device's kill switch; an on-word is a no-op.

The `NUCLEIC_` and `nucleic.` prefixes match the existing `NUCLEIC_DIRECT` and
`nucleic.sync.direct` in the same SDK. They are not in the §10.9 purity stem list.

> **Verify during execution:** the owner may prefer a `HYDRANGEA_` prefix for switches the SDK
> owns. Ask the supervisor once, and apply the answer to all four switches.
>
> **Outcome (2026-10-09):** the cutover task specified the `NUCLEIC_HYDRANGEA_*` /
> `nucleic.hydrangea.*` names, so they are kept. The purity gate's production counts are unchanged
> (`NUCLEIC_`/`nucleic.` are not stems).

### 5.2 The switches

All four switches default to **on** since 2026-10-10 (§5.1). They shipped off in the split
cutover and were flipped once the owner confirmed the fleet gate from the Mesh Viewer on the canary
channel: *Decode gate pass 2/2 (both paired devices, including the iPhone, attest they decode wire
v2), crypto floor pass 1/1, retained restore roots pass 1/1, unknown channel 0.* An explicit
off-word is now each device's kill switch. To change one on a device, set its environment variable
or `UserDefaults` key and relaunch:

- **Mac:** `defaults write <app bundle id> <defaults key> off` (or `on`, now a no-op)
- **Runner:** set `<env var>=off` (or `on`) in the `nucleicd` environment

The rest of this section describes each activation and its kill switch. With the shipped defaults
"on" below is the default state, and the v2 host-side refusal happens only for an explicit
off-word (`v2Refused`).

**Negotiated v2 discriminator emit** (§7.2, §7.4 step 3)

- **Flag:** env `NUCLEIC_HYDRANGEA_V2_EMIT`; defaults key `nucleic.hydrangea.v2Emit`.
- **Dialer side.** In `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientLifecycle.swift:182`,
  pass `outboundProtocolVersion: HydrangeaCutoverActivation.v2Emit ? SyncProtocol.version : SyncProtocol.legacyVersion`
  to `PeerClient.Config`. §7.2 calls this "step 3's sole knob".
- **Host side.** In `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift:226`, throw
  `WireError(code: .protocolVersion, …)` before the Noise session when
  `!HydrangeaCutoverActivation.v2Emit && preamble.protocolVersion > SyncProtocol.legacyVersion`.
  A v2 dialer then takes the stage-based redial (`SyncClient.shouldRetryAtLegacyVersion()`,
  `PeerClient`) and reconnects at v1. `PeerClientTests` already covers that path ("a host that
  admits only v1").
- **Do not touch `SyncProtocol.defaultOutboundVersion`.** Leave it at `legacyVersion`. These read
  it, and none of them is part of Phase 8:
  - the Bonjour TXT `v` record (`LANTransport.swift:64`)
  - the `HandshakePreamble`, `SecureChannel` and `SyncClient` defaults
  - pairing payloads
  - the iPhone and `nucleic-smoke`
- **When off:** turning it off on **either** end makes that connection negotiate v1.
- **As executed (2026-10-09).** Dialer: `HydrangeaClientLifecycle.swift:193` passes
  `HydrangeaCutoverActivation.v2Emit ? SyncProtocol.version : SyncProtocol.defaultOutboundVersion`
  (the pre-cutover value when off, not a new literal). Host: `SyncHost.init` takes
  `refusesV2Offers: Bool? = nil` (nil ⇒ `HydrangeaCutoverActivation.v2Refused`,
  `SyncHost.swift:145`) and hands it to each `ConnectionHandler`, which throws
  `WireError(code: .protocolVersion, …)` before the Noise session (`ConnectionHandler.swift:236`)
  only for an explicit off-word, so an unset host still accepts v2 as before.
  `HydrangeaCutoverHostSwitchTests` (switch-down host refuses v2 and still admits v1; switch-up host
  accepts v2) and `PeerClientTests.aV2DialerLandsOnV1AgainstASwitchDownHost` cover it.

**Keychain project-key dual-write** (`nucleic.carbon.projectKey` → `nucleic.hydrangea.projectKey`)

- **Flag:** env `NUCLEIC_HYDRANGEA_KEYCHAIN_DUAL_WRITE`; defaults key
  `nucleic.hydrangea.keychainDualWrite`.
- **Wiring.** At `HydrangeaCrypto.swift:271`, write
  `public static let newServiceActivated = HydrangeaCutoverActivation.keychainDualWrite`. The
  consumers already read that static: `HydrangeaCrypto.swift:559`, `:586` and `:623`, and
  `HydrangeaDurabilityRuntime.swift:62`.
- **When off:** reads and writes use the legacy service only. Items already in the current service
  stay in the Keychain, unused.

**Git snapshot-ref dual maintenance** (`refs/nucleic/carbon/…` plus `refs/nucleic/hydrangea/…`)

- **Flag:** env `NUCLEIC_HYDRANGEA_REF_DUAL_WRITE`; defaults key `nucleic.hydrangea.refDualWrite`.
- **Wiring.** At `HydrangeaSnapshotter.swift:6`, write
  `public static let dualMaintenanceActivated = HydrangeaCutoverActivation.refDualWrite`. The
  default argument at `:181` reads it.
- **When off:** only the carbon refs are maintained.
  - Hydrangea-spelled refs may remain as inert GC anchors. They reconverge on the next activated
    touch.
  - The resolver stays **legacy-authoritative**, so a stale hydrangea ref cannot resurrect a
    snapshot.

**New scratch index name** (`nucleic-carbon-index` → `nucleic-hydrangea-index`)

- **Flag:** env `NUCLEIC_HYDRANGEA_SCRATCH_INDEX`; defaults key `nucleic.hydrangea.scratchIndexName`.
- **Wiring.** At `HydrangeaSnapshotter.swift:11`, write
  `public static let newNameActivated = HydrangeaCutoverActivation.scratchIndexName`. The default
  argument at `:182` reads it.
- **When off:** the carbon name is used again. The other index file is ephemeral scratch and gets
  cleaned up.

**Already active: no new switch.** These shipped in Phase 7 and in the pre-cutover slices. Leave
them as they are.

- §6's selector-less node/legacy data dual-writes, and legacy-authoritative recovery.
- Capability keys dual-advertised to v2 peers (`canServeHydrangea` and the rest) and origin keys
  triple-emitted. Both are bound to the negotiated dialect, so the v2-emit switch already governs
  them.
- Decode-both. It is unconditional and permanent.
- The GC mode `HydrangeaGarbageCollectionActivation.shippingMode = .orphanOnly`. It is unrelated to
  Phase 8.

**Must stay OFF, as compile-time constants.** Both of these belong to Phase 9 (§7.4 step 5, §9
row 9). Do **not** convert either one into a runtime switch in this cutover.

- **`HydrangeaCryptoFloor.raised = false`** (`HydrangeaCrypto.swift:255`).
  - Raising it is irreversible in effect (§7.1.1).
  - It requires every paired device to advertise `canOpenSealedV2`, *and* a deliberate owner
    action.
  - As a runtime switch, one stray `defaults write` could orphan shards for v1 peers.
- **`HydrangeaStoreLocation.newInstallPathActivated = false`** (`HydrangeaStoreLocation.swift:52`).
  - This is Phase 9 work.
  - While it is off, every install keeps `carbon/`.

### 5.3 Tests that pin the dormant values (must change)

**Replace the `== false` assertions.** These tests assert that the three local statics are `false`:

- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaCryptoTests.swift:243`
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaSnapshotRestoreTests.swift:265–267`

Replace them with tests of the resolver itself:

- `isEnabled(environment: [:], defaults: <empty suite>) == true`
- each off-word in the environment → `false`
- each off-word in the defaults suite → `false`
- the environment wins over defaults

Keep the existing behavior tests that use **explicit activation overrides**. They prove both modes
without depending on process state.

**Add host-refusal tests** for the v2 host side (§5.2):

- With the switch down, a v2 offer is refused.
- With the switch up, a v2 offer is accepted.
- A v2-dialing `PeerClient` lands on v1 against a switch-down host.

**No change needed** in `PairingPayloadTransportTests.swift:51` or in the `SyncHostTests`,
`PeerClientTests` and `DirectStartChatSyncTests` helpers. They read `defaultOutboundVersion`, which
stays as it is.

*As executed (2026-10-09):* `HydrangeaCryptoTests.projectKeyServiceSwitchStartsDownWithoutTouchingCurrentService`
and `HydrangeaSnapshotRestoreTests.localABISwitchesStartDown` pinned `defaultEnabled == false`
(the compiled default, never process state); after the 2026-10-10 flip they pin `true` (the latter
is renamed `localABISwitchesStartUp`) and tests that need the OFF behavior pass it explicitly. The
resolver suite is
`HydrangeaProtocolTests/HydrangeaCutoverSwitchTests` (default on, on/off-words from either source,
`-bool` defaults, environment beats defaults, unrecognized values, independence; each case uses an
explicit environment and a private, removed defaults suite, so no on-word is ever left in
`UserDefaults`). The host-refusal tests are listed under §5.2.

---

## 6. Retiring the convergence gate

### 6.1 What happens to each piece

**`scripts/check-hydrangea-mirror.sh`.** Delete it with `git rm`. Its four pairs live in
`Sources/NucleicCore/{Hydrangea,Node}` and `Tests/NucleicHydrangeaTests{,/Node}`, and the cutover
removes all of those.

**`Makefile`.**

- Delete the `check-mirror` target and its `## check-mirror` help line, and remove it from `.PHONY`.
- Add a `check-convergence` target whose recipe is `@python3 tools/hydrangea-convergence/check.py`.
- In `test-compile` and `test`, replace the `check-mirror` prerequisite with `check-convergence`.

Today no Makefile target or workflow runs `check.py`. Wiring it into `make test` is reasonable only
because the reduced manifest is cheap to check.

**`tools/hydrangea-convergence/check.py`.** Reduce it to the §6.2 pairs:

- Delete these groups: `protocol sources/tests`, `tailnet sources`, `core sources/tests`,
  `continuity sources/tests`, `mesh sources/tests`, `transfer sources/tests`,
  `mirror sources/tests`, `node sources/tests`, `projection store sources/tests`.
- Delete every `EXPLICIT_FILE_MAPPINGS` row except the §6.2 helper rows.
- Delete all of `PINNED_FILE_DIFFERENCES`. None of it belongs to a surviving pair.
- Delete every `*_FILES` tuple and `*_RENAMES` constant that no surviving group uses.
- Delete the matching `EXPECTED_GROUP_COUNTS` keys.
- Delete the `DELIBERATE_EXCLUSIONS` entries of removed groups. Keep `hydrangea/Package.swift`,
  `hydrangea/README.md` and `hydrangea/docs/**`.
- Add the fixture group described in §6.2.

**`tools/hydrangea-convergence/README.md`.**

- Rewrite the opening around what the checker now guards: the remaining twins, until Phase 12 and
  Phase 13.
- Delete the paragraphs on the node, transfer, mesh and protocol masks, and the "81 pinned
  differences" inventory.
- List the surviving pairs, with when each one expires.

**`hydrangea/README.md` Provenance.**

- Mark these rows **"monorepo copy deleted at the Phase 8 cutover (<date>); hydrangea/ is the only
  copy"**: `HydrangeaProtocol`, `HydrangeaTailnet`, `HydrangeaMesh`, `HydrangeaCore`,
  `HydrangeaContinuity`, `HydrangeaNode`, and the protocol, core, mesh and node test rows.
- Leave the `HydrangeaRemoteProjection` and `fixtures/` rows as twinned.
- Delete the stale "no `HydrangeaContinuityTests` target yet" text.

**`hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §8.2.** Append a dated note: "Parallel period ended at the
Phase 8 cutover for every pair except the projection (Phase 12) and the ABI corpus (Phase 13)." Do
not rewrite the history above it.

**`hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md` F2.** Set the status to "in progress (branch ready,
merge held on fleet gate)". Set it to "done" only after the merge.

**Root docs.** At `BUILD.md:250`, change `NucleicProtocol` to `HydrangeaProtocol`. Also grep the root
docs for `check-mirror` and `NucleicHydrangeaTests`.

*As executed (2026-10-09):* `scripts/check-hydrangea-mirror.sh` deleted; the Makefile's
`check-convergence` target replaces `check-mirror` in `.PHONY`, `test-compile` and `test`. `check.py`
keeps only the two projection groups (renames trimmed) and a new `raw_directory` group, `abi
fixtures`; `EXPLICIT_FILE_MAPPINGS` is empty (the optional helper twins were not kept: the app copies
now import the SDK modules their twins live in, so they cannot match modulo a rename) and the
exclusions are `hydrangea/Package.swift`, `hydrangea/README.md` and `hydrangea/docs/**`. The README
lists the surviving pairs and their expiry phases. The SDK purity gate
(`tools/hydrangea-purity/check.py`) scans the new test-only `HydrangeaTestSupport` target only under
`--include-tests`, so its production counts equal HEAD's (178 hits, the same 8 pre-existing
UNCLASSIFIED). `hydrangea/README.md` provenance rows, SDK_DESIGN §8.2 (dated note), `BUILD.md`
(lines 123 and 250) and the nat-sim comments are updated. Design docs under `docs/` that cite
`Sources/NucleicProtocol/…` paths as history were deliberately left as written.

### 6.2 Pairs that stay twinned (reduced checker)

| Group | Hydrangea root | Monorepo root | Why | Expires |
| --- | --- | --- | --- | --- |
| `projection sources`: 5 files, `PROJECTION_FILES`, with the 10-card `monorepo_ignored` list | `hydrangea/Sources/HydrangeaRemoteProjection` | `ios/NucleicRemote/NucleicRemote/Views/Transcript` | The iOS app compiles these sources directly (§8.3 step 1). | Phase 12 |
| `projection tests`: 3 files | `hydrangea/Tests/HydrangeaRemoteProjectionTests` | `Tests/NucleicRemoteProjectionTests` | Same reason as above. | Phase 12 |
| **New:** `abi fixtures`, raw byte compare, no normalizer | `hydrangea/fixtures/protocol-abi` | `fixtures/protocol-abi` | `NucleicProtocolCTests` and the Windows C# suites read the root copy (§4.3). | Phase 13 |
| **New, optional:** app-retained helper twins | `HydrangeaMesh/Support/{KeychainOwnedAccess,LinuxSecretStore}.swift`, `HydrangeaCore/Support/{FilePermissions,WindowsFileIO}.swift` | `Sources/NucleicCore/{KeychainOwnedAccess,LinuxSecretStore}.swift`, `Sources/NucleicCore/Windows/{FilePermissions,WindowsFileIO}.swift` | Stops a Keychain-ownership or Windows file-I/O fix from landing on one side only. | When the app adopts the SDK copies |

**Trim `PROJECTION_RENAMES`** to `(("HydrangeaRemoteProjection", "NucleicRemoteProjection"),)`.
After the flip, the monorepo projection files `import HydrangeaProtocol`. If the protocol rename row
stayed, the checker would rewrite that correct import and report drift.

> **Verify during execution:** after the trim, the projection pairs report PASS. Both sides should
> be byte-identical except for the projection module name.
>
> **Outcome (2026-10-09):** all 8 projection pairs PASS, and the raw `abi fixtures` group reports
> 529 of 529 files byte-identical (`SUMMARY 537 PASS, 0 DRIFT`). A drift self-test on a temp copy
> (one changed byte, one extra file) exited 1 naming both.

**The fixture group.** The checker already compares fixture pairs as raw bytes (see the Node
`Fixtures/Persistence/*.json` entries in `NODE_TEST_FILES`). Listing all 529 corpus files by hand is
impractical. Instead, extend `TreeMapping` with a `raw_directory=True` flag that compares every
file under both roots byte for byte and reports any missing or extra files.

---

## 7. iOS, Windows, `nucleicd`, `nucleic-smoke`, CI, projections

### 7.1 iOS (`ios/NucleicRemote/NucleicRemote.xcodeproj/project.pbxproj`)

**Current state.** The project has one `XCLocalSwiftPackageReference "../.."`
(`PR00000000000000000001`). The `NucleicRemote` target links four products:

- `NucleicProtocol` (`PD…01`)
- `NucleicTailnet` (`PD…02`)
- `NucleicLiveViews` (`PD…03`)
- `SwiftTerm` (`PD…04`, remote)

**Edits.** Make these changes to the file as text:

1. **Add a second local package reference.**
   - In the `XCLocalSwiftPackageReference` section, add
     `PR00000000000000000003 /* XCLocalSwiftPackageReference "../../hydrangea" */ = { isa = XCLocalSwiftPackageReference; relativePath = ../../hydrangea; };`
   - Add `PR00000000000000000003 /* XCLocalSwiftPackageReference "../../hydrangea" */,` to the
     project's `packageReferences` list.
2. **Rename two products in place, keeping their IDs.**
   - `PD…01`: change `productName = NucleicProtocol` to `HydrangeaProtocol`.
   - `PD…02`: change `productName = NucleicTailnet` to `HydrangeaTailnet`.
   - Give both a `package = PR00000000000000000003 /* … */;` key, shaped like the `SwiftTerm`
     entry's.
   - Update the matching comments on `BF…01`, `BF…03`, and in `packageProductDependencies`.
3. **No pull-request product** (§2.1, owner decision 2026-10-09). The phone decodes its own copies in
   `ios/NucleicRemote/NucleicRemote/PullRequests/PullRequestTypes.swift`, a file-system-synchronized
   group, so there is no `NucleicPullRequests` product, no `PD…05` and no `BF…06`. That file's
   `import NucleicProtocol` becomes `import HydrangeaProtocol` with the other iOS imports (step 5).
4. **Widgets: no change.** The `NucleicRemoteWidgets` target links no packages, and neither
   `ios/Shared` nor `ios/NucleicRemoteWidgets` imports `NucleicProtocol`.
5. **Swift imports.** §3.2 step 1 flips the 57 iOS Swift files listed in Appendix A.

> **Verify during execution:** that Xcode accepts a top-level local reference to `hydrangea/` that
> is also a path dependency of the `../..` package. In the macOS VM, run
> `xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj -resolvePackageDependencies`.
>
> If Xcode reports a duplicate package identity:
>
> 1. Drop step 1 (the new package reference).
> 2. Remove the `package =` keys from step 2, so Xcode resolves both products transitively through
>    `../..`.
>
> Whichever form resolves, the scheme must also build (§8.2).
>
> **Outcome (2026-10-09):** the top-level reference is accepted: `-resolvePackageDependencies` exits 0
> with no duplicate-identity error (only the pre-existing swift-nio-ssl fork warning), and the
> scheme builds (`BUILD SUCCEEDED`, §8.2). Resolution rewrites the project's `Package.resolved`
> `originHash` (committed); left to itself Xcode also flips the swift-nio-ssl pin's *location* to
> the apple URL at the same revision, but a file carrying only the new `originHash` re-resolves
> unchanged, so that is what the branch carries.

### 7.2 Windows

**What Windows consumes.**

- The renderer P/Invokes `NucleicProtocolC.dll`, a root dynamic product in `windowsOnlyProducts`.
  The `np_*` C symbols and the DLL name do not change. The DLL now links `HydrangeaProtocol` from
  the SDK package.
- `nucleic-hostd` links `NucleicCore`.
- The C# tests read the root `fixtures/protocol-abi`, which is kept (§4.3).

**What breaks without edits.** `windows/build.ps1` hard-codes names this cutover deletes.

`Build-Protocol` (around line 187):

- **Today:** it sets `NUCLEIC_WINDOWS_PROTOCOL_ONLY=1`, then runs
  `swift test -j 1 --filter NucleicProtocolTests` or `swift build --target NucleicProtocol`.
- **After:** set `HYDRANGEA_PROTOCOL_ONLY=1` (§2.2 item 2), then run
  `swift test --package-path hydrangea -j 1 --filter HydrangeaProtocolTests` or
  `swift build --package-path hydrangea --target HydrangeaProtocol`.

`Build-Core` (around line 210):

- **Today:** it clears the env var, then runs `swift test -j 1 --filter NucleicHydrangeaTests` or
  `swift build --target NucleicCore`.
- **After:**
  - Keep the `swift build --target NucleicCore` line as it is.
  - Replace the test line with two steps:
    1. `swift build --target NucleicProtocolC`, to keep the DLL compile contract.
    2. `swift test --package-path hydrangea -j 1 --filter 'HydrangeaCoreTests|HydrangeaNodeTests'`.
  - Make the inherited-env guard also clear `HYDRANGEA_PROTOCOL_ONLY`, and update its comment block.

Also rename the `NucleicProtocol` and `NucleicHydrangeaTests` mentions in the comments and in the
`Write-Note` / `Write-Step` text.

Update the two M0-leg lines in `docs/WINDOWS_PORT.md` §13 to match.

> **Verify during execution:** no checked-in workflow runs Windows. Neither `.gitea/workflows` nor
> `.github/workflows` has a Windows job, and `subtree-sync.yml` only projects `windows/`. None of
> this cutover's validation environments can build Windows either.
>
> **Owner decision 2026-10-10:** Windows accepted as unverified for the structural cutover merge; the `-Test` leg is to be run after merge on a Windows host.
>
> This is one of the §10 merge holds. The risk is in manifest and script plumbing, not code: the
> same SDK sources already compiled on Windows as part of NucleicCore.
>
> **Outcome (2026-10-09):** confirmed.
>
> - Neither `.gitea/workflows` nor `.github/workflows` has a Windows runner.
> - The root-level `windows-gha.yml` is a parked workflow that no CI runs. It was still edited to
>   match the `build.ps1` legs: the protocol job now builds and tests through
>   `--package-path hydrangea` with `HYDRANGEA_PROTOCOL_ONLY`, and the core job gained the
>   `NucleicProtocolC` build and the SDK `HydrangeaCoreTests|HydrangeaNodeTests` steps.
> - Owner decision 2026-10-10: Windows accepted as unverified for the structural cutover merge; the `-Test` leg is to be run after merge on a Windows host.

### 7.3 `nucleicd` and `nucleic-smoke`

- **`nucleicd`.** Its 1 file needs the SDK imports that Appendix C names. Nothing else changes. The
  runner image is covered in §2.3.
- **`nucleic-smoke` and `nucleic-punch-harness`.** Each has 1 file, which §3.2 flips. They now
  depend on `P(HydrangeaProtocol)` (§2.1). Both still build everywhere, including static musl.
- **Stale path in comments.** `scripts/nat-sim/run.sh:4` and `scripts/nat-sim/README.md` mention
  `NucleicProtocol/Sync/Direct`. Change it to `hydrangea/Sources/HydrangeaProtocol/Sync/Direct`.

### 7.4 CI workflows

**`.github/workflows/runner-image.yml`**, `on.push.paths` (around lines 49–55):

- Add `hydrangea/Sources/**`, `hydrangea/Package.swift` and `hydrangea/Package.resolved`.
- **Without this, an SDK-only change never rebuilds the runner's `nucleicd`.** That is the
  "silently stale daemon" the file's own comment warns about.
- Update that comment to name the SDK.

**`.gitea/workflows/subtree-sync.yml`**, `on.push.paths` (line 30):

- Remove the stale `packages/NucleicProtocol/**`.
- Consider adding `hydrangea/**`. Today the child is reconciled only by the `17,47 * * * *` cron.
  Because this changes workflow behavior, propose it for owner approval in the PR description.

**No change needed** in:

- `.gitea/workflows/{hydrangeaos,hydrashell,linux-vm-agents,site-deploy,subtree-tags}.yml`
- `.github/workflows/{kernel-image,sandbox-image,runner-deploy}.yml`

None of them references a deleted path or target. `kernel-image.yml` and `sandbox-image.yml` cite
`Sources/NucleicCore/Project.swift`, which stays.

### 7.5 `tools/subtree-sync/projections.toml`

**The `hydrangea` child entry is unchanged.** It keeps prefix `hydrangea`, `private`, and
`build_cmd = "swift test --disable-automatic-resolution"`. Per §8.3 step 5, the projection
continues and only the *copies* disappear.

**What changes on the child side.**

- The cutover's SDK-side changes publish on the next outbound sync: the switch file, the
  `Package.swift` edits and the dedupes.
- The child's CI must stay green with no `NUCLEIC_CHANNEL` set (which yields the dev define) and
  with `hydrangea/Package.resolved` exactly as committed. Do not change SDK dependencies.
- Cosmetic: the comment at `projections.toml:147–149` still mentions superseding
  `hydrangea-protocol`, an entry that is long gone. You can trim it.

**Owner actions for the child repo.**

- Review the outbound publication that carries the cutover's SDK changes.
- Confirm the child's Linux and macOS CI passes.

No secret, visibility or prefix changes are needed.

---

## 8. Validation plan

Run the three stages in this order:

1. Linux, because it is cheap.
2. The macOS VM, which is mandatory.
3. The owner's two-Mac drill.

Do not merge until all three pass and the §1.4 gate is confirmed.

### 8.1 Linux: full suites of both packages in a scratch container

Create one `linux_container` and reuse it for every Linux step. It mounts the worktree at the same
absolute path, written `$WT` below.

```sh
cd "$WT"
# SDK package — every target, including the ABI corpus tests.
swift test --package-path hydrangea --scratch-path "$WT/.build-cutover-sdk" 2>&1 \
  | tee /tmp/sdk-linux.log | grep -E "Test run|✘|error:" | tail -40
# Root package — builds NucleicCore, nucleicd, nucleic-smoke, NucleicProtocolC and the Linux test
# targets (NucleicProjectionTests, NucleicLiveViewsTests, NucleicProtocolCTests,
# NucleicRemoteProjectionTests; the MDM tests run in the SDK package above as
# HydrangeaWorkspacesMDMTests since C1 M1). The pull-request suites run in the Darwin-only NucleicCoreTests.
swift build --scratch-path "$WT/.build-cutover-root" --build-tests 2>&1 \
  | tee /tmp/root-linux-build.log | grep -E "error:|warning: .*(exclude|unhandled)" | head -40
swift test  --scratch-path "$WT/.build-cutover-root" 2>&1 \
  | tee /tmp/root-linux.log | grep -E "Test run|✘|error:" | tail -40
# Reduced convergence gate.
python3 tools/hydrangea-convergence/check.py
# Stale module references.
grep -rnE '^\s*(@testable\s+)?import\s+Nucleic(Protocol|Tailnet)\b' Sources Tests ios --include=*.swift; echo "^ expect nothing"
grep -rnE '\bNucleic(Protocol|Tailnet)\.' Sources Tests ios --include=*.swift; echo "^ expect comments only"
# Static runner daemon (slow; catches musl-only breaks).
bash scripts/build-nucleicd-linux.sh
```

**Pass criteria:**

- **SDK suite:** zero failures.
  - Record the test count. The last recorded full run was 1058 tests in 106 suites (SDK_DESIGN
    §7.4 stage 2b). After pre-flight's additions, expect at least that many.
  - The ABI tests (`ProtocolABIFixtureTests`, `ProtocolJSONTests`) pass against byte-unchanged
    corpora.
- **Root build:** no `error:` lines.
- **Root tests:** zero failures.
- **Convergence checker:** green.
- **Static daemon:** builds.

The `.build-cutover-*` directories match `.gitignore`'s `.build-*/` pattern.

> **Verify during execution:** `build-nucleicd-linux.sh` checks the toolchain against its pinned
> `SWIFT_VERSION`; the workflow uses `swift:6.3-bookworm`. If the scratch container's image does not
> match, run that one step in a second container created from `swift:6.3-bookworm`.
>
> **Outcome (2026-10-09):**
>
> - **SDK suite:** 1947 tests in 157 suites, zero failures. This run used a local `TMPDIR` and a
>   freed container root disk; see the knowledge-graph gotcha
>   `LinuxContainerTmpdirEnvironmentFailures`.
> - **Convergence and greps:** the reduced checker is green, and both stale-reference greps return
>   nothing, not even comments.
> - **Root build:** fails on Linux, but the failure is pre-existing. NucleicCore does not compile on
>   Linux at the base commit, in two files this cutover does not touch:
>   - `Sources/NucleicCore/MacVM/MacVMEngine+QuietNotifications.swift:2:8: error: no such module 'os'`
>     (dev `382e44084`, 2026-09-28);
>   - `Sources/NucleicCore/MCP/Client/MCPHTTPTransport.swift:34:51: error: value of type 'URLSession' has no member 'bytes'`
>     (dev `180ef4a03`, 2026-09-10).
> - **What builds unmodified:** every target that does not depend on NucleicCore, including
>   NucleicProtocolC, nucleic-smoke and nucleic-punch-harness.
> - **With both errors neutralized locally** (and reverted afterwards), the whole graph built,
>   including NucleicCore and `nucleicd` (226 s). The Linux tests then ran 36 XCTest and 152 Swift
>   Testing tests in 20 suites, with zero failures.
> - **Static `nucleicd`:** not run. It depends on NucleicCore, so it is blocked by the same
>   pre-existing errors. It becomes an owner action once dev fixes them.

### 8.2 macOS VM: app build, Darwin tests, iOS build

Run these with `mac_vm_exec`. The repo is at its host path, so do not `cd`. Use the VM scratch
helper, so that the shared `.build` directory is never driven over virtiofs.

```sh
SCR="$(bash scripts/lib/build-scratch.sh)"       # → --scratch-path <vm-local dir>
# 1. Every test target compiles (incl. Darwin-only NucleicCoreTests / NucleicAppTests).
swift build $SCR --build-tests 2>&1 | grep -E "error:" | head -60
# 2. Dev app, and one shipped channel (proves §2.2 define passthrough and §2.3 TailscaleKit path).
NUCLEIC_CHANNEL=dev swift build $SCR --product nucleic-local
make tailscalekit && NUCLEIC_CHANNEL=beta swift build -c release $SCR --product nucleic-beta
# 3. Darwin tests through the house wrapper (deadline + hang post-mortem).
make test
# 4. The SDK package on Darwin (its canImport(Security/Network) regions).
swift test --package-path hydrangea $SCR 2>&1 | grep -E "Test run|✘" | tail -20
# 5. iOS: resolve, then an unsigned simulator build.
xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj -resolvePackageDependencies
xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj -scheme NucleicRemote \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build 2>&1 | tail -30
```

**Pass criteria:**

- Zero compile errors anywhere.
- `make test` is green.
  - `NucleicCoreTests` has known load-sensitive flakes; see the knowledge-graph convention
    `NucleicCoreTests load-sensitive flakes`.
  - Before treating a single failure as real, rerun it once in isolation.
- The SDK's Darwin run is green.
- The iOS build reports `BUILD SUCCEEDED`.
- The beta binary shows the channel define reached `HydrangeaMesh`: it uses the 43762 LAN port, or
  its tailnet node name contains `nucleic-beta-`.
- `TailnetSupport.isBuiltIn == true`.

When the run is finished, `mac_vm_control op: suspend`.

> **Verify during execution:** that the iOS scheme is named `NucleicRemote`. Check with
> `xcodebuild -list -project …`. `scripts/ios-release.sh:172` passes the scheme in as `$SCHEME`.
>
> **Outcome (2026-10-09):** confirmed; `xcodebuild -list` shows `NucleicRemote` and
> `NucleicRemoteWidgets`.

**§8.2 outcome (2026-10-09).** The final validation used a fresh `--scratch-path` copied from the
worktree, verified identical with `diff -rq`, so no stale object could hide a failure.

- **Build.** `swift build --build-tests` printed `Build complete! (595.19 sec)` (exit 0).
  `NUCLEIC_CHANNEL=dev … --product nucleic-local` exited 0. The beta build is recorded in §2.2.
- **Root tests.** The task specified running `swift test --skip-build` directly instead of
  `make test`. `make test`'s own gates are green: `make check-convergence` passes, and
  `make -n test` resolves to `guard-swift-cache.sh`, then `check.py`, then `run-tests.sh`.
  - XCTest: every bundle passed.
  - NucleicCoreTests: 3238 Swift Testing tests in 265 suites, with 48 issues (one of them a known
    issue).
  - NucleicAppTests: 478 tests in 53 suites, with 1 issue.
  - Every failing test is classified below. None is caused by the cutover.
- **Pre-existing on dev (deterministic).** Each is recorded in the knowledge-graph entities
  `DevBranchPreexistingTestFailures`, `SessionsReloadAfterRelaunchWatermarkFailure` and
  `CloneOriginFallbackCloneURLTestFailure`:
  - `ContextSwitchTests` ×2, which expect `claude-opus-5-5`;
  - `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`;
  - `highConfidenceHeuristicIsAlwaysRight`;
  - `bundledW8A8MeetsFrozenRuntimeGates`, whose input `ml/purpose-classifier/data/*` is
    git-ignored and so absent from every checkout;
  - `sessionsReloadIntoSidebarAfterRelaunch`;
  - the clone-origin `fallbackCloneURL` test.
- **Load-sensitive.** These failed only under full-suite load and passed when rerun in isolation
  against the same binary:
  - `ProcessStallMonitorTests` ×7, `TerminalHostTests`, `OrchestraSupervisorLockTests`, and
    `GitRunnerTimeoutTests` (`cancellingARunThatIgnoresSIGTERM…`, `hungCommandIsKilledAtTheDeadline`);
  - `SessionControllerTests`: the two revert tests, `interruptQueueAction…` and
    `conversationalMode…`. Both revert tests failed again in a 5-suite rerun and passed 3 of 3
    alone. This matches the recorded dev behavior;
  - `AppStoreTests.lockQueueSnapshotReportsHoldersAndWaiters`;
  - `HydrangeaDispatchConstructionTests`: "Both scheduler timers live in the node" (its clock
    fixture timed out at 20 s) and "A requester-targeted start publishes only a sanitized origin…".
  - How many reruns:
    - **Three times each:** the four tests that failed only in this run (`lockQueueSnapshot…`,
      both `HydrangeaDispatchConstructionTests` tests, `hungCommandIsKilledAtTheDeadline`) and the
      two revert tests.
    - **Once, against the final binary:** the rest. The earlier incremental run's binary had also
      passed them in isolation.
- **The real regression this run caught.** `HydrangeaPersistenceGRDBRoundTripTests` read its
  fixtures from the deleted `Tests/NucleicHydrangeaTests`. It was repointed to
  `hydrangea/Tests/HydrangeaNodeTests/Fixtures/Persistence`. The §1.3 Darwin gate filter then
  passes: 72 tests in 5 suites.
- **SDK on Darwin.** 1943 tests. The run **completed with one known failure**, so it is not
  literally green: the failure is the recorded key-custody flake "Escrow may re-enter custody from
  another thread…", which passed 62 of 62 in each of 3 isolated runs.
- **iOS.** `-resolvePackageDependencies` exits 0, with only the pre-existing nio-ssl warning. The
  simulator build reports `** BUILD SUCCEEDED **`.
- **VM.** Suspended afterwards.

### 8.3 ABI fixtures in the SDK tree

§8.1's SDK run already covers these tests. Run them explicitly anyway, and confirm nothing was
regenerated:

```sh
swift test --package-path hydrangea --scratch-path "$WT/.build-cutover-sdk" \
  --filter 'ProtocolABIFixtureTests|ProtocolJSONTests|ProtocolProjectionVectorTests'
git diff --stat dev -- hydrangea/fixtures fixtures          # expect empty
diff -rq fixtures/protocol-abi hydrangea/fixtures/protocol-abi && echo IDENTICAL
swift test --scratch-path "$WT/.build-cutover-root" --filter NucleicProtocolCTests   # root-corpus consumer
```

**Outcome (2026-10-09):**

- **SDK ABI suites.** `ProtocolABIFixtureTests`, `ProtocolJSONTests` and
  `ProtocolProjectionVectorTests` pass inside the full SDK runs on Linux (1947 tests, zero
  failures) and on Darwin.
- **`NucleicProtocolCTests`** is a Linux-only target (`linuxProtocolCTargets`). Its pass is
  **inferred from test counts, not logged**: it is part of the Linux root run, which completed
  green with the two pre-existing NucleicCore errors neutralized (§8.1), and the counts below
  account for it.
  - That run had 152 Swift Testing tests in 20 suites.
  - The same Linux-portable targets on Darwin total 148 tests in 19 suites.
  - The difference is exactly this target's 4 tests in 1 suite.
- **Corpus identity.** `diff -rq` reports the corpora `IDENTICAL` (529 files), and the
  convergence `abi fixtures` group reports `529 of 529 files byte-identical`.
- **`git diff dev -- fixtures hydrangea/fixtures`** is not empty, but it contains no fixture bytes.
  - It touches only each corpus `README.md`.
  - Most of it comes from this branch's pre-flight commit `1e6cb3466` (the v2 status section).
  - The rest is this cutover's two-line fix to both copies: they had said the convergence checker
    does not compare fixture directories, which the new raw-directory group makes false.
  - No `.json` or `.cbor.hex` file changed.

### 8.4 Two-Mac upgrade/downgrade drill (owner procedure)

**Setup.**

- Two Macs, **A** and **B**, paired with each other on the same release channel.
- Each Mac has at least one project with durability snapshots and one mirrored session.
- If possible, a paired iPhone.
- Two builds of that channel:
  - **OLD** is current `dev`.
  - **NEW** is the cutover branch.

**Baseline.** Record these on A and on B before starting:

- The host-key fingerprint, from Settings → Remote Access or the pairing QR.
- The paired-device list, with each device's fingerprint.
- `ls "<Application Support>/<app>/carbon"`. It should list project UUID directories, and there
  should be no `hydrangea/store/`.
- `git for-each-ref refs/nucleic/` in one project repo.
- The account list of the `nucleic.carbon.projectKey` Keychain service.

**Step 1. Install NEW on A only, and launch it.** Check:

- A's fingerprint is **unchanged**.
- B and the iPhone reconnect to A without re-pairing.
- On the A→B link, A offers v2, B (OLD) refuses, and A redials at v1. The Mesh Viewer shows v1 for
  that link.
- Sessions, transcripts and the dispatch queue are unchanged.

**Step 2. Work on A for about 10 minutes.** Get at least one snapshot tick, one A→B transfer and
one mirror update. Check:

- A's repo has both `refs/nucleic/carbon/<id>/…` and `refs/nucleic/hydrangea/<id>/…`.
- Both `nucleic.carbon.projectKey` and `nucleic.hydrangea.projectKey` Keychain items exist, with
  equal bytes.
- The scratch index in use is `nucleic-hydrangea-index`.
- B (OLD) received the transfer and the mirror update.

**Step 3. Install NEW on B.** Check:

- Both fingerprints are unchanged.
- A↔B negotiates **v2** (the dialect column in the Mesh Viewer).
- The fleet-gate decode readout still passes.
- A transfer succeeds in each direction.

**Step 4. Turn the v2 switch off on B**
(`defaults write <bundle id> nucleic.hydrangea.v2Emit off`), and relaunch B. Check:

- A↔B renegotiates **v1**, whichever side dials.
- Nothing else changes.

Then turn the switch back on and relaunch B. The link should return to v2.

**Step 5. Downgrade A to OLD.** Check:

- A launches and opens `carbon/`.
- A's fingerprint, paired-device list and sessions are intact.
- Restoring a snapshot of one of step 2's sessions works: the legacy refs resolve and the v1-sealed
  shards open.
- The legacy Keychain item still unlocks the project key.
- B (NEW) connects to A at v1.

**Step 6. Upgrade A to NEW again.** Check:

- A's fingerprint is unchanged.
- The §6 persistence sources come up `verified`, with no re-import failure.
- The ref and Keychain dual-writes reconverge on the next touch.
- There is still no `hydrangea/store/`.

**Step 7. The iPhone (if you have one).** Throughout the drill, it stays connected and dials at v1,
because `defaultOutboundVersion` was not raised.

**Pass** means all of the following:

- Every check above holds.
- The host-key fingerprints are identical across every upgrade and downgrade leg.
- The OLD build read every store after the downgrade.

Record the result and the date under F2.

---

## 9. Rollback

### 9.1 Ladder (cheapest first)

**1. Per-device kill switch.** Turn off the relevant §5.2 flag, then relaunch. Use this for a wire or
dual-write defect. Turning `v2Emit` off on *either* end of a connection forces that connection to
v1.

**2. Hotfix release with the defaults flipped.** Make every `HydrangeaCutoverActivation` initializer
return `false`, or flip `isEnabled`'s default branch, and ship. Each activation then behaves as it
did before the cutover, and the repo layout stays as it is.

**3. Revert the merge** (`git revert -m 1 <merge-sha>` on `dev`). This is the last resort. Use it for
a *build or integration* defect, not a behavioral one. It restores the twins, `NucleicProtocol`,
`NucleicTailnet`, the gate and its scripts. Caveats:

- **SDK fixes are not in the restored twins.** If a fix landed in `hydrangea/` after the cutover,
  the restored convergence gate fails until that fix is ported. `check.py` names the files.
- **The revert covers more than Swift.** The iOS pbxproj, `build.ps1`, the Makefile TailscaleKit
  path and the workflow edits are all in the same merge, so they revert too.
- **Move the TailscaleKit artifact back.** `hydrangea/third_party/TailscaleKit` is ignored by git,
  so the revert leaves the artifact where it is. Move it back by hand, or rerun
  `make tailscalekit`.

### 9.2 What an old binary sees after the new one ran (and why that is safe)

These rules are frozen. They must hold, and nothing in this cutover may weaken them.

- **`carbon/` is never renamed or moved.** `newInstallPathActivated` stays `false`, so the resolver
  returns `carbon/` for every install, fresh ones included. OLD always finds the same store.
- **Shards stay v1-sealed.** `HydrangeaCryptoFloor.raised` stays `false`, so no v2 blob exists for
  OLD to fail on.
- **Keychain.** NEW copies items rather than moving them, and writes legacy-first.
  - OLD reads `nucleic.carbon.projectKey`, which NEW keeps current.
  - The `nucleic.hydrangea.projectKey` items are invisible to OLD and harmless.
- **Git refs.** NEW maintains the carbon refs on every update and deletion, and its resolver is
  legacy-authoritative.
  - OLD reads the carbon refs.
  - The hydrangea refs are inert to OLD. Their only effect is to keep objects reachable until they
    are retired.
- **Scratch index.** OLD uses `nucleic-carbon-index`. It never reads or overwrites NEW's file.
- **§6 node documents.** Phase 7's dual-write keeps every legacy source authoritative and current.
  - OLD reads GRDB, UserDefaults, the paired-devices file and the Keychain identity exactly as
    before.
  - The host identity is the same item, so the fingerprint is preserved. §8.4 step 5 proves it.
- **Wire.**
  - OLD speaks v1.
  - NEW hosts accept v1 indefinitely, and NEW dialers redial at v1.
  - Decode-both is permanent.
  - The Bonjour TXT `v` record is unchanged.
- **Additive JSON fields.** NEW writes additive fields such as `PairedDevice.wireObservation`. OLD's
  decoder skips them as unknown keys.

> **Verify during execution:** Keychain behavior on re-activation. Suppose the Keychain switch was
> off on NEW for a while, and the legacy item changed in that time. When the switch comes back on,
> NEW must re-copy and re-verify the item rather than trust a stale "verified" mark.
>
> 1. Read `HydrangeaProjectKeyServiceMigration`'s prepare and recover paths (`HydrangeaCrypto.swift`,
>    from line 271).
> 2. Find the test that covers lowering and then re-raising the switch.
> 3. If no such test exists, add one before merge.
>
> **Outcome (2026-10-09):** verification marks are process-local (`Coordinator.verifiedAccounts`),
> so a re-raise in a new launch starts unverified and `prepare` re-copies legacy over a stale current
> item before re-verifying; across launches that already held. One in-process gap was hardened: a
> dark (`activated: false`) `escrow` now clears the account's mark, so an activated read in the same
> coordinator cannot trust a mark earned before the legacy item advanced. No such test existed;
> `HydrangeaCryptoTests.reraisingAfterADarkPeriodRecopiesTheAdvancedLegacyItem` now covers both.

---

## 10. Implementation checklist

Tick these in order. **[hold]** marks an owner gate: the branch can be finished without it, but it
cannot merge until the gate clears.

*Execution record (2026-10-09, split cutover — structural half only; every activation ships OFF,
§5.1).* Items below are ticked as executed on branch `nucleic/tidy-coral-lynx-jkxd`.

**Pre-flight**

- [x] Create the branch from current `dev` and record the base SHA: `c09d3eeb3`, the branch tip at
      start. Merge `9cb497f12` brought in local `dev` at `f18457fdc` (2026-10-08). `origin/dev`,
      `971cf6d5d`, is 39 commits behind that.
- [x] §1.1: both convergence checkers are green. `SUMMARY 380 PASS, 0 DRIFT, 380 checked (0 missing,
      0 unmapped); 11 documented exclusions`; mirror: `133 file pair(s) match modulo import lines`.
- [x] §1.2: the fixture corpora are identical (`IDENTICAL`; 264 v1 + 264 v2 files, 529 total). Last v1
      changes are the reviewed additive regenerations of 2026-09-05/22/28.
- [x] §1.3: the persistence and upgrade gate suites are green in the Linux container (inside the full
      SDK run, §8.1) and in the macOS VM (inside the full root run, §8.2).
- [x] §4.1: regenerate the deletion list, diff it against Appendix E, and explain every difference.
      363 paths vs Appendix E's 359; the 4 extras are the 2026-10-09 persistence-gate test twins
      (`HydrangeaPersistenceGate{EnvelopeV1,RealMediaRoundTrip,SourceFailure}Tests.swift`,
      `HydrangeaPersistenceGateSupport.swift`), mapped by commit `1e6cb3466`. No exclusion-list path
      (`CredentialLineage`, `CredentialProvider`, `DiscoveryDomainSetting`, `RemoteIntelligence`,
      `RunnerCredentialVault`, `RunnerPoolClient`, `MeshDispatchCloudflaredAdoptionTests`, …) is in it.

**Manifest**

- [x] §2.2 `hydrangea/Package.swift`: add the channel-define passthrough on `HydrangeaMesh` and the
      `HYDRANGEA_PROTOCOL_ONLY` narrowing. (Also: Continuity dependency for Mesh, and the test-only
      `HydrangeaTestSupport` target/product, §2.2 item 5.)
- [x] §2.3: change the TailscaleKit staging path to `hydrangea/third_party/TailscaleKit` in both the
      script and the Makefile. Move any existing artifact. (None existed in this checkout.)
- [x] §2.1 root `Package.swift`:
  - [x] add `.package(path: "hydrangea")`;
  - [x] delete the listed targets and products;
  - [x] ~~add the `NucleicPullRequests` target, tests and product~~ — superseded (owner decision
        2026-10-09): the PR types moved into NucleicCore, no new target;
  - [x] repoint every dependency;
  - [x] drop the stale LAN excludes;
  - [x] delete `windowsProtocolOnly`, `tailscaleKitAvailable` and the root `TailscaleKit` binary
        target.

**Deletions and moves**

- [x] §4.2: `git mv` the PR files, then `git rm` the generated list and the retired test directories.
- [x] §4.3: confirm the keep-list is intact. `git status` should show none of those paths deleted.

**Import flip**

- [x] §3.2 steps 1–2: run the perl rewrites. Review step 3's diff and revert any hits in comments or
      strings. (283 files; the 7 module-qualified hits were all code.)
- [x] §3.2 step 4: add the SDK-module imports from Appendix C, then re-sort the import blocks.
      (Seeded from a fresh symbol-table scan rather than the dated appendix: 138 files.)
- [x] ~~Make every file that uses `PullRequestHandoff` or `PullRequestReview` import
      `NucleicPullRequests`~~ — superseded: they live in NucleicCore, which their users import.
- [x] §3.4 SDK dedupes:
  - [x] Mesh `SecretFile` and `PortableLogging` (and, optionally, `FilePermissions`);
  - [x] the `SessionTransferError` shim;
  - [x] `CastTip` unification, after verifying the fields match;
  - [x] `WireSessionSummary`, if it is reported ambiguous (it was not; both aliases kept).
- [x] §3.3: loop until `swift build` in the Linux container reports no `inaccessible` errors. Then
      work through the `Sendable` and `public init` wave.
- [x] §3.4 `GitRunner`/`GitError` boundary audit:
  - [x] fix the call sites that pass the app runner into `TransferRepository` or `HydrangeaService`;
  - [x] fix every `catch` / `as? GitError` around an SDK call.
- [x] §3.5: add the test `@testable` imports, and confirm testability of the dependency targets.

**Kill switches**

- [x] §5.1: add `HydrangeaCutoverSwitch.swift` (OFF defaults, tri-state).
- [x] §5.2: wire the four switches. For v2, wire both the dialer and the host; the other three are
      the statics. Leave `defaultOutboundVersion`, `HydrangeaCryptoFloor.raised` and
      `newInstallPathActivated` untouched.
- [x] §5.3: replace the dormant-value tests, and add the resolver and host-refusal tests.
- [x] §9.2: confirm, or add, the Keychain lower/re-raise test.

**Gate retirement**

- [x] §6.1: delete `scripts/check-hydrangea-mirror.sh`. In the Makefile, replace `check-mirror` with
      `check-convergence`.
- [x] §6.2: reduce `check.py` and update the convergence README. Keep the projection pairs (with
      `PROJECTION_RENAMES` trimmed), add the raw-directory fixture group, and optionally keep the
      helper twins (not kept).
- [x] §6.1 docs: `hydrangea/README.md` provenance, the SDK_DESIGN §8.2 dated note, `BUILD.md`, and
      the nat-sim comments.

**Platforms and CI**

- [x] §7.1: the iOS pbxproj edits.
- [x] §7.2: `windows/build.ps1` and `docs/WINDOWS_PORT.md` §13 (and the root `windows-gha.yml`).
- [x] §7.4:
  - [x] add the paths to `runner-image.yml`;
  - [x] remove the stale path from `subtree-sync.yml`;
  - [x] propose the `hydrangea/**` trigger for owner approval (left as an owner action; not added).

**Validation**

- [ ] §8.1 Linux (scratch container). Every item here is either met or blocked only by pre-existing
      dev breaks (see the §8.1 outcome):
  - [x] SDK suite green (test count: 1947 tests in 157 suites, zero failures);
  - [ ] root build and tests green. **Blocked by pre-existing dev breaks.** At the base commit,
        NucleicCore does not compile on Linux, in two files this cutover does not touch:
        `MacVMEngine+QuietNotifications.swift` (`import os`) and `MCPHTTPTransport.swift`
        (`URLSession.bytes`). Every target outside NucleicCore builds. With both errors neutralized
        locally, the whole graph builds and the tests pass (36 XCTest, plus 152 Swift Testing tests
        in 20 suites);
  - [x] reduced checker green (`537 PASS, 0 DRIFT`);
  - [x] stale-import greps clean (no hits, not even in comments);
  - [ ] static `nucleicd` builds. Not run: it is blocked by the same pre-existing errors, so it
        becomes an owner action once dev fixes them.
- [ ] §8.2 macOS VM. Everything is met except a literal green on `make test`, whose failures all
      pre-date the cutover (see the §8.2 outcome):
  - [x] `--build-tests` compiles (fresh scratch path, `Build complete! (595.19 sec)`);
  - [x] dev and beta builds, with the channel define verified (§2.2 outcome). Tailnet
        (`TailnetSupport.isBuiltIn`) needs a staged TailscaleKit; that check is an owner action;
  - [ ] `make test` green. It ran as the task's `swift test --skip-build` and exited 1. No failure
        is new: 7 deterministic failures are pre-existing on dev, and the rest are load-sensitive
        and pass in isolation;
  - [x] SDK Darwin suite completed with one known failure (1943 tests; the run was **not**
        literally green: the one failure is the recorded key-custody flake, which passed 62 of 62
        in each of 3 isolated runs);
  - [x] iOS simulator build succeeds (`** BUILD SUCCEEDED **`);
  - [x] VM suspended afterwards.
- [x] §8.3 ABI: the SDK ABI suites passed (inside the full SDK runs, per the caveat in §8.2), and
      the corpora are byte-identical. `NucleicProtocolCTests`' pass is **inferred** from test
      counts (152 Linux vs. 148 on Darwin, a difference of exactly its 4 tests); its own result
      was not logged. `git diff dev -- fixtures hydrangea/fixtures` touches only the corpus
      READMEs and no fixture bytes (§8.3 outcome).
- [x] **Review fix, 2026-10-09: Windows secret-store path.** An adversarial review found that the
      cutover moved the app's `SecretStores.default` onto the SDK's `FileSecretStore`, whose
      `NucleicPaths` shim had no Windows channel suffix and no explicit `%APPDATA%` handling. A
      dev/local or beta Windows build would have looked for secrets in `%APPDATA%\Nucleic\Secrets`
      instead of `%APPDATA%\Nucleic-local\Secrets` / `Nucleic-beta\Secrets`. The shim now resolves
      exactly like the app's `NucleicPaths`/`LinuxSecretStore`: `NUCLEIC_SECRETS_DIR` first, then
      `<dataRoot>\Secrets`, where `dataRoot` is `NUCLEIC_DATA_DIR` or
      `%APPDATA%\Nucleic<channelSuffix>` (suffix from the same `NUCLEIC_*` defines as
      `ContainerManager.channelSuffix`). macOS and Linux resolution is unchanged. Covered by
      `NucleicPathsTests` in `HydrangeaMeshTests` (`windowsDataRootPerChannel`,
      `windowsSecretsBase`, `dataDirOverride`, `secretsDirOverridePrecedence`,
      `emptyOverridesIgnored`, `nonWindowsUnchanged`, `compiledChannelSuffix`). The same review
      made the dependency-injected `HydrangeaNode` initializer throwing and validating, and made
      `-Test` in `windows/build.ps1` build `NucleicCore` and `nucleic-hostd` first.
- [ ] Commit on the branch, and do **not** merge. The PR description should include the §5.2 switch
      table, the §9.1 rollback ladder and the open owner approvals.

**Owner holds**

- [x] **[hold]** §1.4: the fleet gate is confirmed and dated in F2. Confirmed 2026-10-10 from the
      Mesh Viewer on the canary channel (decode gate 2/2, crypto floor 1/1, retained restore roots
      1/1, unknown channel 0); the four switch defaults flipped to on the same day.
- [ ] **[hold]** §8.4: the two-Mac drill passed and is dated in F2.
- [x] **[hold]** Windows: `./windows/build.ps1 -Target all -Test` is green on a Windows host, or the
      owner explicitly accepts Windows as unverified. The `-Test` run builds `NucleicCore` and
      `nucleic-hostd` first (so the Windows app code the cutover touched must compile), then
      `NucleicProtocolC`, then runs the SDK suites (`HydrangeaProtocolTests`,
      `HydrangeaCoreTests`, `HydrangeaNodeTests`).
      Owner decision 2026-10-10: Windows accepted as unverified for the structural cutover merge; the `-Test` leg is to be run after merge on a Windows host.
- [ ] **[hold]** The owner approves the switch-name prefix (§5.1) and the `subtree-sync.yml` trigger
      (§7.4).
- [ ] **[hold]** Merge to `dev`. Review the child-repo outbound publication and confirm its CI is
      green (§7.5).
- [ ] After merge: set F2 to done in `HYDRANGEA_PLATFORM_PLAN.md`, and update the
      `HydrangeaPlatformPlan` and `HydrangeaSDKPlan` knowledge-graph entities.

---

## Appendices

These lists are cross-checks only; the scripts are the source of truth. They were generated on
2026-10-08 with the scripts described in §3.1 and §4.1. That was **before** pre-flight's
reconciliation, while sibling work was still adding twins, so regenerate them before relying on
them.

### Appendix A: files importing `NucleicProtocol` that remain (281)

Rewritten by §3.2 step 1. Grouped by directory.

- `Sources/NucleicApp/` (9): `ActivityFeedView.swift`, `AppleIntelligence.swift`, `HomeView.swift`, `HydrangeaNetworkActivitySection.swift`, `NewChatPreparingView.swift`, `QuotaIndicator.swift`, `RemoteAccessView.swift`, `SettingsView.swift`, `SystemsPanelView.swift`
- `Sources/NucleicApp/Panels/` (6): `EditorPanel.swift`, `HydrangeaFleetGateView.swift`, `HydrangeaFlowMapView.swift`, `HydrangeaMeshViewerWindow.swift`, `HydrangeaStoreViewerWindow.swift`, `MeshGraphView.swift`
- `Sources/NucleicCore/` (37): `AgentLoginCoordinator.swift`, `AppStore+EnvironmentProfile.swift`, `AppStore+HydrangeaNetworkActivity.swift`, `AppStore+HydrangeaNode.swift`, `AppStore+ProjectConvergence.swift`, `AppStore+ProjectKeySharing.swift`, `AppStore+Projection.swift`, `AppStore+ProviderCredentialSync.swift`, `AppStore+Resuscitation.swift`, `CloudPurposeClassifier.swift`, `ContextSwitch.swift`, `ContextSwitchCanaryLog.swift`, `ConversationCompaction.swift`, `DelegatedIntelligence.swift`, `GrokUsageFetcher.swift`, `HarnessRouting.swift`, `HeartbeatReporter.swift`, `HydrangeaNetworkActivity.swift`, `HydrashellEventLog.swift`, `IntelligenceRouting.swift`, `IntelligenceVocabulary.swift`, `NucleicAppCommandDispatcher.swift`, `NucleicHeadless.swift`, `PendingNewChat.swift`, `ProjectMisroute.swift`, `ProtocolExports.swift`, `ProviderAvailability.swift`, `PurposeClassification.swift`, `SandboxToolDisplay.swift`, `SessionActivity.swift`, `SessionDiagnosticReport.swift`, `SessionTokenTally.swift`, `SessionUIProjector.swift`, `StatusFeed.swift`, `SubscriptionUsage.swift`, `ToolSearchOutput.swift`, `WorktreeNecessity.swift`
- `Sources/NucleicCore/Claude/` (1): `ClaudeLoginKeychain.swift`
- `Sources/NucleicCore/Claude/Translation/` (10): `AnthropicWire.swift`, `OpenAIResponsesSSEBridge.swift`, `OpenAIResponsesTranslator.swift`, `OpenAIResponsesWire.swift`, `TranslationCredentials.swift`, `TranslationEffort.swift`, `TranslationErrors.swift`, `TranslationTarget.swift`, `TranslationTokenEstimator.swift`, `XAIMessagesShim.swift`
- `Sources/NucleicCore/Codex/` (1): `CodexAuthFile.swift`
- `Sources/NucleicCore/Container/` (2): `HydrangeaGateCoordinator.swift`, `HydrangeaGateProjection.swift`
- `Sources/NucleicCore/Container/Windows/` (3): `WslcBrokerClient.swift`, `WslcContainerEngine.swift`, `WslcProcessHandle.swift`
- `Sources/NucleicCore/Convergence/` (1): `ProjectConvergenceFollower.swift`
- `Sources/NucleicCore/Grok/` (1): `GrokAuthFile.swift`
- `Sources/NucleicCore/Knowledge/` (2): `KnowledgeStoreManager.swift`, `KnowledgeTypes.swift`
- `Sources/NucleicCore/LiveViews/` (9): `AppStore+LiveViews.swift`, `FilesViewProducer.swift`, `HydrashellFeed.swift`, `NucleicLiveViewService.swift`, `RemoteVMScreenFeed.swift`, `ShellViewProducer.swift`, `TerminalHost.swift`, `TerminalViewProducer.swift`, `VMScreenProducer.swift`
- `Sources/NucleicCore/MacVM/` (6): `MacVMAgentClient.swift`, `MacVMEngine+Computer.swift`, `MacVMEngine+ComputerAgent.swift`, `MacVMEngine+ShellDrain.swift`, `MacVMExecChannel.swift`, `MacVMManager.swift`
- `Sources/NucleicCore/Obsidian/` (5): `ObsidianCLI.swift`, `ObsidianEventStream.swift`, `ObsidianKnowledgeSync.swift`, `ObsidianManager.swift`, `ObsidianTypes.swift`
- `Sources/NucleicCore/Persistence/` (2): `GRDBMetadataStore+Cast.swift`, `GRDBMetadataStore+MeshDispatch.swift`
- `Sources/NucleicCore/Sync/` (5): `CredentialLineage.swift`, `CredentialProvider.swift`, `RemoteIntelligence.swift`, `RunnerCredentialVault.swift`, `RunnerPoolClient.swift`
- `Sources/NucleicCore/Transcript/` (1): `TranscriptHeaderRewriter.swift`
- `Sources/NucleicCore/Transfer/` (1): `TransferGit.swift`
- `Sources/NucleicCore/Windows/` (1): `NIOLocalSyncListener.swift`
- `Sources/NucleicLiveViews/` (10): `FilesViewSchema.swift`, `LiveViewBlobCodec.swift`, `NucleicLiveViewNamespace.swift`, `RemoteFiles.swift`, `RemoteTerminal.swift`, `ShellViewSchema.swift`, `ShellViewTimeline.swift`, `TerminalViewSchema.swift`, `VMScreenReceiver.swift`, `VMScreenSchema.swift`
- `Sources/NucleicProjection/` (11): `NucleicAppMessages.swift`, `NucleicCommandsFacet.swift`, `NucleicFacetCodec.swift`, `NucleicFacetSchemas.swift`, `NucleicOpenSessionProjection.swift`, `NucleicProjectProjection.swift`, `NucleicProjectionFold.swift`, `NucleicProjectionReadiness.swift`, `NucleicSessionRow.swift`, `NucleicViewerOverlays.swift`, `NucleicWorkerTree.swift`
- `Sources/NucleicProtocolC/` (1): `NucleicProtocolC.swift`
- `Sources/nucleic-punch-harness/` (1): `PunchHarness.swift`
- `Sources/nucleic-smoke/` (1): `Smoke.swift`
- `Tests/NucleicAppTests/` (6): `ComposerModelOverrideTests.swift`, `HydrangeaFleetGateViewTests.swift`, `HydrangeaFlowMapTests.swift`, `HydrangeaNetworkActivitySectionTests.swift`, `HydrangeaStoreViewerRootLanesTests.swift`, `WorkerProgressTests.swift`
- `Tests/NucleicCoreTests/` (71): `AgentLoginCoordinatorTests.swift`, `AppStoreHydrangeaNodeLifecycleTests.swift`, `AppStoreHydrangeaPersistenceTests.swift`, `AppStoreMeshDispatchOfferTests.swift`, `AppStoreMeshDispatchPendingTests.swift`, `AppStoreMeshRefLeaseTests.swift`, `AppStoreProjectMaterializationTests.swift`, `AppStoreProjectionPublicationTests.swift`, `AppStoreProjectionViewerTests.swift`, `AppStoreSyncBridgeTests.swift`, `CastStoreTests.swift`, `CloudPurposeClassifierTests.swift`, `ConversationCompactionTests.swift`, `CredentialMeshTests.swift`, `DelegatedIntelligenceTests.swift`, `EnvironmentProfileTests.swift`, `FDFrameChannelTests.swift`, `FilesLiveViewTests.swift`, `GitHubPublishGateTests.swift`, `GitPublishGateTests.swift`, `GrokAuthFileTests.swift`, `GrokOAuthTests.swift`, `HydrangeaDispatchConstructionTests.swift`, `HydrangeaDispatchInboundPolicyTests.swift`, `HydrangeaMaterializationMacVerticalSliceTests.swift`, `HydrangeaMaterializationProgressMeterTests.swift`, `HydrangeaMeshViewerDataSourceTests.swift`, `HydrangeaNetworkActivityFoldTests.swift`, `HydrangeaNetworkActivityTests.swift`, `HydrangeaNodeLifecycleTestSupport.swift`, `HydrangeaPersistenceGRDBRoundTripTests.swift`, `HydrangeaProvisionRedrainTests.swift`, `IntelligenceRoutingTests.swift`, `KnowledgeExposureTests.swift`, `KnowledgeStoreTests.swift`, `KnowledgeWiringTests.swift`, `MCPConfigImporterTests.swift`, `MacToMacPairingEndToEndTests.swift`, `MacVMTests.swift`, `ManagedGitSyncTests.swift`, `MeshDispatchCloudflaredAdoptionTests.swift`, `MeshDispatchRebalanceTests.swift`, `MeshGraphTests.swift`, `MeshMessagingTests.swift`, `MeshUnifiedSidebarTests.swift`, `ObsidianCoreTests.swift`, `ObsidianKnowledgeSyncTests.swift`, `ObsidianMCPTests.swift`, `OrchestraSupervisorModelTests.swift`, `OrchestraWorkerModelReservationTests.swift`, `PeerTransferChannelTests.swift`, `ProjectConvergenceFollowerTests.swift`, `PromptPurposeClassifierTests.swift`, `ProviderCredentialSyncTests.swift`, `PullRequestGuidanceTests.swift`, `RemoteChatStartTests.swift`, `RemoteIntelligenceSyncTests.swift`, `RemoteProcessStallTests.swift`, `RemoteSessionRoutingTests.swift`, `RemoteTranscriptWorktreeRootTests.swift`, `SandboxToolDisplayTests.swift`, `SessionActivityTests.swift`, `SessionUIProjectorTests.swift`, `ShellLiveViewTests.swift`, `SubscriptionUsageTests.swift`, `Support.swift`, `TerminalHostTests.swift`, `TransferGitTests.swift`, `UnifiedProjectionEndToEndTests.swift`, `WorkerTokenTallyTests.swift`, `WorktreeNecessityTests.swift`
- `Tests/NucleicLiveViewsTests/` (6): `FilesViewSchemaTests.swift`, `LiveViewCodecTests.swift`, `ShellViewSchemaTests.swift`, `ShellViewTimelineTests.swift`, `TerminalViewSchemaTests.swift`, `VMScreenSchemaTests.swift`
- `Tests/NucleicProjectionTests/` (10): `NucleicAppMessageTests.swift`, `NucleicApprovalRollupTests.swift`, `NucleicFacetTests.swift`, `NucleicProjectionBudgetTests.swift`, `NucleicProjectionEquivalenceTests.swift`, `NucleicProjectionFoldTests.swift`, `NucleicProjectionTestSupport.swift`, `NucleicReadinessTests.swift`, `NucleicViewerOverlayTests.swift`, `NucleicWorkerTreeTests.swift`
- `Tests/NucleicProtocolCTests/` (1): `NucleicProtocolCTests.swift`
- `Tests/NucleicRemoteProjectionTests/` (3): `IncrementalProjectionEquivalenceTests.swift`, `ToolPresentationTests.swift`, `TranscriptDisplayRowsTests.swift`
- `ios/NucleicRemote/NucleicRemote/AppIntents/` (3): `ApprovalIntents.swift`, `SessionEntity.swift`, `SessionIntents.swift`
- `ios/NucleicRemote/NucleicRemote/` (3): `HeartbeatReporter.swift`, `LiveActivityManager.swift`, `Notifications.swift`
- `ios/NucleicRemote/NucleicRemote/Models/` (10): `CastCache.swift`, `HostConnection.swift`, `IdentityStore.swift`, `PhoneCredentialVault.swift`, `PhoneIntelligenceExecutor.swift`, `RemoteIntelligence.swift`, `RemoteStore.swift`, `ScreenLiveModel.swift`, `SessionCache.swift`, `ShellLiveModel.swift`
- `ios/NucleicRemote/NucleicRemote/Net/` (2): `LANDiscovery.swift`, `NWFrameChannel.swift`
- `ios/NucleicRemote/NucleicRemote/Views/` (26): `ActivityFeedView.swift`, `AdaptiveRootView.swift`, `AgentAccountsView.swift`, `ApprovalCardView.swift`, `AskUserQuestionCardView.swift`, `BuildBanner.swift`, `ChatPanelSheets.swift`, `Composer.swift`, `ComposerAttachments.swift`, `FilesLiveSheet.swift`, `HomeView.swift`, `IntelligenceRail.swift`, `IntelligenceRoute.swift`, `MeshInfoView.swift`, `PairingScannerView.swift`, `ProjectsView.swift`, `ScreenLiveSheet.swift`, `SessionDetailView.swift`, `SessionsView.swift`, `SettingsView.swift`, `ShellLiveSheet.swift`, `StatusAndQuota.swift`, `TerminalLiveSheet.swift`, `Theme.swift`, `TodosView.swift`, `TranscriptRow.swift`
- `ios/NucleicRemote/NucleicRemote/Views/Transcript/` (12): `AskUserQuestionResultCard.swift`, `ExitPlanModeCard.swift`, `HostExecCard.swift`, `IncrementalTranscriptProjection.swift`, `PullRequestHandoffCard.swift`, `PullRequestReviewCard.swift`, `SandboxToolDisplay.swift`, `ToolGroupRow.swift`, `ToolPresentation.swift`, `TranscriptDisplayRows.swift`, `TranscriptProjection.swift`, `TranscriptProjectionABI.swift`
- `ios/NucleicRemote/Shared/` (1): `ApproveFromActivityIntent.swift`

### Appendix B: files importing `NucleicTailnet` that remain (6)

- `Sources/NucleicApp/RemoteAccessView.swift`
- `Sources/NucleicCore/AppStore.swift`
- `Tests/NucleicCoreTests/FDFrameChannelTests.swift`
- `ios/NucleicRemote/NucleicRemote/Models/HostConnection.swift`
- `ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift`
- `ios/NucleicRemote/NucleicRemote/Views/SettingsView.swift`

### Appendix C: SDK-module imports to add (270 files, heuristic)

Each line is `<path><TAB><modules>`. §3.2 step 4 extracts the lines between the two markers.
This list is a seed. The compiler is the authority: prune modules a file does not use, and add
any it reports missing.

<!-- appendix-c-begin -->
```text
Sources/NucleicApp/ActivityFeedView.swift	HydrangeaMesh
Sources/NucleicApp/AppleIntelligence.swift	HydrangeaMesh
Sources/NucleicApp/ChatAlarm.swift	HydrangeaMesh
Sources/NucleicApp/ChatStatusSounds.swift	HydrangeaMesh
Sources/NucleicApp/DockBounce.swift	HydrangeaMesh
Sources/NucleicApp/HomeView.swift	HydrangeaMesh
Sources/NucleicApp/HydrangeaNetworkActivitySection.swift	HydrangeaMesh HydrangeaContinuity HydrangeaNode
Sources/NucleicApp/HydrangeaProvisioningView.swift	HydrangeaContinuity
Sources/NucleicApp/MarkdownRenderDiskCache.swift	HydrangeaCore
Sources/NucleicApp/MarkdownText.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicApp/ModelCatalog.swift	HydrangeaNode
Sources/NucleicApp/NewChatPreparingView.swift	HydrangeaMesh
Sources/NucleicApp/NucleicApp.swift	HydrangeaNode
Sources/NucleicApp/Panels/EditorPanel.swift	HydrangeaMesh
Sources/NucleicApp/Panels/HydrangeaFleetGateView.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicApp/Panels/HydrangeaFlowMapView.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicApp/Panels/HydrangeaMeshViewerWindow.swift	HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaNode
Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift	HydrangeaCore HydrangeaMesh HydrangeaNode
Sources/NucleicApp/Panels/KnowledgeGraphRenderer.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicApp/Panels/MeshGraphView.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicApp/Panels/ResuscitationSection.swift	HydrangeaNode
Sources/NucleicApp/PurposeMLClassifier.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicApp/QuotaIndicator.swift	HydrangeaMesh
Sources/NucleicApp/RemoteAccessView.swift	HydrangeaMesh
Sources/NucleicApp/RootView.swift	HydrangeaCore HydrangeaContinuity
Sources/NucleicApp/SessionDetailView.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicApp/SettingsView.swift	HydrangeaMesh HydrangeaContinuity HydrangeaNode
Sources/NucleicApp/SystemsPanelView.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicApp/TranscriptRenderLengthCache.swift	HydrangeaCore
Sources/NucleicCore/AgentLoginCoordinator.swift	HydrangeaMesh
Sources/NucleicCore/AppStore+EnvironmentProfile.swift	HydrangeaMesh
Sources/NucleicCore/AppStore+HydrangeaGate.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/AppStore+HydrangeaNetworkActivity.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaNode
Sources/NucleicCore/AppStore+HydrangeaNode.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaMirror HydrangeaNode
Sources/NucleicCore/AppStore+MeshGraph.swift	HydrangeaContinuity
Sources/NucleicCore/AppStore+ProjectConvergence.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/AppStore+ProjectKeySharing.swift	HydrangeaCore HydrangeaMesh HydrangeaNode
Sources/NucleicCore/AppStore+Projection.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaNode
Sources/NucleicCore/AppStore+ProviderCredentialSync.swift	HydrangeaMesh
Sources/NucleicCore/AppStore+Resuscitation.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/AppStore.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaMirror HydrangeaNode
Sources/NucleicCore/Backend.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicCore/Claude/ClaudeCodeBackend.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Claude/ClaudeLoginKeychain.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Claude/ClaudeOAuth.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Claude/MCPApprovalServer.swift	HydrangeaContinuity
Sources/NucleicCore/Claude/Translation/AnthropicWire.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/OpenAIResponsesSSEBridge.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/OpenAIResponsesTranslator.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/OpenAIResponsesWire.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/TranslationCredentials.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/TranslationEffort.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/TranslationErrors.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/TranslationTarget.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/TranslationTokenEstimator.swift	HydrangeaMesh
Sources/NucleicCore/Claude/Translation/XAIMessagesShim.swift	HydrangeaMesh
Sources/NucleicCore/CloudPurposeClassifier.swift	HydrangeaMesh
Sources/NucleicCore/Codex/CodexAuthFile.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Codex/CodexCredentialBroker.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/ComposerAttachment.swift	HydrangeaMesh
Sources/NucleicCore/Container/CommandInterceptor.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Container/ContainerManager.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Container/HydrangeaGateCoordinator.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Container/HydrangeaGateProjection.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Container/Windows/WslcBrokerClient.swift	HydrangeaMesh
Sources/NucleicCore/Container/Windows/WslcContainerEngine.swift	HydrangeaMesh
Sources/NucleicCore/Container/Windows/WslcProcessHandle.swift	HydrangeaMesh
Sources/NucleicCore/ContextSwitch.swift	HydrangeaMesh
Sources/NucleicCore/ContextSwitchCanaryLog.swift	HydrangeaMesh
Sources/NucleicCore/ControlAuth.swift	HydrangeaMesh
Sources/NucleicCore/Convergence/ProjectConvergenceFollower.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/ConversationCompaction.swift	HydrangeaMesh
Sources/NucleicCore/DelegatedIntelligence.swift	HydrangeaMesh
Sources/NucleicCore/Git/GitHubCredentials.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Git/WorktreeManager.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Grok/GrokAuthFile.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/GrokUsageFetcher.swift	HydrangeaMesh
Sources/NucleicCore/HarnessRouting.swift	HydrangeaMesh
Sources/NucleicCore/HeartbeatReporter.swift	HydrangeaMesh
Sources/NucleicCore/HydrangeaMaterializationProgressMeter.swift	HydrangeaCore
Sources/NucleicCore/HydrangeaNetworkActivity.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicCore/HydrashellEventLog.swift	HydrangeaMesh
Sources/NucleicCore/IncrementalTranscriptProjection.swift	HydrangeaMesh
Sources/NucleicCore/Intelligence.swift	HydrangeaMesh
Sources/NucleicCore/IntelligenceRouting.swift	HydrangeaMesh
Sources/NucleicCore/IntelligenceVocabulary.swift	HydrangeaMesh
Sources/NucleicCore/KeychainOwnedAccess.swift	HydrangeaMesh
Sources/NucleicCore/Knowledge/KnowledgeGraphLayout.swift	HydrangeaContinuity
Sources/NucleicCore/Knowledge/KnowledgeStoreManager.swift	HydrangeaMesh
Sources/NucleicCore/Knowledge/KnowledgeTypes.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicCore/LinuxSecretStore.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/LinuxSupport.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/LiveViews/AppStore+LiveViews.swift	HydrangeaMesh
Sources/NucleicCore/LiveViews/FilesViewProducer.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/LiveViews/HydrashellFeed.swift	HydrangeaMesh
Sources/NucleicCore/LiveViews/NucleicLiveViewService.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/LiveViews/RemoteVMScreenFeed.swift	HydrangeaMesh
Sources/NucleicCore/LiveViews/ShellViewProducer.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/LiveViews/TerminalHost.swift	HydrangeaMesh
Sources/NucleicCore/LiveViews/TerminalViewProducer.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/LiveViews/VMScreenProducer.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/MCP/MCPLaunchSpec.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MCP/MCPSecretStore.swift	HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMAgentClient.swift	HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+Computer.swift	HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+ComputerAgent.swift	HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+ConsentGrant.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+GitCredentials.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+HostPaths.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+MDMPolicyPass.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+PolicyGrants.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+Provision.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+QuietNotifications.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+Readiness.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine+ShellDrain.swift	HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMEngine.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMExecChannel.swift	HydrangeaMesh
Sources/NucleicCore/MacVM/MacVMManager.swift	HydrangeaMesh
Sources/NucleicCore/NucleicAppCommandDispatcher.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/NucleicHeadless.swift	HydrangeaMesh
Sources/NucleicCore/NucleicPaths.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/NvrsionReleaseGovernor.swift	HydrangeaCore
Sources/NucleicCore/NvrsionTrunk.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Obsidian/ObsidianCLI.swift	HydrangeaMesh
Sources/NucleicCore/Obsidian/ObsidianEventStream.swift	HydrangeaMesh
Sources/NucleicCore/Obsidian/ObsidianKnowledgeSync.swift	HydrangeaMesh
Sources/NucleicCore/Obsidian/ObsidianManager.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Obsidian/ObsidianTypes.swift	HydrangeaMesh
Sources/NucleicCore/PendingNewChat.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicCore/Persistence/GRDBMetadataStore+Cast.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicCore/Persistence/GRDBMetadataStore+MeshDispatch.swift	HydrangeaMesh HydrangeaContinuity
Sources/NucleicCore/Persistence/GRDBMetadataStore.swift	HydrangeaCore HydrangeaTransfer HydrangeaNode
Sources/NucleicCore/Persistence/HydrangeaLegacyPersistenceAdapter.swift	HydrangeaMesh HydrangeaContinuity HydrangeaNode
Sources/NucleicCore/Persistence/HydrashellEventStore.swift	HydrangeaContinuity
Sources/NucleicCore/Persistence/SessionMetadataOwnershipPersistence.swift	HydrangeaNode
Sources/NucleicCore/Persistence/SessionMetadataStore.swift	HydrangeaCore HydrangeaTransfer HydrangeaNode
Sources/NucleicCore/Project.swift	HydrangeaMesh
Sources/NucleicCore/ProjectMisroute.swift	HydrangeaMesh
Sources/NucleicCore/ProtocolExports.swift	HydrangeaMesh
Sources/NucleicCore/ProviderAvailability.swift	HydrangeaMesh
Sources/NucleicCore/PurposeClassification.swift	HydrangeaMesh
Sources/NucleicCore/SandboxToolDisplay.swift	HydrangeaMesh
Sources/NucleicCore/Session.swift	HydrangeaMesh HydrangeaNode
Sources/NucleicCore/SessionActivity.swift	HydrangeaMesh
Sources/NucleicCore/SessionController.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer
Sources/NucleicCore/SessionDiagnosticReport.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/SessionTokenTally.swift	HydrangeaMesh
Sources/NucleicCore/SessionUIProjector.swift	HydrangeaMesh
Sources/NucleicCore/SidebarMeshStatus.swift	HydrangeaMesh
Sources/NucleicCore/StatusFeed.swift	HydrangeaMesh
Sources/NucleicCore/Storage/StorageDomain.swift	HydrangeaCore HydrangeaMesh HydrangeaNode
Sources/NucleicCore/StorageReclamation.swift	HydrangeaCore
Sources/NucleicCore/SubscriptionUsage.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Sync/CredentialLineage.swift	HydrangeaMesh
Sources/NucleicCore/Sync/CredentialProvider.swift	HydrangeaCore HydrangeaMesh HydrangeaNode
Sources/NucleicCore/Sync/DiscoveryDomainSetting.swift	HydrangeaMesh
Sources/NucleicCore/Sync/RemoteIntelligence.swift	HydrangeaMesh
Sources/NucleicCore/Sync/RunnerCredentialVault.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Sync/RunnerPoolClient.swift	HydrangeaMesh
Sources/NucleicCore/Todo.swift	HydrangeaMesh
Sources/NucleicCore/ToolSearchOutput.swift	HydrangeaMesh
Sources/NucleicCore/Transcript/TranscriptHeaderRewriter.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Transcript/TranscriptWriter+AppRenderIndex.swift	HydrangeaCore
Sources/NucleicCore/TranscriptRenderIndex.swift	HydrangeaCore
Sources/NucleicCore/Transfer/TransferGit.swift	HydrangeaMesh
Sources/NucleicCore/Windows/FilePermissions.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/Windows/NIOLocalSyncListener.swift	HydrangeaMesh
Sources/NucleicCore/Windows/WindowsEnvironment.swift	HydrangeaMesh
Sources/NucleicCore/Windows/WindowsSupport.swift	HydrangeaCore HydrangeaMesh
Sources/NucleicCore/WorktreeNecessity.swift	HydrangeaMesh
Sources/nucleic-hostd/Hostd.swift	HydrangeaCore HydrangeaMesh
Sources/nucleic-spike/Spike.swift	HydrangeaCore
Sources/nucleicd/Nucleicd.swift	HydrangeaCore HydrangeaMesh
Tests/NucleicAppTests/ComposerModelOverrideTests.swift	HydrangeaMesh
Tests/NucleicAppTests/HydrangeaFleetGateViewTests.swift	HydrangeaMesh HydrangeaNode
Tests/NucleicAppTests/HydrangeaFlowMapTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicAppTests/HydrangeaNetworkActivitySectionTests.swift	HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicAppTests/HydrangeaSettingsNodeStoreTests.swift	HydrangeaNode
Tests/NucleicAppTests/HydrangeaStoreViewerRootLanesTests.swift	HydrangeaCore HydrangeaMesh
Tests/NucleicAppTests/WorkerProgressTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/AgentLoginCoordinatorTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/AppStoreHydrangeaNodeLifecycleTests.swift	HydrangeaCore HydrangeaMesh HydrangeaMirror HydrangeaNode
Tests/NucleicCoreTests/AppStoreHydrangeaPersistenceTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaNode
Tests/NucleicCoreTests/AppStoreMeshDispatchOfferTests.swift	HydrangeaCore HydrangeaMesh HydrangeaNode
Tests/NucleicCoreTests/AppStoreMeshDispatchPendingTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/AppStoreMeshRefLeaseTests.swift	HydrangeaCore HydrangeaMesh
Tests/NucleicCoreTests/AppStoreProjectMaterializationTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/AppStoreProjectionPublicationTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/AppStoreProjectionViewerTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/AppStoreSyncBridgeTests.swift	HydrangeaCore HydrangeaMesh HydrangeaTransfer
Tests/NucleicCoreTests/AppStoreTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaNode
Tests/NucleicCoreTests/CastStoreTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/CloudPurposeClassifierTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/ConversationCompactionTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/CredentialMeshTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/DelegatedIntelligenceTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/EnvironmentProfileTests.swift	HydrangeaMesh HydrangeaNode
Tests/NucleicCoreTests/FilesLiveViewTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/GRDBMetadataStoreTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaNode
Tests/NucleicCoreTests/GitHubPublishGateTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/GitPublishGateTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/GrokAuthFileTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/GrokOAuthTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/HydrangeaDispatchConstructionTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/HydrangeaDispatchInboundPolicyTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/HydrangeaGateProjectionTests.swift	HydrangeaCore
Tests/NucleicCoreTests/HydrangeaLegacyPersistenceAdapterTests.swift	HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/HydrangeaMaterializationMacVerticalSliceTests.swift	HydrangeaCore HydrangeaMesh
Tests/NucleicCoreTests/HydrangeaMaterializationProgressMeterTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/HydrangeaMeshViewerDataSourceTests.swift	HydrangeaMesh HydrangeaContinuity HydrangeaTransfer
Tests/NucleicCoreTests/HydrangeaNetworkActivityFoldTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaNode
Tests/NucleicCoreTests/HydrangeaNetworkActivityTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/HydrangeaNodeLifecycleTestSupport.swift	HydrangeaCore HydrangeaMesh HydrangeaTransfer HydrangeaNode
Tests/NucleicCoreTests/HydrangeaPersistenceGRDBRoundTripTests.swift	HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/HydrangeaProvisionRedrainTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/HydrangeaSecretStoreIntegrationTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/IntelligenceRoutingTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/KnowledgeExposureTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/KnowledgeStoreTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/KnowledgeWiringTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/LockDenialWordingTests.swift	HydrangeaCore
Tests/NucleicCoreTests/LockLifecycleLeakTests.swift	HydrangeaCore
Tests/NucleicCoreTests/LockManagerTests.swift	HydrangeaCore
Tests/NucleicCoreTests/MCPConfigImporterTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/MCPSecretStoreTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/MacToMacPairingEndToEndTests.swift	HydrangeaMesh HydrangeaTransfer HydrangeaNode
Tests/NucleicCoreTests/MacVMTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/ManagedGitSyncTests.swift	HydrangeaCore HydrangeaMesh HydrangeaNode
Tests/NucleicCoreTests/MeshDiagnosticsTests.swift	HydrangeaContinuity
Tests/NucleicCoreTests/MeshDispatchCloudflaredAdoptionTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/MeshDispatchGRDBUpgradeRoundTripTests.swift	HydrangeaContinuity
Tests/NucleicCoreTests/MeshDispatchRebalanceTests.swift	HydrangeaMesh HydrangeaTransfer
Tests/NucleicCoreTests/MeshGraphTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/MeshMessagingTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/MeshUnifiedSidebarTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/NotificationDoNotDisturbTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/ObsidianCoreTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/ObsidianKnowledgeSyncTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/ObsidianMCPTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/OrchestraSupervisorModelTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/OrchestraWorkerModelReservationTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/PeerTransferChannelTests.swift	HydrangeaCore HydrangeaMesh HydrangeaContinuity HydrangeaTransfer
Tests/NucleicCoreTests/ProjectConvergenceFollowerTests.swift	HydrangeaCore HydrangeaMesh
Tests/NucleicCoreTests/PromptPurposeClassifierTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/ProviderCredentialSyncTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/PullRequestGuidanceTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/PushRelayTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/RemoteChatStartTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/RemoteIntelligenceSyncTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/RemoteProcessStallTests.swift	HydrangeaMesh HydrangeaNode
Tests/NucleicCoreTests/RemoteSessionRoutingTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/RemoteTranscriptWorktreeRootTests.swift	HydrangeaMesh HydrangeaContinuity
Tests/NucleicCoreTests/ResuscitationLoopbackTests.swift	HydrangeaCore HydrangeaMesh HydrangeaMirror HydrangeaNode
Tests/NucleicCoreTests/ResuscitationOptOutTests.swift	HydrangeaMesh HydrangeaContinuity HydrangeaTransfer HydrangeaNode
Tests/NucleicCoreTests/SandboxToolDisplayTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/SessionActivityTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/SessionControllerTests.swift	HydrangeaCore
Tests/NucleicCoreTests/SessionUIProjectorTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/ShellLiveViewTests.swift	HydrangeaMesh HydrangeaNode
Tests/NucleicCoreTests/SubscriptionUsageTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/Support.swift	HydrangeaMesh HydrangeaContinuity HydrangeaNode
Tests/NucleicCoreTests/TerminalHostTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/TranscriptRenderIndexTests.swift	HydrangeaCore
Tests/NucleicCoreTests/TranscriptTests.swift	HydrangeaCore
Tests/NucleicCoreTests/TransferGitTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/TranslationProxyIntegrationTests.swift	HydrangeaCore
Tests/NucleicCoreTests/UnifiedProjectionEndToEndTests.swift	HydrangeaMesh HydrangeaContinuity HydrangeaTransfer
Tests/NucleicCoreTests/WorkerTokenTallyTests.swift	HydrangeaMesh
Tests/NucleicCoreTests/WorktreeManagerTests.swift	HydrangeaCore
Tests/NucleicCoreTests/WorktreeNecessityTests.swift	HydrangeaMesh
```
<!-- appendix-c-end -->

### Appendix D: Appendix C files with Darwin-only regions (46)

These files contain `#if canImport(Security|Network|Darwin|AppKit|os|CryptoKit|Containerization|Virtualization)`
or `#if os(macOS)`. Only the macOS VM compile (§8.2) checks them.

- `Sources/NucleicCore/` (10): `AppStore+EnvironmentProfile.swift`, `AppStore+HydrangeaGate.swift`, `AppStore.swift`, `ControlAuth.swift`, `KeychainOwnedAccess.swift`, `LinuxSecretStore.swift`, `LinuxSupport.swift`, `NucleicHeadless.swift`, `NvrsionTrunk.swift`, `SubscriptionUsage.swift`
- `Sources/NucleicCore/Claude/` (4): `ClaudeCodeBackend.swift`, `ClaudeLoginKeychain.swift`, `ClaudeOAuth.swift`, `MCPApprovalServer.swift`
- `Sources/NucleicCore/Codex/` (1): `CodexCredentialBroker.swift`
- `Sources/NucleicCore/Container/` (3): `CommandInterceptor.swift`, `ContainerManager.swift`, `HydrangeaGateCoordinator.swift`
- `Sources/NucleicCore/Git/` (1): `GitHubCredentials.swift`
- `Sources/NucleicCore/Grok/` (1): `GrokAuthFile.swift`
- `Sources/NucleicCore/LiveViews/` (6): `AppStore+LiveViews.swift`, `FilesViewProducer.swift`, `NucleicLiveViewService.swift`, `TerminalHost.swift`, `TerminalViewProducer.swift`, `VMScreenProducer.swift`
- `Sources/NucleicCore/MCP/` (1): `MCPLaunchSpec.swift`
- `Sources/NucleicCore/Obsidian/` (3): `ObsidianEventStream.swift`, `ObsidianKnowledgeSync.swift`, `ObsidianManager.swift`
- `Sources/NucleicCore/Storage/` (1): `StorageDomain.swift`
- `Sources/NucleicCore/Sync/` (2): `CredentialProvider.swift`, `RunnerCredentialVault.swift`
- `Tests/NucleicAppTests/` (1): `HydrangeaStoreViewerRootLanesTests.swift`
- `Tests/NucleicCoreTests/` (12): `AppStoreMeshDispatchOfferTests.swift`, `CredentialMeshTests.swift`, `GrokOAuthTests.swift`, `HydrangeaMaterializationMacVerticalSliceTests.swift`, `HydrangeaNodeLifecycleTestSupport.swift`, `HydrangeaPersistenceGRDBRoundTripTests.swift`, `HydrangeaProvisionRedrainTests.swift`, `HydrangeaSecretStoreIntegrationTests.swift`, `ManagedGitSyncTests.swift`, `ProviderCredentialSyncTests.swift`, `TerminalHostTests.swift`, `TranslationProxyIntegrationTests.swift`

### Appendix E: deletion list as last generated (359 paths)

This is the §4.1 script's output on the working tree at the time of writing. It already includes
the F5 drill twins (`Node/Drills`, `NucleicProtocol/Drills`) and the pre-flight items
`JSONValueDecoder.swift`, `HydrangeaChunkerTests.swift` and `HydrangeaExpectations.swift`, which
were being mapped at that moment. Regenerate it, then diff.

- `Sources/HydrangeaProjectionStore/` (4): `HydrangeaProjectionDerivation.swift`, `HydrangeaProjectionStore.swift`, `HydrangeaProjectionTypes.swift`, `HydrangeaSessionContentStore.swift`
- `Sources/NucleicCore/Cast/` (10): `CastPersistence.swift`, `FileMeshDispatchStore.swift`, `HydrangeaImportMarkerStore.swift`, `HydrangeaSessionMirror.swift`, `MeshDebugLog.swift`, `MeshDiagnostics.swift`, `MeshDispatchImporter.swift`, `MeshDispatchQueue.swift`, `MeshGraph.swift`, `MeshMessaging.swift`
- `Sources/NucleicCore/Git/` (1): `HydrangeaGitWorktreeStateProbe.swift`
- `Sources/NucleicCore/Hydrangea/` (20): `HydrangeaCadence.swift`, `HydrangeaCrypto.swift`, `HydrangeaEvictionPlanner.swift`, `HydrangeaHoldingLedger.swift`, `HydrangeaKeyCustody.swift`, `HydrangeaLockFence.swift`, `HydrangeaLockLedger.swift`, `HydrangeaLockManager.swift`, `HydrangeaManifest.swift`, `HydrangeaPayload.swift`, `HydrangeaPlacement.swift`, `HydrangeaProjectKeyBundleStore.swift`, `HydrangeaProjectMaterialization.swift`, `HydrangeaProjectMutationFence.swift`, `HydrangeaRestore.swift`, `HydrangeaService.swift`, `HydrangeaShardStore.swift`, `HydrangeaSnapshotter.swift`, `HydrangeaStoragePolicy.swift`, `HydrangeaSyncCoordinator.swift`
- `Sources/NucleicCore/Mirror/` (2): `TranscriptMirrorStore.swift`, `TranscriptSyncCoordinator.swift`
- `Sources/NucleicCore/Node/Client/` (7): `HydrangeaClientCorrelation.swift`, `HydrangeaClientHandlers.swift`, `HydrangeaClientLease.swift`, `HydrangeaClientLifecycle.swift`, `HydrangeaClientMembership.swift`, `HydrangeaClientRuntime.swift`, `HydrangeaMirrorPolicy.swift`
- `Sources/NucleicCore/Node/Dispatch/` (3): `HydrangeaNodeDispatch.swift`, `HydrangeaNodePresence.swift`, `HydrangeaNodeRebalance.swift`
- `Sources/NucleicCore/Node/Drills/` (5): `HydrangeaDrillClock.swift`, `HydrangeaDrillController.swift`, `HydrangeaDrillOptions.swift`, `HydrangeaDrillReport.swift`, `HydrangeaSimulatedConditionSource.swift`
- `Sources/NucleicCore/Node/Durability/` (2): `HydrangeaDurabilityRuntime.swift`, `HydrangeaReplicationProducer.swift`
- `Sources/NucleicCore/Node/` (11): `HydrangeaAppMessageDelegate.swift`, `HydrangeaCredentialDelegate.swift`, `HydrangeaDispatchDelegate.swift`, `HydrangeaDurabilityDataSource.swift`, `HydrangeaHostDelegate.swift`, `HydrangeaLiveViewDelegate.swift`, `HydrangeaNode.swift`, `HydrangeaNodeClient.swift`, `HydrangeaNodeConfiguration.swift`, `HydrangeaNodeDiagnostics.swift`, `HydrangeaNodePairing.swift`
- `Sources/NucleicCore/Node/Lock/` (3): `HydrangeaLockAuthority.swift`, `HydrangeaLockAuthorityWire.swift`, `HydrangeaLockContext.swift`
- `Sources/NucleicCore/Node/Persistence/` (7): `FileHydrangeaDocumentStore.swift`, `HydrangeaLegacyPersistencePort.swift`, `HydrangeaNodeSettings.swift`, `HydrangeaPersistenceCoordinator.swift`, `HydrangeaPersistenceModels.swift`, `HydrangeaStartupGates.swift`, `HydrangeaStoreLocation.swift`
- `Sources/NucleicCore/Node/Resuscitation/` (5): `HydrangeaRelayPresenceProbe.swift`, `HydrangeaResuscitationLedger.swift`, `HydrangeaSessionFence.swift`, `HydrangeaSessionOwnershipPersistence.swift`, `HydrangeaSessionResuscitator.swift`
- `Sources/NucleicCore/Node/Server/` (5): `HydrangeaMirrorServing.swift`, `HydrangeaNodeTransferMirrorSource.swift`, `HydrangeaServerBridgeAdapter.swift`, `HydrangeaServerLifecycle.swift`, `HydrangeaTransportManager.swift`
- `Sources/NucleicCore/` (5): `NotificationDoNotDisturb.swift`, `PortableLogging.swift`, `SecretFile.swift`, `SecretStore.swift`, `SerialQueueExecutor.swift`
- `Sources/NucleicCore/Sync/` (25): `ConnectionHandler.swift`, `CredentialTombstoneStore.swift`, `FilePairedDeviceStore.swift`, `HostIdentityStore.swift`, `HydrangeaRendezvousRuntime.swift`, `LANAddress.swift`, `LANBrowser.swift`, `LANTransport.swift`, `LiveViewMux.swift`, `MeshIntelligence.swift`, `MeshPathMonitor.swift`, `MeshRosterMerge.swift`, `PairedDeviceStore.swift`, `PeerClient.swift`, `PeerConnectionCandidatePlanner.swift`, `PeerDialer.swift`, `PeerDiscovery.swift`, `PushRelayClient.swift`, `RelayAccess.swift`, `RelayListener.swift`, `SyncHost.swift`, `SyncHostBridge.swift`, `SyncTransport.swift`, `TailnetTransport.swift`, `WideAreaDiscovery.swift`
- `Sources/NucleicCore/Transcript/` (3): `SessionHeader.swift`, `TranscriptReader.swift`, `TranscriptWriter.swift`
- `Sources/NucleicCore/Transfer/` (12): `HydrangeaTransferClaimAuthority.swift`, `HydrangeaTransferDTOs.swift`, `HydrangeaTransferEngine.swift`, `HydrangeaTransferPayloadDelegate.swift`, `HydrangeaTransferPersistence.swift`, `SessionCopy.swift`, `SessionTransferCoordinator.swift`, `SessionTransferImporter.swift`, `SessionTransferLock.swift`, `TransferChannel.swift`, `TransferClassifier.swift`, `TransferRepository.swift`
- `Sources/NucleicProtocol/` (19): `ActivityScale.swift`, `ActivityShading.swift`, `AgentEvent.swift`, `Approval.swift`, `AskUserQuestion.swift`, `CodexUsage.swift`, `CoreIdentifiers.swift`, `ExitPlanMode.swift`, `GrokUsage.swift`, `JSONValue.swift`, `JSONValueDecoder.swift`, `LockDigest.swift`, `PlanReview.swift`, `QueuedMessage.swift`, `QuotaDuration.swift`, `StreakState.swift`, `SubscriptionPlan.swift`, `TokenCount.swift`, `WindowsEnvironment.swift`
- `Sources/NucleicProtocol/CBOR/` (4): `CBORDecoder.swift`, `CBOREncoder.swift`, `CBORValue.swift`, `WireFraming.swift`
- `Sources/NucleicProtocol/Drills/` (3): `HydrangeaDrillConditionOverlay.swift`, `HydrangeaDrillScenario.swift`, `HydrangeaDrillScenarioCodec.swift`
- `Sources/NucleicProtocol/Intelligence/` (2): `IntelligenceSliderMath.swift`, `PromptPurpose.swift`
- `Sources/NucleicProtocol/Noise/` (3): `NoiseHandshake.swift`, `NoisePrimitives.swift`, `SecureChannel.swift`
- `Sources/NucleicProtocol/Sync/` (38): `AgentLoginMessages.swift`, `CastLedger.swift`, `CastMessages.swift`, `CredentialFreshness.swift`, `Dashboard.swift`, `FrameChannel.swift`, `Handshake.swift`, `HydrangeaMessages.swift`, `HydrangeaRendezvous.swift`, `IntelligenceCatalog.swift`, `IntelligenceDelegation.swift`, `LiveActivity.swift`, `LiveViewClient.swift`, `LiveViewMessages.swift`, `MeshCastChannels.swift`, `MeshDispatch.swift`, `MessageEnvelope.swift`, `ModelCatalog.swift`, `ModelOutput.swift`, `NIOClientFrameChannel.swift`, `PeerTypes.swift`, `ProtocolJSON.swift`, `RelayEnrollment.swift`, `RelayEnvelope.swift`, `RelayTransport.swift`, `ReleaseChannel.swift`, `RunnerMessages.swift`, `SealedCredential.swift`, `SessionOwnership.swift`, `StatusProjections.swift`, `SyncClient.swift`, `SyncTransportHint.swift`, `SyncedSettings.swift`, `ToolSummarySync.swift`, `TranscriptSyncMessages.swift`, `TransferMessages.swift`, `WireDialect.swift`, `WireMessages.swift`
- `Sources/NucleicProtocol/Sync/Direct/` (8): `DirectCandidates.swift`, `DirectSocketShim.swift`, `DirectUpgrade.swift`, `MultipathFrameChannel.swift`, `PunchEngine.swift`, `RUDPFrameChannel.swift`, `StunClient.swift`, `UDPSocket.swift`
- `Sources/NucleicProtocol/Telemetry/` (1): `Heartbeat.swift`
- `Sources/NucleicTailnet/` (4): `FDFrameChannel.swift`, `TailnetListener.swift`, `TailnetNode.swift`, `TailnetSupport.swift`
- `Tests/HydrangeaProjectionStoreTests/` (4): `HydrangeaProjectionStoreFixtures.swift`, `HydrangeaProjectionStoreTests.swift`, `HydrangeaProjectionTreeTests.swift`, `HydrangeaSessionContentStoreTests.swift`
- `Tests/NucleicCoreTests/` (31): `CastSyncTests.swift`, `CompositeSyncListenerTests.swift`, `ContinuityDTOCodingTests.swift`, `DirectStartChatSyncTests.swift`, `FilePairedDeviceStoreTests.swift`, `HydrangeaRendezvousRuntimeTests.swift`, `HydrangeaTransferClaimRaceTests.swift`, `HydrangeaTransferDTOCodingTests.swift`, `HydrangeaWireLoopbackTests.swift`, `LANAddressTests.swift`, `LiveViewSyncTests.swift`, `MeshDiagnosticsLogTests.swift`, `MeshDispatchDualWriteTests.swift`, `MeshDispatchImporterTests.swift`, `MeshDispatchStoreTests.swift`, `MeshDispatchSyncTests.swift`, `MeshDispatchUpgradeRoundTripTests.swift`, `MeshGraphBuildTests.swift`, `MeshIntelligenceQueueTests.swift`, `MeshRosterMergeTests.swift`, `PeerClientTests.swift`, `PeerDiscoveryTests.swift`, `RelayListenerTests.swift`, `SessionTransferTests.swift`, `SyncHostLivenessTests.swift`, `SyncHostReconnectNudgeTests.swift`, `SyncHostTests.swift`, `SyncTestSupport.swift`, `SyncTransportSettingTests.swift`, `TranscriptMirrorTests.swift`, `TransferRepositoryTests.swift`
- `Tests/NucleicHydrangeaTests/` (27): `HydrangeaCadenceTests.swift`, `HydrangeaChunkerTests.swift`, `HydrangeaCryptoTests.swift`, `HydrangeaDurabilityEscrowTests.swift`, `HydrangeaEvictionPlannerTests.swift`, `HydrangeaExpectations.swift`, `HydrangeaHoldingLedgerTests.swift`, `HydrangeaKeyCustodyTests.swift`, `HydrangeaLockFenceTests.swift`, `HydrangeaLockLedgerTests.swift`, `HydrangeaManifestTests.swift`, `HydrangeaPlacementTests.swift`, `HydrangeaProjectKeyBundleStoreTests.swift`, `HydrangeaProjectMaterializationTests.swift`, `HydrangeaServiceRestoreTests.swift`, `HydrangeaServiceTests.swift`, `HydrangeaShardStoreEvictionTests.swift`, `HydrangeaShardStoreTests.swift`, `HydrangeaSnapshotRestoreTests.swift`, `HydrangeaStorageBudgetTests.swift`, `HydrangeaStorageModeLoopbackSupport.swift`, `HydrangeaStorageModeLoopbackTests.swift`, `HydrangeaStoragePolicyTests.swift`, `HydrangeaStoreSnapshotTests.swift`, `HydrangeaSyncCoordinatorAdmissionTests.swift`, `HydrangeaSyncCoordinatorTests.swift`, `SecretStoreTests.swift`
- `Tests/NucleicHydrangeaTests/Node/Drills/` (5): `HydrangeaDrillControllerTests.swift`, `HydrangeaDrillFailoverPolicies.swift`, `HydrangeaDrillNodeRunner.swift`, `HydrangeaDrillScenarioCodecTests.swift`, `HydrangeaDrillScenarioLibraryTests.swift`
- `Tests/NucleicHydrangeaTests/Node/Drills/Scenarios/Codec/` (1): `every-kind.json`
- `Tests/NucleicHydrangeaTests/Node/Drills/Scenarios/` (6): `asleep-in-bag.json`, `battery-lies.json`, `lan-blip-false-positive.json`, `observer-partition.json`, `sub-second-path-takeover.json`, `sudden-death.json`
- `Tests/NucleicHydrangeaTests/Node/Fixtures/Persistence/` (2): `phase6-import-markers.json`, `phase7-import-markers.json`
- `Tests/NucleicHydrangeaTests/Node/` (35): `HydrangeaDispatchSeamTests.swift`, `HydrangeaDurabilityEscrowSeamTests.swift`, `HydrangeaDurabilityPolicyTests.swift`, `HydrangeaIdentitySecretImportTests.swift`, `HydrangeaManualReclamationPortTests.swift`, `HydrangeaNodeClientRaceTests.swift`, `HydrangeaNodeCorrelationRaceTests.swift`, `HydrangeaNodeDTOCodingTests.swift`, `HydrangeaNodeEvictionPassTests.swift`, `HydrangeaNodeHostScopeTests.swift`, `HydrangeaNodeLockAuthorityRaceTests.swift`, `HydrangeaNodeLockAuthorityTests.swift`, `HydrangeaNodeOutboundPairingRaceTests.swift`, `HydrangeaNodePairingTests.swift`, `HydrangeaNodePairingViabilityTests.swift`, `HydrangeaNodeProfileTests.swift`, `HydrangeaNodeRebuildTests.swift`, `HydrangeaNodeReplicationProducerRaceTests.swift`, `HydrangeaNodeServerTests.swift`, `HydrangeaNodeStorageAdvertisementTests.swift`, `HydrangeaNodeTestSupport.swift`, `HydrangeaPairedDeviceImportTests.swift`, `HydrangeaPersistenceDocumentStoreTests.swift`, `HydrangeaPersistenceDualWriteTests.swift`, `HydrangeaPersistenceStartupGateTests.swift`, `HydrangeaPersistenceUpgradeRoundTripTests.swift`, `HydrangeaRebalanceTests.swift`, `HydrangeaRelayPresenceProbeTests.swift`, `HydrangeaRendezvousRevocationTests.swift`, `HydrangeaResuscitationLedgerTests.swift`, `HydrangeaSessionAttributionTests.swift`, `HydrangeaSessionFenceTests.swift`, `HydrangeaSessionResuscitatorTests.swift`, `HydrangeaSettingsDTOCodingTests.swift`, `HydrangeaStoreLocationTests.swift`
- `Tests/NucleicProtocolTests/` (36): `ActivityScaleTests.swift`, `ActivityShadingTests.swift`, `AgentLoginMessageTests.swift`, `CBORTests.swift`, `CastWireTests.swift`, `CodexUsageTests.swift`, `ComposerTypingTests.swift`, `CoreTypesTests.swift`, `DirectUpgradeLoopbackTests.swift`, `GrokUsageTests.swift`, `HeartbeatTests.swift`, `HydrangeaRendezvousTests.swift`, `HydrangeaWireTests.swift`, `IntelligenceCatalogTests.swift`, `LiveActivitySnapshotTests.swift`, `LockDigestTests.swift`, `MeshDispatchScorerTests.swift`, `ModelOutputTests.swift`, `MultipathChannelTests.swift`, `NoiseTests.swift`, `PairingPayloadTransportTests.swift`, `PeerTypesTests.swift`, `ProtocolABIFixtureTests.swift`, `ProtocolJSONTests.swift`, `ProtocolProjectionVectorTests.swift`, `PunchEngineTests.swift`, `RUDPTests.swift`, `RelayEnrollmentTests.swift`, `RelayEnvelopeTests.swift`, `RelayTransportTests.swift`, `RunnerMessagesTests.swift`, `SessionOwnershipTests.swift`, `StreakStateTests.swift`, `StunTests.swift`, `TranscriptSyncWireTests.swift`, `WireMessageTests.swift`
