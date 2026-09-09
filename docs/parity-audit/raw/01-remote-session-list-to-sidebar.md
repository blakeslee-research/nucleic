<!-- Raw worker report captured 2026-09-03 by the supervising session. Read-only source material for docs/UI_PARITY_AUDIT.md; line numbers are as of commit ade56ce61 on dev. -->

# Audit: Mac B's Orchestra workers appear as top-level sidebar rows on Mac A

**Root cause, one line:** the worker marker is not on the wire at all, and `SessionSummary.init(wire:hostID:)` hard-codes it to `nil` — so `isWorker` is structurally `false` for every mirrored peer row, and the sidebar's (correct, unbranched) `!$0.isWorker` filter has nothing to test.

```swift
// Sources/NucleicCore/AppStore.swift:426-430   ← the bug
self.hostID = hostID
self.spawnedBySessionID = nil
self.rootSpawnedBySessionID = nil
self.orchestraSequence = nil
self.orchestraBatch = nil
```

**One premise correction up front:** the task brief says the session DTO lives in `Sources/NucleicProtocol/Sync/Dashboard.swift`. It does not. That file (362 lines, read in full) holds only `DashboardCounts`, `ActivityDay`, `WireProject` (:69), `WireTodo` (:130), `DashboardSnapshot` (:160), `StartChatRequest` (:219), `WireChatStarted` (:342), `CaptureTodoRequest` (:355) — no session summary, no worker marker. The wire session DTO is `NucleicProtocol.SessionSummary` at **`Sources/NucleicProtocol/Sync/WireMessages.swift:691`**. Everything below is against that file.

---

## 1. The full path: Mac B's session list → Mac A's sidebar

### Emit (owner = Mac B)

| step | site |
|---|---|
| Build the publishable list | `AppStore.sessionSummaries()` — `AppStore.swift:20368-20389` |
| Per-session DTO construction | `AppStore.wireSummary(for:pendingApprovals:)` — `AppStore.swift:19192-19230` |
| Bulk reply to a pull | `ConnectionHandler.swift:481-482` — `case .listSessions: send(.sessionList(await bridge.sessionSummaries()))`; also `:1082-1085` |
| Incremental push | `broadcast(.sessionUpdated(...))` at `AppStore.swift:5545, 11513, 12942, 13002, 13035, 13821, 15450, 17029, 17603, 19931, 20240, 20937, 20974, 21044, 23067` |

`sessionSummaries()` (:20368-20389) filters on exactly three things: membership in `activeProjectIDs`, `sessionIsTransferClaimed` (:20374), and `isEphemeral` (:20376). **There is no worker filter on the emit side** — Mac B publishes its Orchestra workers like any other chat. `wireSummary(for:)` (:19192-19230) likewise never writes a worker marker, because the DTO has no field for one.

### Wire messages

`Sources/NucleicProtocol/Sync/MessageEnvelope.swift`:
- `case sessionList([SessionSummary])` — :270
- `case sessionUpdated(SessionSummary)` — :275
- coding at :939, :944, :1065-1066, :1075-1076; JSON tags at `ProtocolJSON.swift:182, :187`

### The wire DTO — every field

`NucleicProtocol.SessionSummary`, `WireMessages.swift:691-873`. All 31 stored properties, in declaration order:

`sessionID` (:692) · `projectID: String` (:693) · `projectName` (:694) · `backend: BackendID` (:695) · `status: SessionStatus` (:696) · `disposition: TurnDisposition?` (:698) · `title` (:699) · `branch: String` (:700) · `lastSeq: UInt64` (:701) · `revertEpoch: UInt64?` (:707) · `diffStat: DiffStat?` (:708) · `pendingApprovalCount: Int` (:709) · `pendingQuestionCount: Int?` (:715) · `firstApprovalID: ApprovalID?` (:720) · `firstApprovalIsHighRisk: Bool?` (:724) · `favorite: Bool` (:725) · `archived: Bool` (:726) · `queuedMessage: String?` (:731) · `queuedMessages: [QueuedMessage]` (:735) · `model: String?` (:738) · `effort: String?` (:739) · `routedLevel: Int?` (:751) · `routedPurpose: String?` (:752) · `auto: Bool` (:755) · `autoShip: Bool` (:756) · `shipBranch: String?` (:758) · `contextInputTokens: Int?` (:761) · `updatedAt: Date` (:762) · `lastUserMessageAt: Date?` (:768) · `movedTo: MovedDestination?` (:772, type at :661) · `arrivedFrom: ArrivedFrom?` (:776, type at :678).

