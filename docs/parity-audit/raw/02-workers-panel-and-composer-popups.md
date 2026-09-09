<!-- Raw worker report captured 2026-09-03 by the supervising session. Read-only source material for docs/UI_PARITY_AUDIT.md; line numbers are as of commit ade56ce61 on dev. -->

# Orchestra parity audit: composer reveal + Workers panel on a peer‑owned chat

Read‑only; no files were modified. Every claim below is cited.

---

## 0. The bug, in two lines

1. `SessionDetailView.swift:3098` — `workingWorkers` guards `store.openHostID == nil`. The card is **switched off by design** for a peer‑owned chat.
2. Even without that guard there is nothing to show: `SessionSummary.init(wire:hostID:)` hard‑nils the four Orchestra fields (`AppStore.swift:427-430`), because `NucleicProtocol.SessionSummary` carries none of them (`WireMessages.swift:691-794`, CodingKeys `:828-835`) and `wireSummary(for:pendingApprovals:)` emits none (`AppStore.swift:19193-19229`).

The doc comment states the cause verbatim (`SessionDetailView.swift:3094-3096`):

> A peer-owned chat is excluded: worker lineage isn't carried on the wire, so a remote chat's workers aren't ours to count or to open.

---

## 1. Every card in `floatingBottomCluster` / the composer reveal

`floatingBottomCluster(maxHeight:)` is `SessionDetailView.swift:3355`, called at `:350`. The reveal is one `VStack` (`:3362`) inside `BoundedComposerReveal` (`:3487-3489`); stack order below is render order (furthest from composer first).