`CodingKeys` at :827-836 enumerates exactly those and nothing more. Extensions `isTurnDone` (:880) and `isQuiescent` (:893).

**Absent from the DTO:** `spawnedBySessionID`, `rootSpawnedBySessionID`, `orchestraSequence`, `orchestraBatch`, `workerApprovalCount`, `workerQuestionCount`, `workerAttentionCount`, `keywords`, `unseenCompletion`, `completionAcknowledgedAt`, `lastEventWasAutoship`, `autoShipFailed`, `autoShipConflict`, `createdAt`, `worktreePath`.

I diffed `WireMessages.swift:691-900` against `hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift` — **byte-identical twin**, as `tools/hydrangea-convergence/check.py:84` requires (`Sync/Dashboard.swift` is pinned at :47).

### Receive (viewer = Mac A)

- Bridge alias: `SyncHostBridge.swift:474` — `public typealias WireSessionSummary = NucleicProtocol.SessionSummary`; bridge events `.sessionUpdated` (:482), `.sessionList` (:486).
- `PeerClient.swift:1514-1523` handles both messages and writes the list **verbatim, un-mapped** onto `PeerPresence.sessions: [WireSessionSummary]` (`PeerClient.swift:227`; doc :223-226 — *"The peer Mac's live session list (mesh session sync) … cleared the moment the connection drops"*). Cleared on disconnect at `:1301` (`$0.sessions = []`).
- The list is requested at `PeerClient.swift:1376` (hello bootstrap) and `:628` (tailnet-survivor authoritative re-pull).

### Fold into the store

`AppStore.meshPeers: [PeerClient.PeerPresence]` — `AppStore.swift:1968` (with a `didSet`). There is **no eager mapping into `summaries`**; the mapping is lazy, per read, in:

```swift
// AppStore.swift:10730-10756
func sessionPool(of project: ProjectSummary) -> [SessionSummary]
```
- local branch: local `summaries` for the project, **plus** matching peer chats folded in wearing a globe — `row.foldedHostLabel = meshHostLabel(peer.deviceID)` at :10744, rows built via `SessionSummary(wire:hostID:)`
- remote branch: `peer.sessions` mapped wholesale at :10753-10755, same initializer

Supporting: `localProjectID(forPeerProject:on:named:)` :2158-2167 · `sidebarProjects` :2049-2086 · `foldedCloudSessions` :10762 / `foldedCloudRow` :10781-10785 · `remoteSummaries()` :10933-10943 · `sidebarCollapsedRows` :10711-10725.

### Sidebar consumption

`Sources/NucleicApp/RootView.swift`:
- `projectTree` :669-768 → `store.summaries(for: project)` **:701**, `store.archivedSummaries(for: project)` :702, `ForEach(..., id: \.sidebarRowID)` :724 / :758
- `sessionsTab` :510-564 → `store.recentSummaries()` :512, `ForEach(..., id: \.recentsRowID)` :552
- `sessionRow(_:)` :1355-1454; `SessionRow` :1620-1831

---

## 2. The hide predicate, and why it doesn't fire

The predicate is `!$0.isWorker`, and there is exactly one definition of `isWorker`:

```swift
// AppStore.swift:461
public var isWorker: Bool { spawnedBySessionID != nil }
```

Every sidebar-facing collection applies it uniformly:

```swift
// AppStore.swift:10674-10677
public func summaries(for projectID: ProjectID) -> [SessionSummary] {
    Self.sidebarOrder(
        summaries.filter { $0.projectID == projectID && !$0.archived && !$0.isWorker })
}

// AppStore.swift:10684-10686   ← the one the unified sidebar actually calls
public func summaries(for project: ProjectSummary) -> [SessionSummary] {
    Self.sidebarOrder(sessionPool(of: project).filter { !$0.archived && !$0.isWorker })
}
```
plus `archivedSummaries` :10903 / :10910, `recentSummaries()` :10920, `recentCount()` :10951, and `announcesCue(for:)` :10716-10718 (`!summary.isWorker`).

**Answering the brief's three-way question directly:**

- *Is `spawnedBySessionID` absent from the wire DTO?* — **Yes.** `WireMessages.swift:827-836` has no such key; the field does not exist on the DTO at all, so it cannot ride even if a publisher wanted it to.
- *Is it dropped in the fold?* — **Yes, additionally and explicitly.** `AppStore.swift:427-430` assigns `nil` to `spawnedBySessionID`, `rootSpawnedBySessionID`, `orchestraSequence`, `orchestraBatch`. The doc comment on the property says so outright: *"Not carried on the wire, so a remote summary always reads `nil` (see the Mesh caveat)"* (`AppStore.swift:335-338`; the same caveat on `Session.swift:87`).
- *Does the sidebar branch on remote-ness first?* — **No.** `summaries(for project:)` is deliberately origin-blind ("Same shape, same comparator, either origin" — doc at :10678-10683). The filter is correct; its input is lossy.

Contrast the local path, which preserves the marker:

```swift
// AppStore.swift:357-389, init(_ session: Session, ...)
self.hostID = nil
self.spawnedBySessionID = session.spawnedBySessionID
self.rootSpawnedBySessionID = session.rootSpawnedBySessionID
self.orchestraSequence = session.orchestraSequence
self.orchestraBatch = session.orchestraBatch
```

So: **two initializers, one lossy.** Local workers are filtered out; mirrored workers are indistinguishable from ordinary chats and render as top-level rows.

---

## 3. Field survival table

Rows are the *local* `SessionSummary`'s stored properties (`AppStore.swift:252-355`), plus wire fields with no local summary counterpart. "Consumed by UI on remote" is per `SessionRow` (`RootView.swift:1620-1831`) and `sessionRow(_:)` (:1355-1454).

| field | on wire? | folded into local model? | consumed by UI on remote? |
|---|---|---|---|
| `id` / `sessionID` | ✅ :692 | ✅ :403 | ✅ selection (:1381), `sidebarRowID` :438 |
| `projectID` | ✅ :693 (String) | ✅ :404 | ✅ project matching :10741, :2158 |
| `projectName` | ✅ :694 | ⚠️ not a local summary field — used only for project matching (:10741) and phantom-header synthesis (:2082) | ⚠️ indirect (header text) |
| `backend` | ✅ :695 | ❌ no local summary field | detail only (`remoteSession(from:)` :16076) |
| `status` | ✅ :696 | ✅ :407 | ✅ status dot :1680, `statusLabel` :1721 |
| `disposition` | ✅ :698 | ✅ :408 | ✅ `statusLabel` :475-495, `isCompleted` :501 |
| `title` | ✅ :699 | ✅ :405 | ✅ :1688 |
| `branch` | ✅ :700 | ❌ no local summary field | detail only (:16077) |
| `lastSeq` | ✅ :701 | ❌ | stream cursor only |
| `revertEpoch` | ✅ :707 | ❌ | stream only |
| `diffStat` | ✅ :708 | ✅ :409 | ✅ :1783 |
| `pendingApprovalCount` | ✅ :709 | ✅ :410 | ✅ pause badge :1778 via `blockingApprovalCount` :512 |
| `pendingQuestionCount` | ✅ :715 | ✅ :411 | ✅ `statusLabel` :476 |
| `firstApprovalID` / `…IsHighRisk` | ✅ :720, :724 | ❌ | ❌ (phone Live Activity only) |
| `favorite` | ✅ :725 | ✅ :414 | ✅ star :1685, sort :10691 |
| `archived` | ✅ :726 | ✅ :415 | ✅ filters :10685, :10910 |
| `queuedMessage` / `queuedMessages` | ✅ :731, :735 | ❌ no local summary field | detail only (:16093) |
| `model` | ✅ :738 | ❌ | detail only |
| `effort` | ✅ :739 | ✅ :413 | ✅ `isOrchestra` :469 → gold orchestra marker :1739 |
| `routedLevel` / `routedPurpose` | ✅ :751, :752 | ❌ | detail only (:16085) |
| `auto` | ✅ :755 | ✅ :412 | ✅ bolt :1733 |
| `autoShip` | ✅ :756 | ❌ no local summary field | detail only (:16091) |
| `shipBranch` | ✅ :758 | ❌ | ❌ |
| `contextInputTokens` | ✅ :761 | ❌ | ❌ |
| `updatedAt` | ✅ :762 | ✅ :422 (also stands in for `createdAt` :421) | ✅ sort :10691 |
| `lastUserMessageAt` | ✅ :768 | ✅ :423 | ✅ `sidebarOrder` :10691 |
| `movedTo` | ✅ :772 | ✅ :424 | ✅ :1359, :1395, :1715 |
| `arrivedFrom` | ✅ :776 | ✅ → `arrivedFromDeviceID` :425 | ✅ :1364, :1695 |
| **`spawnedBySessionID`** | ❌ | ❌ **`nil` :427** | ❌ **`isWorker` :461 always false ⇒ the bug** |
| **`rootSpawnedBySessionID`** | ❌ | ❌ `nil` :428 | ❌ Workers-panel anchoring (`WorkersPanel.swift:1-60`) impossible |
| `orchestraSequence` | ❌ | ❌ `nil` :429 | ❌ |
| `orchestraBatch` | ❌ | ❌ `nil` :430 | ❌ |
| `keywords` | ❌ | ❌ `nil` :406 (comment: *"a remote matches on title"*) | ⚠️ search degrades silently |
| `workerApprovalCount` | ❌ | ❌ defaults 0 (:278) | ❌ `blockingApprovalCount` :512 under-reports on a remote supervisor |
| `workerQuestionCount` | ❌ | ❌ defaults nil (:282) | ❌ `statusLabel` under-reports |
| `workerAttentionCount` | ❌ | ❌ defaults 0 (:287) | ❌ attention pulse :1820 / `needsAttention` :534 never fires |
| `unseenCompletion` | ❌ | ❌ `false` :416 | ❌ no bold title / unseen dot (:1688, :1787) on remote rows |
| `completionAcknowledgedAt` | ❌ | ❌ `nil` :417 | ❌ |
| `lastEventWasAutoship` | ❌ | ❌ `false` :418 | ❌ shipped box :1748 never shows |
| `autoShipFailed` / `autoShipConflict` | ❌ | ❌ `false` :419, :420 | ❌ warning :1764 never shows |
| `createdAt` | ❌ | ⚠️ aliased to `updatedAt` :421 | sort fallback :10691 |
| `hostID` | n/a (derived) | ✅ set to peer id :426 | ✅ selection :1381, verb gating :1402/:1415, globe :1702-1712 |
| `foldedHostLabel` | n/a (derived) | set by caller :10744 / :10783 | ✅ globe :1724 |