| # | Card | Show condition (line) | State source | Works remotely? | Why |
|---|---|---|---|---|---|
| 1 | `MonitoringBar` (`:5147`) | `isMonitoring` `:3366` → `:3085-3088`: `!isArchived && session?.status == .awaitingInput && session?.lastTurnDisposition == .waitingBackground` | `openSession` | **No** | No explicit remote guard, but `remoteSession(from: WireSessionSummary)` (`AppStore.swift:16074-16094`) never sets `lastTurnDisposition` — even though the wire *does* carry it (`wireSummary` `:19199`, `WireSessionSummary.disposition`, mapped into `SessionSummary.disposition` at `:408`). So the predicate is always false remotely. Card is informational; no actions. |
| 2 | **`WorkersWorkingBar`** (`:5335`) | `visibleWorkerProgress` `:3372` → `:3105` → `workingWorkers` `:3097-3102`: `!isArchived && store.openHostID == nil` | `store.workerSummaries(for:)` (`AppStore.swift:11043-11047`, local `summaries` only) + `store.orchestraQueuedWorkers` (`:11552`, in‑memory) | **No** | Explicit `openHostID == nil` guard **and** both inputs are owner‑local. `onView:` opens the (empty) Workers panel. **This is the reported bug.** |
| 3 | `AutoshipPRSuggestionBar` (`AutoshipPRSuggestionBar.swift:6`) | `visibleAutoshipPRSuggestion` `:3378` → `:3044-3050`: `!isArchived && store.openHostID == nil && no approval/lockWait/workerLockWait/stall` | `store.openAutoshipPRSuggestion` (`AppStore.swift:7411`) | **No** | Explicit remote guard `:3045`. Actions (`dismissAutoshipPRSuggestion`, `muteAutoshipPRSuggestions` `:3389-3394`) are local-only. |
| 4 | `ContextSwitchBar` (`:4855`) | `visibleContextSwitchOffer` `:3399` → `:3032-3039`: `!isArchived && store.openHostID == nil && …` | `store.openContextSwitchOffer` (`AppStore.swift:940` — doc: "peer-owned sessions never originate a v1 offer") | **No** | Explicit remote guard `:3033`, and the store never produces the offer for a mirrored chat. |
| 5 | `ProjectMisrouteBar` (`:5007`) | `visibleProjectMisroute` `:3422` → `:3055-3059`: `!isArchived && store.openHostID == nil && alert.sessionID == sessionID` | `store.openProjectMisroute` (`AppStore.swift:943`) | **No** | Explicit remote guard `:3056`. Actions `restartInCorrectProject` / `dismissProjectMisroute` / `muteProjectMisroute` (`:3425-3432`) are local‑only. |
| 6 | `WorkerLockWaitBanner` (`:5204`) | `visibleWorkerLockWait` `:3439` → `:3110-3112` (first of `workerLockWaits`), filled by `refreshWorkerLockWaits()` `:3114-3120` which guards `store.openHostID == nil, isOrchestra` | `store.workerSummaries(for:)` + `store.workerLockEvents(for:)` (`AppStore.swift:11145-11153`, which itself requires `spawnedBySessionID != nil` on a **local** summary and calls `ensureController`) | **No** | Explicit remote guard `:3115` plus the same missing lineage. |
| 7 | `LockContentionBanner` (`:5261`) | `openLockWait` `:3446` → `:3000-3003`: `store.openHostID == nil` | `store.lockWaits[id]` (`AppStore.swift:2294`) | **No** | Explicit remote guard `:3001`; doc `:2999` — "Local only: peer lock state is not mirrored." |
| 8 | **`ProcessStallBar`** (`:5417`) | `openStall` `:3456` → `:3009-3012`: only `!isArchived` — **no remote guard** | `store.openStalls`, derived remotely by `AppStore.liveStalls(in:)` (`:12826-12839`) from `applyOpenTranscript` (`:17831-17836`) and rebuilt on `.reverted` (`:16006`) | **Yes (full parity)** | The transcript `.note` events are already mirrored; actions travel as `resolveProcessStall` (`resolveOpenSessionStall` `AppStore.swift:13109-13124`, remote send at `:13122-13123`; verb `MessageEnvelope.swift:70`), capability‑gated by `canAnswerOpenStall` `:3017-3021` and re‑checked at `:13118`. Owner label at `:3024-3027`. |
| 9 | **`ApprovalBar`** (`:5527`) / **`AskUserQuestionBar`** (`:6367`) — chosen at `:3466-3474` | `store.openApprovals.first != nil` — **no remote guard** | `openApprovals`: locally `presentedApprovals(for:)` (`:12866`, `:13022`, `:15787`); remotely `visibleApprovals(snap.pendingApprovals)` (`:15973`) + live `.approvalRequested`/`.approvalResolved` (`:15987-15994`) | **Yes for the chat's *own* approvals; No for its workers'** | Answer routes via `respondToOpenApproval` `:12869-12895`, remote branch `:12874-12878` → `respondRemoteApproval` → `ClientMsg.approvalRespond` (`PeerClient.swift:913-915`). But the owner serves only `snap.pendingApprovals` (`AppStore.swift:20408-20410`) — *that controller's own* queue, **not** `presentedApprovals` — and `PeerClient.swift:1537` filters live requests on `sub.sessionID == req.sessionID`. So a remote supervisor's blocked‑worker cards never arrive. `workerTitle(for:)` (`:12801-12806`) also reads local `summaries`, so even a hypothetically arriving worker request would lose its "From worker: …" label (`:6386-6390`). |

**Plan review is not a separate card.** `ExitPlanMode` and `PlanReview` arrive as ordinary approvals — `ApprovalBar` carries the three‑way Revise state itself (`:5544-5548`), and `SessionDetailView.swift:3169` maps both tool names to "Waiting for plan review…". The reading surface is `PanelKind.plan` / `PanelLayoutStore.revealPlan()`. So plan review inherits row 9's parity exactly.

**Queued messages are not in the reveal slot** — they render inside the composer proper (`:3688-3712`), from `session?.queuedMessages`, which **is** carried on the wire (`wireSummary` `:19215`, `remoteSession(from:)` `:16093`). The per‑message ✕ has a wire verb (`cancelQueuedMessage`, `MessageEnvelope.swift:64`), but **Interject** is explicitly hidden remotely (`:3700` `if store.openHostID == nil`).

`hasComposerRevealContent` (`:3066-3071`) ORs all nine conditions; remotely only rows 8 and 9 can ever be true, so the slot collapses to zero padding (`:3484-3485`).