Two consequences worth calling out beyond the reported bug:

1. **Phantom project headers.** `sidebarProjects` :2070 iterates `for s in peer.sessions where !s.archived` and synthesizes a project header for any peer session with no local project match. A worker in a project the viewer doesn't know can invent a sidebar project of its own.
2. **The remote supervisor row is silently wrong in the other direction.** `applyingWorkerAttention(to:)` (:12761-12778) and `announceChatCue(_:)` (:16687-16709) are only reached through `upsertSummary` (:17888-17907, calls at :17902/:17905) and `upsertSummaries` (:17912-17928) — paths mirrored rows never take. So a remote supervisor shows "Running" while a hidden worker is blocked on approval, and no remote chat rings a cue at all. `WorkersPanel.swift:1-60` is likewise empty for a remote supervisor, since `workerSummaries(for:)` (:11043-11047) reads local `summaries` only. Same for `workerTokenRollup` :11062, `workerAnchor` :11158-11161, `openSessionHasWorkers` :11166-11172, `refreshWorkerAttention` :12740/:12783, `sweepAutoArchive` ~:3858, `isOrphanedOrchestraWorker` :14375-14379.

---

## 4. The third variant: a session this Mac dispatched TO a peer

This is genuinely a distinct case, and it leaks too — by a different mechanism.

- `castOriginID` — `AppStore.swift:21061-21063`: `syncHostID ?? verifiedHydrangeaIdentity()?.hostID ?? ""`.
- `noteTransferLanding` :20221-20230 records the landing.
- `finalizeMovedTeardown` :20234-20253 leaves a **local tombstone** built through the *local* initializer at :20239 — so a moved worker's tombstone **keeps `isWorker == true`** and is correctly excluded by `archivedSummaries`' `!$0.isWorker` (:10910). It then broadcasts `.sessionUpdated(wireSummary(for: moved))` at :20240.
- The receiving Mac now owns the live twin and republishes it. When it comes back to the origin Mac as a mirrored row (:10743 fold / :10755 remote branch), it goes through `init(wire:hostID:)` and **loses** `isWorker`.