---

## 2. The Workers side panel

**Views:** `Sources/NucleicApp/Panels/WorkersPanel.swift` (mounted at `PanelChrome.swift:30-31`, `PanelHost.session: Session?`), rows `WorkerPanelRow` (`:369-590`), grouping `WorkerPanelGroup.arrange(_:)` (`:314-364`). Header subtitle: `PaneledChatView.swift:132-141`.

**What it reads:**

| Input | Line | Local source |
|---|---|---|
| `anchor` | `WorkersPanel.swift:23-26` | `session.rootSpawnedBySessionID ?? session.spawnedBySessionID ?? session.id` |
| `workers` | `:28-31` | `store.workerSummaries(for: anchor)` → `AppStore.swift:11043-11047`, filters **local `summaries`** (`AppStore.swift:661`) on `rootSpawnedBySessionID`/`spawnedBySessionID` |
| grouping | `:33`, `:314-364` | purely `worker.orchestraSequence` / `worker.orchestraBatch` (`.id`, `.name`, `.purpose`, `.step`) |
| run state | `:201-203`, `:388-391` | `WorkerRunState(summary:isQueued: store.orchestraQueuedWorkers.contains(...))` |
| header progress | `:61` | `WorkerProgress(workers, queued: store.orchestraQueuedWorkers)` |
| live line | `:436-451` | `store.activity(for:)` (`AppStore.swift:11179-11183`) — fed only by local `ingestUI` |
| blocked line | `:455-460` | `summary.pendingQuestionCount` / `pendingApprovalCount` (these **do** cross the wire, `:410-411`) |
| lock events | `:428-430` | `store.workerLockEvents(for:)` (`AppStore.swift:11145-11153`) |
| waiting‑on | `:205-216` | `orchestraSequence?.dependsOnWorkerID` |
| selection / open | `:91-101` | `store.openSessionID == sub.id && store.openHostID == sub.hostID`; `store.openSession(sub)` |

**What is missing remotely.** `WorkersPanel.session` is a `Session` — for a peer chat that's `AppStore.remoteSession(from:)` (`:16074-16094` / `:16102-16109`), which never sets `spawnedBySessionID` or `rootSpawnedBySessionID`. So `anchor` falls through to `session.id`, and `workerSummaries(for:)` scans **local** `summaries` for a **remote** session id → `[]` → the panel renders `placeholder("No workers yet", …)` (`:58`).

It is worse than empty in two further ways:

- **Auto‑hide.** `openSessionHasWorkers` (`AppStore.swift:11166-11172`) asks the same question of local `summaries`, so it's false; `RootView.swift:373-374` feeds that to `PanelLayoutStore.syncWorkers(hasWorkers:)` (`:227-236`), which hides the panel. `PaneledChatView.swift:137` reads "No workers".
- **Workers leak into the sidebar.** `sessionSummaries()` (`AppStore.swift:20368-20388`) has **no `isWorker` filter**, so the owner publishes its worker chats. They arrive through `sessionPool(of:)` (`:10743`, `:10755`) with `spawnedBySessionID == nil`, hence `isWorker == false` (`:461`) — so the `!$0.isWorker` filters in `archivedSummaries` (`:10903`), `recentSummaries` (`:10920`) and `remoteSummaries()` (`:10951`) no longer exclude them. **The data is on the viewer already; only its lineage is stripped.**

Missing inputs, precisely: `spawnedBySessionID`, `rootSpawnedBySessionID`, `orchestraSequence`, `orchestraBatch`, `orchestraQueuedWorkers`, `activity(for:)`, `workerLockEvents(for:)`.

---

## 3. Transcript‑side Orchestra cards

All live in `Sources/NucleicApp/TranscriptRow.swift`, selected at `:369-390` / `:487-488` / `:520-523`, with presentations computed in `TranscriptCardPresentation.swift`.