**Net asymmetry:** for a transferred worker the origin Mac holds a correctly-classified tombstone *and* an incorrectly-classified live mirror of the same chat. The two rows don't collide only because row identity is origin-qualified (`sidebarRowID` :438 = `"\(hostID ?? "local")-\(id.rawValue)"`), which is exactly what lets the misclassified copy render alongside.

The sidebar code path is otherwise identical: `sessionRow(_:)` resolves `movedToName` (:1359) and `arrivedFromName` (:1364) and gates several context-menu verbs on `summary.hostID == nil` (:1402, :1415) — that `hostID` check is the *only* remote-ness branch anywhere in the row, and it governs verb availability, not visibility.

Cloud runners are a fourth flavor of the same shape: `foldedCloudSessions` :10762 / `foldedCloudRow` :10781-10785 build rows from persisted `hydrangeaMirrors` through the same lossy path.

`remoteSession(from: WireSessionSummary)` :16074-16095 and `remoteSession(from: SessionSummary)` :16102-16109 — the detail-view materializers — also carry no worker marker, so even opening a remote worker doesn't recover it.

---

## 5. One type or two?

**Two distinct Swift types**, in different modules, sharing a name:

| | wire | local |
|---|---|---|
| type | `NucleicProtocol.SessionSummary` | `NucleicCore.SessionSummary` |
| declared | `WireMessages.swift:691-873` | `AppStore.swift:252-537` |
| aliased as | `WireSessionSummary` (`SyncHostBridge.swift:474`) | — |

They are joined by exactly one bridge: `init(wire:hostID:)` (`AppStore.swift:402-431`). There is no reverse initializer; the emit side hand-builds the DTO in `wireSummary(for:)` (:19192-19230). Nothing structurally forces the two field sets to correspond — that is the shape of the defect.

**Divergence — local-only, no wire counterpart:** `keywords` :260 · `workerApprovalCount` :278 · `workerQuestionCount` :282 · `workerAttentionCount` :287 · `unseenCompletion` :297 · `completionAcknowledgedAt` :301 · `lastEventWasAutoship` :305 · `autoShipFailed` :309 · `autoShipConflict` :313 · `createdAt` :314 · `hostID` :334 · `spawnedBySessionID` :339 · `rootSpawnedBySessionID` :344 · `orchestraSequence` :346 · `orchestraBatch` :348 · `foldedHostLabel` :355.

**Divergence — wire-only, dropped at the boundary:** `projectName`, `backend`, `branch`, `lastSeq`, `revertEpoch`, `firstApprovalID`, `firstApprovalIsHighRisk`, `queuedMessage`, `queuedMessages`, `model`, `routedLevel`, `routedPurpose`, `autoShip`, `shipBranch`, `contextInputTokens`.

Derived UI predicates live only on the local type — `isWorker` :461, `isOrchestra` :469, `statusLabel` :475-495, `isCompleted` :501, `blockingApprovalCount` :512, `needsOwnAttention` :523, `needsAttention` :534 — which is why a lossy fold silently produces *plausible* rows rather than an error.

---

## 6. Fixes

### Smallest correct change

Carry the marker. Three edits plus fixture regeneration:

1. **`Sources/NucleicProtocol/Sync/WireMessages.swift`** — add `public let spawnedBySessionID: SessionID?` and `public let rootSpawnedBySessionID: SessionID?` to `SessionSummary` (near :776), add both to `CodingKeys` (:827-836), and decode with `decodeIfPresent` in `init(from:)` (:838ff) so an older host that omits them still decodes — the file's established forward-compat idiom (`pendingQuestionCount`, `movedTo`, `arrivedFrom` all do this). Mirror byte-identically into `hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift` (`tools/hydrangea-convergence/check.py:84`).
2. **`AppStore.wireSummary(for:pendingApprovals:)` :19192-19230** — populate both from the `Session` (`Session.swift:78, :88`; init assignments :338-339).
3. **`SessionSummary.init(wire:hostID:)` :427-428** — assign `wire.spawnedBySessionID` / `wire.rootSpawnedBySessionID` instead of `nil`.

Then **every existing filter starts working with zero UI changes**: `summaries(for project:)` :10685, `summaries(for projectID:)` :10676, `archivedSummaries` :10903/:10910, `recentSummaries()` :10920, `recentCount()` :10951, `announcesCue(for:)` :10716-10718, and the phantom-header synthesis at :2070. That is the whole appeal of this fix — the predicates are already right and already uniform.