| Card | Line | State source | Remotely |
|---|---|---|---|
| `SubagentCard` (single delegation) | `~:2959-3120`, state at `:2981` `WorkerRunState(result: result)` | **the tool result in the transcript** | **Yes, read‑only.** Mirrored transcript carries it. |
| `OrchestrationCard` (`Task` fan‑out) | `:3133`, states at `:3164`, `:3254` | per‑agent tool results | **Yes, read‑only.** |
| `OrchestraExchangeCard` | `:1988`, parsed by `parseOrchestraExchange` (`TranscriptCardPresentation.swift:818-871`) | transcript tool calls/results | **Yes, read‑only.** |
| **`OrchestrationPlanCard`** | `:3313` | `batches` from the call/result (`:3333-3335`) — mirrored — **but `workerStates` (`:3347-3357`) resolves live state from `store.summaries`** | **Broken remotely, and it misreports.** `wanted` is non‑empty, no local summary matches, so `out` is empty and every row falls to the `?? .running` default (`:3366`, `:3432`) → all rows show "Working" forever and `overall(_:)` (`:3362-3376`) returns `.running` permanently. |
| plan card row tap | `:3485-3490` | `store.summaries.first(where: { $0.id == worker.sessionID })` | **No‑ops silently** — guard returns before `openSession`. |
| "view all workers" | `:3438-3441` → `SessionDetailView.swift:2986` `panels.revealWorkers()` | — | Opens the empty panel (§2). Note it is passed **unconditionally**, unlike `onSkip`, which *is* remote‑gated at `:2971-2974`. |

So the transcript Orchestra cards built from tool results already have full read‑only parity; **only the plan card**, which deliberately resolves live session state instead (`:3341-3346`), breaks — and it fails *open* rather than blank.

---

## 4. Approvals: the existing "remote interactive card" template

There are two distinct precedents, and they differ in kind.

**(a) ProcessStall — no new carrier.** Owner raises a `.note` transcript event; the viewer folds `openStalls` out of the already‑mirrored transcript in `applyOpenTranscript` (`AppStore.swift:17831-17836`) via `liveStalls(in:)` (`:12826-12839`), which drops any note whose twin carries a `resolution`. Rebuilt on revert (`:16006`). Action gated on `meshPeers[openHostID].canResolveProcessStall` (`SessionDetailView.swift:3017-3021`, backstopped at `AppStore.swift:13118`) and sent as `ClientMsg.resolveProcessStall` (`MessageEnvelope.swift:65-70`; host handler `AppStore.swift:20952`). Optimistic retire via `resolvedStalls` / `visibleStalls(_:)` (`:12812-12815`, `:13120-13121`).

**(b) Approvals — a real typed carrier.** `SessionSnapshot.pendingApprovals` (`WireMessages.swift:932`) + live `HostMsg.approvalRequested` / `.approvalResolved` (`MessageEnvelope.swift:273-274`), broadcast from `HydrangeaServerBridgeAdapter.swift:751-752`, routed client‑side in `PeerClient.swift:1536-1543`, consumed in `streamRemoteSession` (`AppStore.swift:15967-15994`). Answer: `respondToOpenApproval` (`:12869-12895`) → remote branch `:12874-12878` → `PeerClient.respondRemoteApproval` (`:913-915`) → `ClientMsg.approvalRespond`. Optimistic bookkeeping via `answeredApprovalIDs` / `visibleApprovals(_:)` (`:12689-12692`, `:12843-12862`).

**The gap in (b).** The whole point of `presentedApprovals(for:)` (`:12704-12713`) is that a supervisor's composer shows its **spawn tree's** requests, not just its own (`workerApprovals(for:)` `:12719-12728`), with `ApprovalRequest.sessionID` left intact so the answer routes back to the suspended worker. That projection is applied at `:12866`, `:13022`, `:15407`, `:15556`, `:15787` — **all local paths**. `snapshot(_:sinceSeq:)` serves `snap.pendingApprovals` (`:20410`), and `PeerClient.swift:1537` drops any request whose `sessionID` isn't the subscribed one. **The projection does not cross the wire.**

That makes (b) the right template *and* the first thing to fix: today, a remote supervisor whose worker is blocked shows nothing at all.

---

## 5. Per‑input classification and recommendation

Legend: **(a)** derivable from mirrored transcript events · **(b)** derivable from the mirrored session list if worker fields survive the wire · **(c)** needs a new typed projection from the owner · **(d)** needs a new command verb.

| Missing input | Class | Recommendation |
|---|---|---|
| `spawnedBySessionID`, `rootSpawnedBySessionID` | **(b)** | **Add both to `NucleicProtocol.SessionSummary`** (`WireMessages.swift:691-794` + CodingKeys `:828-835`), emit in `wireSummary` (`:19193`), map in `init(wire:hostID:)` (replacing the hard `nil`s at `:427-428`). Optional, so old peers decode unchanged. This single change makes `workerSummaries(for:)` work over peer rows, un-empties the Workers panel, un-breaks the plan card, restores `openSessionHasWorkers`, **and** stops remote workers leaking into the sidebar (`isWorker` `:461` starts returning true, so `:10903`/`:10920`/`:10951` bite again). Highest value per line changed — do this first. Note `workerSummaries` (`:11043`) and `openSessionHasWorkers` (`:11166`) must also be widened to consult `sessionPool`/peer rows, not just local `summaries`. |
| `orchestraSequence`, `orchestraBatch` | **(b)** | Same carrier, same call. Required for `WorkerPanelGroup.arrange` (`WorkersPanel.swift:314-364`), the sequence rail (`:151-196`) and `waitingOnTitle` (`:205-216`). Without them the panel degrades to a flat list — acceptable as a phase‑2 follow‑up but cheap to include now. |
| `orchestraQueuedWorkers` (`AppStore.swift:11552`) | **(c)**, or fold into **(b)** | Cheapest correct answer: **carry it as a per‑session `Bool` on the wire summary** (`isQueued`), since `WorkerRunState(summary:isQueued:)` (`WorkerStatus.swift:36-44`) is the only consumer and it's a per‑worker fact. A set‑shaped projection would need a new `HostMsg`. Without it, a queued worker reports `.running` (default branch `:42`) — the exact "chain of five reports six in parallel" misread `WorkerProgress.waiting` exists to prevent (`WorkerStatus.swift:137-139`). |
| Worker approvals projected into a remote supervisor | **(c)** + existing **(d)** | **Serve `presentedApprovals(for: id)` instead of `snap.pendingApprovals` in `snapshot(_:sinceSeq:)` (`:20408-20410`), and relax the `sub.sessionID == req.sessionID` filter at `PeerClient.swift:1537` to also admit a request whose session is in the subscribed chat's spawn tree.** No new verb is needed: `ApprovalRequest.sessionID` already routes the answer (`:12700-12702`) and `approvalRespond` is id‑addressed (`PeerClient.swift:913-915`). Gate the wider snapshot behind a new `WireCapabilities` flag so an old viewer isn't handed requests it will mis-attribute. Also make `workerTitle(for:)` (`:12801-12806`) consult peer rows, or the card loses its "From worker" attribution (`AskUserQuestionBar` `:6386-6390`). |
| `lastTurnDisposition` on the remote display `Session` (MonitoringBar) | **(b)** — already on the wire | **One-line fix:** pass `lastTurnDisposition: s.disposition` in `remoteSession(from: WireSessionSummary)` (`AppStore.swift:16075-16094`). The field is already transmitted (`:19199`) and already mapped into `SessionSummary.disposition` (`:408`); only the display `Session` drops it. |
| `activity(for:)` worker live line (`:11179-11183`) | **(a)** for an *open* worker; **(c)** otherwise | Don't build a projection. The panel row already degrades gracefully (`WorkersPanel.swift:436-451`); status glyph + blocked line (from `pendingApprovalCount`/`pendingQuestionCount`, which **do** cross) carry the panel. Revisit only if the live line proves load‑bearing. |
| `workerLockEvents(for:)` (`:11145-11153`) | **(a)** in principle | The lock trail is written into each **worker's** transcript (`WorkerLockWaitPresentation` doc, `WorkerStatus.swift:245-248`), so a viewer could fold it exactly like `liveStalls(in:)` — but only for a transcript it has subscribed to, and the viewer subscribes to one session at a time (`PeerClient.swift:900-905`). **Defer.** Leave `WorkerLockWaitBanner` local‑only; it's advisory. |
| "Open this worker" (`WorkersPanel.swift:101`, plan card `:3485-3490`) | **(b)** | Falls out of the first row for free — once peer worker rows carry lineage, `store.openSession(sub)` opens them as ordinary remote chats. The plan card's `store.summaries.first(...)` guard (`:3486`) must be widened to the peer pool or it will keep silently no‑oping. |
| `WorkersWorkingBar` itself | — | After the above, **delete the `store.openHostID == nil` guard at `SessionDetailView.swift:3098`** and update the stale comment at `:3094-3096`. Purely presentational; its only action is `panels.revealWorkers()`. **No new command verb is required anywhere for the popup** — this is a ProcessStall‑shaped fix in spirit (viewer derives, owner does nothing new) delivered through the session‑list carrier rather than the transcript. |