Cost check on the ABI fixtures: `Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift` pins `fixtures/protocol-abi/v{1,2}/host/sessionList.json` **byte-for-byte** (:120ff). The encoder omits nil optionals — `fixtures/protocol-abi/v2/host/sessionList.json` contains no `movedTo`, no `pendingQuestionCount` — so if the fixture vector at `ProtocolABIFixtureTests.swift:167-179` leaves the new fields nil, the checked-in bytes don't drift. If you enrich the vector (you should — it's the only guard on the new keys), regenerate with `NUCLEIC_UPDATE_PROTOCOL_ABI=1` (:81) and commit both v1 and v2, JSON and `.cbor.hex`.

**The tempting cheaper alternative — filter on the emit side** (add `&& !session.isWorker` to `sessionSummaries()` :20368-20389) — is worse and I'd argue against it. It costs no wire change, but it makes B's workers *unreachable* from A rather than merely hidden: no remote Workers panel, no remote worker rollup, no "open the blocked worker" path, and no way to reconstruct a supervisor's fan-out from another Mac. It also doesn't fix the transfer variant in §4, where the misclassified row arrives from the *other* Mac's publisher. It trades a visible bug for a permanent capability ceiling.

Pins worth adding alongside either fix, matching the existing local-side pins at `Tests/NucleicCoreTests/AppStoreTests.swift:584, :604, :609, :707` (worker hiding), `:2429, :2473-2475` (spawn lineage), `:5367-5380` (`announcesCue`): a round-trip asserting `SessionSummary(wire: wireSummary(for: workerSession), hostID: "peer").isWorker == true`, and a `summaries(for: peerProject)` case asserting a mirrored worker is absent.

### What a proper "single projection" looks like from this path

The marker fix removes the symptom; it does not remove the class of bug. Four structural moves, roughly in order of value:

1. **Make the lossy boundary impossible to write by accident.** Today `init(wire:hostID:)` (:402-431) is a hand-maintained 30-line assignment list in which 16 lines are literals — `nil`, `false`, `0` — and nothing distinguishes "genuinely local-only" from "we forgot." Split the local `SessionSummary` into a *shared core* (the fields that are meaningful from either origin, including the orchestra lineage) and a *local-only overlay* (`unseenCompletion`, `completionAcknowledgedAt`, `keywords`, `foldedHostLabel`, the derived worker rollup). The wire DTO becomes the shared core plus wire-transport extras. Then a new field lands in the core once and cannot silently fail to cross; the compiler, not a reviewer, notices.

2. **One projection function, not two initializers.** `sessionPool(of:)` :10730-10756 has a local branch (:10744) and a remote branch (:10753-10755) building rows from different inputs. Route both through a single `projectRow(from:origin:)` that takes the shared core and an origin, and derives `isWorker`, `isOrchestra`, `statusLabel`, `needsAttention` in one place. Classification then cannot diverge by construction — which is the actual property the bug violates.

3. **Give mirrored rows the same derivation pipeline as local ones.** `applyingWorkerAttention(to:)` :12761-12778 and `announceChatCue(_:)` :16687-16709 hang off `upsertSummary` :17888-17907, a path only local sessions take. A remote fold should run the same derivation step, so a remote supervisor's row gets its `workerApprovalCount` / `workerAttentionCount` rollup (:278, :287) computed from the mirrored worker set rather than defaulting to 0. This is what turns "remote workers are hidden" into "remote workers are *accounted for*" — without it, a fix that only hides them makes a blocked remote worker completely invisible, which is arguably worse than the current bug.

4. **Make the worker lookups origin-aware.** `workerSummaries(for:)` :11043-11047, `workerTokenRollup` :11062, `workerAnchor` :11158-11161, `openSessionHasWorkers` :11166-11172 all read local `summaries`. Key them on `(hostID, anchorSessionID)` — the same origin-qualified identity `sidebarRowID` :438 already uses — and `WorkersPanel.swift:1-60` starts working for a remote supervisor for free.

With (1)–(4), the remote-worker bug, the phantom-header leak (:2070), the transfer asymmetry (§4), the empty remote Workers panel, and the silent `keywords` search degradation are all the same fix rather than five.

**No files were modified — this audit was read-only throughout.**