**Suggested order:** (1) lineage + placements + `isQueued` on `WireSessionSummary`; (2) widen `workerSummaries`/`openSessionHasWorkers` to peer rows; (3) drop the `openHostID` guard at `:3098`; (4) `lastTurnDisposition` one-liner; (5) the approval projection over the wire (its own change, its own capability flag).

---

## 6. Explicit remote branching vs. incidentally‑empty local state

**Already branch on `openHostID` / remote‑ness explicitly:**

| Site | Line |
|---|---|
| `openLockWait` | `SessionDetailView.swift:3001` |
| `canAnswerOpenStall` | `:3018` |
| `openStallOwnerLabel` | `:3025` |
| `visibleContextSwitchOffer` | `:3033` |
| `visibleAutoshipPRSuggestion` | `:3045` |
| `visibleProjectMisroute` | `:3056` |
| `workingWorkers` | `:3098` |
| `refreshWorkerLockWaits` | `:3115` |
| `onSkip` for transcript tool rows | `:2971-2974` |
| Interject button | `:3700` |
| `respondToOpenApproval` | `AppStore.swift:12874` |
| `resolveOpenSessionStall` | `:13111`, `:13118` |
| `sendToOpenSession` remote branch | `:12897+` |
| `WorkerPanelRow.isSelected` (`openHostID == sub.hostID`) | `WorkersPanel.swift:95` |

**Read local state that merely happens to be empty/absent remotely (silent failures):**

| Site | Line | Symptom |
|---|---|---|
| `WorkersPanel.anchor` / `.workers` | `:23-31` | "No workers yet" |
| `AppStore.workerSummaries(for:)` | `:11043-11047` | `[]` |
| `AppStore.openSessionHasWorkers` | `:11166-11172` | panel auto‑hidden (`RootView.swift:373-374`) |
| `PaneledChatView.workersSubtitle` | `:132-141` | "No workers" |
| `OrchestrationPlanCard.workerStates` | `TranscriptRow.swift:3347-3357` | **every row stuck on "Working"** |
| `OrchestrationPlanCard.workerRow` tap | `:3485-3490` | silent no‑op |
| `onOpenWorkers` (passed unconditionally) | `SessionDetailView.swift:2986` | reveals an empty panel |
| `isMonitoring` | `:3085-3088` | never true (field dropped at `AppStore.swift:16075-16094`) |
| `AppStore.workerTitle(for:)` | `:12801-12806` | attribution label lost |
| `AppStore.workerApprovals(for:)` / `presentedApprovals` | `:12704-12728` | worker approvals invisible remotely |
| `archivedSummaries` / `recentSummaries` / `remoteSummaries()` `!$0.isWorker` filters | `:10903`, `:10920`, `:10951` | **inverted failure** — peer workers leak *into* the sidebar |

The pattern is consistent: the **actions** were audited for remote‑ness (every mutating path either branches or is guarded), while the **read paths** were not — they were written against local `summaries` and quietly return empty, or, in the plan card's and the sidebar filters' cases, quietly return something *wrong*.
