<!-- Raw worker report captured 2026-09-03 by the supervising session. Read-only source material for docs/UI_PARITY_AUDIT.md; line numbers are as of commit ade56ce61 on dev. -->

## Nucleic local-vs-remote drift audit — complete inventory

Read-only; no files were modified. Line numbers are from the worktree at `nucleic/brisk-harbor-ibis-uame`.

### 0. The two facts everything else follows from

**(a) A peer-owned open session has no local `Project` and no `SessionController`.**

`AppStore.swift:824` sets `openSession = Self.remoteSession(from: remote.summary)`. That synthesizer (`AppStore.swift:16074-16095`, doc at 16071-16073) produces a **display-only** `Session` with `worktreePath: nil`, `transcriptPath: ""`, and `projectID` = *the peer's* raw ProjectID — which does not resolve in this Mac's `projectsByID` (the existence of `localProjectID(forPeerProject:on:named:)` at `AppStore.swift:2158` is the proof that the IDs differ by design).

`ensureController(for:prioritizing:)` (`AppStore.swift:4325`) therefore **always returns `nil`** for such a session: it needs `controllers[id]` (never populated remotely), or a `persistedSessionRecords`/`database.loadSession` hit **and** `resolvedProject(session.projectID) != nil` (`:4346-4349`).

So two whole families of UI silently die remotely with no branch anywhere:
- everything reached through `store.project(session.projectID)` → `nil`
- everything reached through `ensureController` → no-op returning `nil`/`false`

**(b) There are two disjoint session pools.** `summaries` (local records) vs `remoteSummaries()` (`AppStore.swift:10933`, built from `meshPeers[].sessions`). `sessionPool(of:)` (`:10730`) is the *only* accessor that unions them. Every other `summaries`-derived accessor is an implicit-drift source.

---

## 1. Site inventory

### `Sources/NucleicApp/SessionDetailView.swift` (35 sites)

| file:line | branched on | LOCAL | REMOTE | class |
|---|---|---|---|---|
| SessionDetailView.swift:218 | `store.openHostID ?? "local"` | task key `"local"` | task key = peer deviceID | OWNERSHIP |
| :268 | *(none)* `store.project($0.projectID)?.nvrsionActive` | true when nvrsion on | `project()` → nil → **always false** | IMPLICIT DRIFT |
| :515 | `store.openHostID == nil` | `refreshWorkerTokenTallies(for:)` | skipped | DRIFT |
| :642 | *(none)* `if let project = store.project(...)` | `BuildRunControls` in toolbar | **control absent** | IMPLICIT DRIFT |
| :650 | `if nvrsionActive` | nvrsion Section in Git menu | **section never renders** | IMPLICIT DRIFT |
| :654 | *(none)* `store.isAnySessionRunning(in:)` (local `summaries`) | disables trunk promote while busy | **always false** → enabled while peer is mid-turn | IMPLICIT DRIFT |
| :669 + :1760 | *(none)* `targetBranch` ← `store.project(...)` | `"Merge into <shipBaseBranch>"` | **`"Merge into main"`** regardless of peer default branch; buttons no-op | DRIFT |
| :675 → :731 | *(none)* sheet body `store.project(...)` | `OpenPullRequestSheet` | **menu item enabled, sheet renders empty** | IMPLICIT DRIFT |
| :684 / :685 | *(none)* `session.worktreePath` | opens worktree in Terminal / Finder | `worktreePath == nil` → silent no-op | IMPLICIT DRIFT |
| :691 | *(none)* `copyToClipboard(session?.worktreePath)` | copies path | copies nothing | IMPLICIT DRIFT |
| :696 | *(none)* | `releaseOpenSessionLocks()` + note | both no-op (`:9883`, `:13840`) — **UI says locks released** | DRIFT |
| :713 | *(none)* | `diagnosticReportForOpenSession()` | `ensureController` nil → silent no-op | DRIFT |
| :719 | *(none)* | `exportOpenSession()` | silent no-op | DRIFT |
| :724 | *(none)* | `discardOpenSession()` deletes locally | routes `.deleteSession` to owner (`:14084`) | OWNERSHIP ✓ |
| :844-845 | `store.projectSummary($0.projectID)?.isNucleicControlled` | Control theming/Orchestra gate | **same** (origin-aware resolver) | OWNERSHIP ✓ |
| :1513 | *(none)* `store.project(...)` | real `isNucleicControlled` + inherited ship destination | `controlled=false`, destination label falls back to `main` | IMPLICIT DRIFT |
| :1665 | *(none)* | `SessionPullRequestChip` | chip never shows | IMPLICIT DRIFT |
| :1695 | `store.openHostID == nil` | `workerTokenRollup(for:)` | nil (documented: lineage not on wire) | DRIFT |
| :1767 | *(none)* `loadShipBranches()` | branch list for picker | `shipBranches = []` | IMPLICIT DRIFT |
| :1867 / :5802 (and TranscriptRow:597) | *(none)* `store.project(...)?.rootPath` | transcript file paths linkify/relativize | `nil` → degraded rendering | IMPLICIT DRIFT |
| :2972 | `store.openHostID != nil` | `onSkip` → `skipOpenSessionToolCall` | nil (no remote Skip verb) | DRIFT |
| :3001 | `store.openHostID == nil` | lock-contention card | nil — "peer lock state is not mirrored" | DRIFT |
| :3011 | *(none)* `store.openStalls.first` | stall card | **same card** (fold at `applyOpenTranscript`) | OWNERSHIP ✓ (parity model) |
| :3018 | `meshPeers[hostID].canResolveProcessStall` | always answerable | Kill/Keep buttons only if peer advertises | CAPABILITY ✓ |
| :3025 | `meshPeers[hostID].label` | nil | owner label on card | CAPABILITY ✓ |
| :3033 | `store.openHostID == nil` | context-switch offer | never (store forces nil at `:831`) | DRIFT |
| :3045 | `store.openHostID == nil` | autoship PR suggestion | never (`:7424`) | DRIFT |
| :3056 | `store.openHostID == nil` | project-misroute banner | never (`:831`) | DRIFT |
| :3098 | `store.openHostID == nil` | working-workers strip | nil | DRIFT |
| :3115 | `store.openHostID == nil` | worker lock-wait refresh | skipped | DRIFT |
| :3700 | `store.openHostID == nil` | "Interject" button | **button hidden** (`:13080` guard) | DRIFT |
| :3886 | `store.openHostID == nil, isControlProject` | auto-on reconcile fires | skipped — correct, owner owns `auto` | OWNERSHIP ✓ |
| :3947 | `… && store.openHostID == nil` | "Stop watching" button | hidden (`:13135` guard) | DRIFT |
| :4334 / :4350 | *(none)* `guard let project = store.project(...)` | promoteTrunk / promoteSession | `return` — silent | IMPLICIT DRIFT |

**SessionDetailView: DRIFT 15 · IMPLICIT DRIFT 13 · CAPABILITY 2 · OWNERSHIP 5 · PRODUCT 0**

### `Sources/NucleicApp/RootView.swift` (21 sites)

| file:line | branched on | LOCAL | REMOTE | class |
|---|---|---|---|---|
| :256-265 | `store.projectSummary(id)?.isRemote` | `ProjectView` | `RemoteProjectView` | PRODUCT |
| :373 | *(none)* `store.openSessionHasWorkers` (`:11166`, local `summaries`) | auto-opens Workers panel | never fires | IMPLICIT DRIFT |
| :593 | *(none)* `store.deadlockedSessions` (`:2279`) | deadlock badge | blind to peer deadlocks | IMPLICIT DRIFT |
| :701 | *(none)* `store.summaries(for: project)` (`:10684`→`sessionPool` `:10730`) | local rows | **peer rows** — origin-aware | OWNERSHIP ✓ |
| :875 / :887 | *(none)* `store.liveSnapshot(id)` (`:6327`, controller) | PiP / ephemeral window opens | nil → cannot open a peer chat | IMPLICIT DRIFT |
| :959 | `project.isRemote ? nil : store.project(project.id)` | project context menu / settings | absent | DRIFT |
| :999-1004 | `if project.isRemote` | — | globe + "mirrored live over the mesh" | PRODUCT |
| :1063 | *(none)* `store.isAnySessionRunning(in:)` | true while busy | always false for peer project | IMPLICIT DRIFT |
| :1359-1365 | `summary.movedTo` | — | tombstone "Moved to X" | PRODUCT |
| :1371 | `summary.hostID` | — | remote host name | PRODUCT |
| :1381 | `openSessionID == id && openHostID == summary.hostID` | selection | origin-qualified (tombstone/live-twin id collision, :1379) | OWNERSHIP ✓ |
| :1382 | *(none)* `store.sessionsWaitingForAccess` (`:2275`) | waiting-for-access chip | never | IMPLICIT DRIFT |
| :1384 | *(none)* `store.orchestraActive(summary)` (`:6094`) | via projectSummary | **same** | OWNERSHIP ✓ |
| :1395 | `summary.movedTo == nil` | badges render | tombstone shows none | PRODUCT |
| :1402 | `summary.hostID == nil` | autoship alarm badge + ack | **badge suppressed** (`:13314` refuses remote) | DRIFT |
| :1415 | `summary.hostID == nil` | awaiting-input affordance | suppressed | DRIFT |
| :1439 | `store.transferDestinations(for:)` (`:19991`) | move targets | — | PRODUCT |
| :1542 | `summary.movedTo != nil` | — | isTombstone | PRODUCT |
| :1711 | `remoteHostName` | — | "On X — mirrored live over the mesh" | PRODUCT |
| :1724 | `summary.foldedHostLabel` | — | folded-host chip | PRODUCT |
| :1733/1739/1748/1764/1787 | `movedToName == nil` | auto/orchestra/autoship/unseen badges | suppressed on tombstone | PRODUCT |

**RootView: DRIFT 3 · IMPLICIT DRIFT 5 · OWNERSHIP 3 · PRODUCT 10**

### Other `Sources/NucleicApp` files (55 sites)

| file:line | branched on | LOCAL | REMOTE | class |
|---|---|---|---|---|
| ControlPanelView.swift:104 | `$0.holders.filter { $0.hostID == nil }` | local holders | peer holders dropped from the count | DRIFT |
| ControlPanelView.swift:194/453/508 | *(none)* `deadlockedSessions` | deadlock section | never | IMPLICIT DRIFT |
| ControlPanelView.swift:635 / :643 | `hostID: waiter.hostID` | opens local chat | opens peer chat origin-qualified | OWNERSHIP ✓ |
| ControlPanelView.swift:645 | `waiter.hostID/hostLabel` | — | host-tagged waiter row | OWNERSHIP ✓ |
| ControlPanelView.swift:999 | `holder.hostID == nil ? onRelease : nil` | Release button | **no Release for a peer holder** | DRIFT |
| Panels/WorkersPanel.swift:30 | *(none)* `workerSummaries(for:)` (`:11043`) | worker rows | **panel renders empty, not hidden** | IMPLICIT DRIFT |
| Panels/WorkersPanel.swift:61/202/390 | *(none)* `orchestraQueuedWorkers` (`:11552`) | queued badges | empty set | IMPLICIT DRIFT |
| Panels/WorkersPanel.swift:95 | `openSessionID == sub.id && openHostID == sub.hostID` | selection | origin-qualified | OWNERSHIP ✓ |
| Panels/WorkersPanel.swift:429 | *(none)* `workerLockEvents` (`:11145`) | lock timeline | empty | IMPLICIT DRIFT |
| Panels/PaneledChatView.swift:87 | *(none)* `store.project(...)?.rootPath` | project root | nil | IMPLICIT DRIFT |
| Panels/PaneledChatView.swift:100/102 | *(none)* `openTranscript`+`openApprovals` | plan detection | **works identically** | OWNERSHIP ✓ |
| Panels/PaneledChatView.swift:134-135 | *(none)* `workerAnchor`/`workerSummaries` | worker count badge | 0 | IMPLICIT DRIFT |
| Panels/PlanPanel.swift:27/34 | *(none)* transcript+approvals | plan panel | **works identically** | OWNERSHIP ✓ |
| TranscriptRow.swift:597 | *(none)* `store.project(...)?.rootPath` | path linkification | nil | IMPLICIT DRIFT |
| TranscriptRow.swift:3350 | *(none)* `orchestraQueuedWorkers` | queued worker rows | empty | IMPLICIT DRIFT |
| VersionPanelView.swift:303 / :717 | *(none)* `store.project(project.id)` | full project | nil, row skipped | IMPLICIT DRIFT |
| VersionPanelView.swift:383 | `guard !project.isRemote` | nvrsion actions | disabled | DRIFT |
| VersionPanelView.swift:480 | `guard !project.isRemote, store.project(...)` | trunk state | false | DRIFT |
| VersionPanelView.swift:514 | `if project.isRemote` | trunk panel | placeholder | DRIFT |
| VersionPanelView.swift:696 | `guard !summary.isRemote` | per-project row | excluded entirely | DRIFT |
| NewChatComposer.swift:363 / :380 / :409 / :430 / :683 | `isRemoteProject` (`:652` = `selectedSummary?.isRemote`) | local-machine glyph, "Here" | globe glyph, host label | PRODUCT ×5 |
| NewChatComposer.swift:645 | *(none)* `store.currentProject` (`:6099`) | correct project | **`projects.first`** when a remote chat is open | IMPLICIT DRIFT |
| NewChatComposer.swift:657 | `guard !summary.isRemote` | local `Project` for branch/ship affordances | nil → affordances absent | DRIFT |
| NewChatComposer.swift:668 / :676 | `peer.canAcknowledgeDispatch` (`:21259`) | — | dispatch offered only if advertised | CAPABILITY ✓ |
| NewChatComposer.swift:1637 | `if isRemoteProject` | local `startChat` | `startChatDirect` gated at `:13398` on `canStartChatDirect` | CAPABILITY ✓ |
| ProjectView.swift:266 | *(none)* `store.summaries(for: project)` | — | origin-aware pool | OWNERSHIP ✓ |
| ProjectView.swift:256-260 (policy) | — | settings sheet, Build/Run, digests, to-dos | **all four absent** ("stays absent rather than inert") | DRIFT |
| ProjectView.swift:322/341/369 | `project.hostLabel` | — | "Lives on X" | PRODUCT |
| NewChatPreparingView.swift:56 | *(none)* `store.project(pending.projectID)?.nvrsionActive` | true | false | IMPLICIT DRIFT |
| TodoView.swift:19-20, 83-84, 543-544, 612, 622 | *(none)* `store.projects` | project picker | **peer projects never listed** | IMPLICIT DRIFT |
| TodoView.swift:53 / :117 / :458 | *(none)* `store.project(projectID)` | project name | `"No project"` | IMPLICIT DRIFT |
| GitHubPullRequestCard.swift:25 | *(none)* `store.projects.first { $0.rootPath == root }` | project resolved | root unknown → unresolved | IMPLICIT DRIFT |
| PullRequestDetailView.swift:1343 / :1568 | *(none)* same pattern | resolves | fails | IMPLICIT DRIFT |
| Panels/PullRequestPanel.swift:19 | *(none)* `store.project(session.projectID)` | PR panel | empty | IMPLICIT DRIFT |
| NucleicApp.swift:498 / :504 | *(none)* `store.currentProject` + `hasKnowledgeGraph` | correct KG target | **wrong project** (`projects.first`) | IMPLICIT DRIFT |
| ObsidianSettingsTab.swift:88 / :91 | *(none)* `store.currentProject` | correct project | wrong/nil | IMPLICIT DRIFT |
| Sheets.swift:458 / :463 | *(none)* `isAnySessionRunning` + `promoteNvrsionTrunk` | gated promote | always-enabled / no-op | IMPLICIT DRIFT |
| Panels/EphemeralChatWindowView.swift:60 | *(none)* `store.liveSnapshot(sessionID)` | opens | `return` — window never opens | IMPLICIT DRIFT |
| Panels/KnowledgeGraphViewerWindow.swift:30 | *(none)* `store.hasKnowledgeGraph(project.id)` | opens | `return` | IMPLICIT DRIFT |
| RemoteAccessView.swift:52 / :528 | `meshPeers.first { $0.deviceID == mac.deviceID }` | — | presence dot | PRODUCT |
| RemoteAccessView.swift:516 / :522 | `pairedMacs`, `kind.canOwnSessions` | — | Mac roster | PRODUCT |
| RemoteAccessView.swift:654 | *(none)* `store.project(summary.projectID)?.name ?? ""` | project name | **blank** in transfer list | IMPLICIT DRIFT |
| RemoteAccessView.swift:672 / :684 | `moveSessionsToPeer` / `transferableSessions` | — | transfer UI | PRODUCT |
| ActivityFeedView.swift:132-133, 147-148 | `.transferredOut/.transferredIn` | — | "Moved to X" / "Arrived from X" | PRODUCT |
| SystemsPanelView.swift:13-18 | `inboundConnectedDeviceIDs ∪ meshPeers.connected` | — | unified device list | PRODUCT |
| Panels/HydrangeaMeshViewerWindow.swift:177/205, :288 | `store.meshPeers` | — | mesh diagnostics | PRODUCT ×2 |
| Panels/HydrangeaStoreViewerWindow.swift:128, :418 | `meshPeers`; mirrored-only project name | — | store diagnostics | PRODUCT ×2 |

### `Sources/NucleicCore/AppStore.swift` — UI-facing surface (51 sites)

| file:line | branched on | LOCAL | REMOTE | class |
|---|---|---|---|---|
| :824 → :16074 | `remote` present | real persisted `Session` | synthesized: `worktreePath nil`, `transcriptPath ""`, peer `projectID` | DRIFT (root cause) |
| :829 / :831 | `openHostID == nil` | offers/misroute live | forced to nil | DRIFT |
| :2182 `projectSummary(_:)` | local → peer dashboard → synthesized | `Project` | **peer project resolved** | OWNERSHIP ✓ (read seam) |
| :2275 `sessionsWaitingForAccess` | — | populated | always empty | IMPLICIT DRIFT |
| :2279 `deadlockedSessions` | — | populated | always empty | IMPLICIT DRIFT |
| :6072 `project(_:)` → :6079 `resolvedProject` | `projectsByID` | hit | **nil** | DRIFT (root cause) |
| :6094 `orchestraActive(_:)` | via projectSummary | works | **works** | OWNERSHIP ✓ |
| :6099 `currentProject` | `projectsByID[openSession.projectID]` else `projects.first` | correct | **silently wrong project** | DRIFT |
| :6327 `liveSnapshot(_:)` | controller | snapshot | nil | IMPLICIT DRIFT |
| :6413 `branches(in project: Project)` | takes local `Project` | branch list | unreachable | IMPLICIT DRIFT |
| :7411 / :7424 | `isLocalOpenSession: openHostID == nil` | suggestion | nil | DRIFT |
| :9883 `releaseOpenSessionLocks` | *(none)* | `forceReleaseLocks` | no-op | DRIFT |
| :10684 `summaries(for: ProjectSummary)` → :10730 `sessionPool(of:)` | project origin | local `summaries` | `remoteSummaries()` | OWNERSHIP ✓ (read seam) |
| :10895 `isAnySessionRunning(in:)` | local `summaries` | correct | always false | IMPLICIT DRIFT |
| :10933 `remoteSummaries()` | `meshPeers[].sessions` | — | builds `SessionSummary(wire:hostID:)` | OWNERSHIP ✓ |
| :11043 `workerSummaries(for:)` | `summaries` only | rows | **empty** | IMPLICIT DRIFT |
| :11062 `workerTokenRollup(for:)` | `summaries` | rollup | nil | IMPLICIT DRIFT |
| :11145 `workerLockEvents(for:)` | local notes | events | empty | IMPLICIT DRIFT |
| :11158 `workerAnchor(for:)` | local lineage | anchor | self | IMPLICIT DRIFT |
| :11166 `openSessionHasWorkers` | `summaries` | true/false | always false | IMPLICIT DRIFT |
| :11179 `sessionActivities` | local | populated | empty | IMPLICIT DRIFT |
| :11552 `orchestraQueuedWorkers` | local coordinators | populated | empty | IMPLICIT DRIFT |
| :12869 / **:12874** `respondToOpenApproval` | `openHostID` | controller | `respondRemoteApproval(id, decision, on: hostID)` | OWNERSHIP ✓ |
| :12897 / **:12900** `sendToOpenSession` | `openHostID` | controller + attachments | `sendRemoteInput(AgentInput(text:))` — **attachments dropped** | OWNERSHIP ✓ (partial) |
| :12997 `cancelOpenQueuedMessage` | `controllers[]` | cancels | **no remote arm** | DRIFT |
| :13011 `revertOpenSession` | `controllers[]` | reverts | no remote arm | DRIFT |
| :13060 `refreshOpenStatus` | `controllers[]` | refreshes | no-op (benign: mirror pushes) | DRIFT |
| :13067 `interruptOpenSession` | `openHostID` | controller | `sendCommand(.interrupt(id), to: hostID)` | OWNERSHIP ✓ |
| :13080 `interruptOpenSessionAndSendQueue` | `guard openHostID == nil` | works | refused — no reason-bearing wire verb | DRIFT |
| :13093 `skipOpenSessionToolCall` | `guard openHostID == nil` | works | refused | DRIFT |
| :13109 / **:13118** `resolveOpenSessionStall` | `meshPeers…canResolveProcessStall` | local resolve | `.resolveProcessStall` if advertised | CAPABILITY ✓ |
| :13135 `stopOpenSessionMonitors` | `guard openHostID == nil` | works | refused | DRIFT |
| :13148 `renameOpenSession` | via `sendToOpenSessionOwner` | local | `.renameSession` | OWNERSHIP ✓ |
| :13157 `openSessionIsOrchestra` | via `projectSummary` | works | **works** | OWNERSHIP ✓ |
| :13165/13181/13195/13213/13221/13229/13237 (model, effort, orchestra, auto, autoShip, shipBranch, archived) | via `sendToOpenSessionOwner` | local mutate | wire verb + optimistic apply | OWNERSHIP ✓ (7 verbs) |
| :13212 `setOpenSessionRoutingNote` | local by design | note | absent | PRODUCT |
| **:13255 `sendToOpenSessionOwner`** | — | — | send → optimistic `onSent` → `.listSessions`; on failure `lastError = "…'s Mac isn't reachable right now — nothing was changed."` | OWNERSHIP ✓ (the pattern) |
| :13268/13280/13288/13300/13319 `setSessionFavorite`, `setSessionArchived`, `renameSession`, `deleteSession` | `summary.hostID` | local | `sendToPeer` (`:13332`) | OWNERSHIP ✓ |
| :13314-13317 `acknowledgeAutoShipAlarm(_ summary:)` | `summary.hostID != nil` | acks | **explicitly refuses** | DRIFT |
| :13398 | `peer.canStartChatDirect` | — | `startChatDirect`, else legacy fallback (`:13356`) | CAPABILITY ✓ |
| :13840 `noteToOpenSession` | `ensureController` | writes note | nil → **silent no-op** | DRIFT |
| :13847 `integrateOpenSession` | `ensureController` | merges | silent no-op | DRIFT |
| :13863 `exportOpenSession` | `ensureController` | exports | silent no-op | DRIFT |
| :13879 `diagnosticReportForOpenSession` | `ensureController` | report | silent no-op | DRIFT |
| :14084 `discardOpenSession` | `openHostID` | local delete | `sendToPeer(.deleteSession)` | OWNERSHIP ✓ |
| :19324 `capabilities` (`canAcknowledgeDispatch` :19365, `canResolveProcessStall` :19386, `canStartChatDirect` :19414) | — | advertised set | — | CAPABILITY ✓ |
| :19968 / :19991 `transferDestinations` | peer presences | — | move targets | PRODUCT |
| :21259 dispatch gate | `peer.canAcknowledgeDispatch` | — | peer excluded if absent | CAPABILITY ✓ |
| :21605 `dispatchChatToMesh` | — | — | run-on-mesh | PRODUCT |
| :4325 / :4349 `ensureController` | `resolvedProject != nil` | controller | **always nil** | DRIFT (root cause) |

---

## 2. Counts

**By classification (162 sites):**

| classification | count | share |
|---|---|---|
| **IMPLICIT DRIFT** | **53** | 32.7% |
| **DRIFT** | **44** | 27.2% |
| OWNERSHIP (correct) | 28 | 17.3% |
| PRODUCT | 28 | 17.3% |
| CAPABILITY | 9 | 5.6% |

**97 of 162 sites (60%) are drift.** Only 9 sites are genuine capability gates.

**By file:**

| file | D | ID | CAP | OWN | PROD | total |
|---|---|---|---|---|---|---|
| NucleicCore/AppStore.swift | 18 | 12 | 4 | 14 | 3 | 51 |
| NucleicApp/SessionDetailView.swift | 15 | 13 | 2 | 5 | 0 | 35 |
| NucleicApp/RootView.swift | 3 | 5 | 0 | 3 | 10 | 21 |
| NucleicApp/NewChatComposer.swift | 1 | 1 | 3 | 0 | 5 | 10 |
| NucleicApp/VersionPanelView.swift | 4 | 2 | 0 | 0 | 0 | 6 |
| NucleicApp/ControlPanelView.swift | 2 | 1 | 0 | 2 | 0 | 5 |
| NucleicApp/Panels/WorkersPanel.swift | 0 | 3 | 0 | 1 | 0 | 4 |
| NucleicApp/RemoteAccessView.swift | 0 | 1 | 0 | 0 | 3 | 4 |
| NucleicApp/Panels/PaneledChatView.swift | 0 | 2 | 0 | 1 | 0 | 3 |
| NucleicApp/ProjectView.swift | 1 | 0 | 0 | 1 | 1 | 3 |
| NucleicApp/TranscriptRow.swift | 0 | 2 | 0 | 0 | 0 | 2 |
| NucleicApp/TodoView.swift | 0 | 2 | 0 | 0 | 0 | 2 |
| NucleicApp/Panels/HydrangeaMeshViewerWindow.swift | 0 | 0 | 0 | 0 | 2 | 2 |
| NucleicApp/Panels/HydrangeaStoreViewerWindow.swift | 0 | 0 | 0 | 0 | 2 | 2 |
| 12 single-site files¹ | 0 | 9 | 0 | 1 | 2 | 12 |

¹ PullRequestDetailView, Panels/PullRequestPanel, GitHubPullRequestCard, NucleicApp.swift, ObsidianSettingsTab, Sheets, NewChatPreparingView, Panels/EphemeralChatWindowView, Panels/KnowledgeGraphViewerWindow (all IMPLICIT DRIFT); Panels/PlanPanel (OWNERSHIP ✓); ActivityFeedView, SystemsPanelView (PRODUCT).

---

## 3. AppStore members the SwiftUI layer reads that are populated ONLY for locally owned sessions

These are the implicit-drift sources. Every one has **no branch at either end** — the view reads it, gets an empty/nil/wrong value, and renders as if the peer chat simply had nothing.

| AppStore member | decl | why it's local-only | views that read it |
|---|---|---|---|
| `project(_:)` / `resolvedProject(_:)` | :6072 / :6079 | `projectsByID` keyed on *this Mac's* ProjectIDs | **SessionDetailView** :268, :642, :731, :1513, :1665, :1760, :1767, :1867, :4179, :4334, :4350, :5802; **RootView** :256, :264, :959; **TranscriptRow** :597; **VersionPanelView** :303, :384, :480, :696, :717; **TodoView** :53, :117, :458; **Panels/PaneledChatView** :87; **Panels/PullRequestPanel** :19; **NewChatComposer** :658; **NewChatPreparingView** :56; **RemoteAccessView** :654 |
| `currentProject` | :6099 | falls back to `projects.first` | **NucleicApp.swift** :498, :504; **ObsidianSettingsTab** :88, :91; **NewChatComposer** :645 |
| `projects` | (array) | local `Project` records only | **TodoView** :20, :84, :544, :612, :622; **GitHubPullRequestCard** :25; **PullRequestDetailView** :1343, :1568 |
| `workerSummaries(for:)` | :11043 | filters `summaries` on `spawnedBySessionID`; lineage not on the wire | **Panels/WorkersPanel** :30; **Panels/PaneledChatView** :135; **SessionDetailView** :3100, :3124 |
| `workerTokenRollup(for:)` | :11062 | same | **SessionDetailView** :1696 |
| `workerLockEvents(for:)` | :11145 | local note store | **Panels/WorkersPanel** :429; **SessionDetailView** :3129 |
| `workerAnchor(for:)` | :11158 | local lineage | **Panels/PaneledChatView** :134 |
| `openSessionHasWorkers` | :11166 | reads `summaries` | **RootView** :373 |
| `orchestraQueuedWorkers` | :11552 | local coordinators | **Panels/WorkersPanel** :61, :202, :390; **SessionDetailView** :3100, :3123; **TranscriptRow** :3350 |
| `sessionActivities` | :11179 | local | activity surfaces |
| `sessionsWaitingForAccess` | :2275 | local lock manager | **RootView** :1382; **SessionDetailView** (waiting chip) |
| `deadlockedSessions` | :2279 | local lock manager | **RootView** :593; **ControlPanelView** :194, :453, :508 |
| `isAnySessionRunning(in:)` | :10895 | local `summaries` | **SessionDetailView** :654; **RootView** :1063; **Sheets** :458 |
| `liveSnapshot(_:)` | :6327 | `controllers[]` | **RootView** :875, :887; **Panels/EphemeralChatWindowView** :60 |
| `branches(in:)` | :6413 | takes a local `Project` | **SessionDetailView** :1772; **NewChatComposer** |
| `hasKnowledgeGraph(_:)` | (local index) | local | **NucleicApp.swift** :504; **ProjectView** :98; **Panels/KnowledgeGraphViewerWindow** :30 |
| `openSession.worktreePath` / `.transcriptPath` | :16077 / :16086 | `nil` / `""` by construction | **SessionDetailView** :645, :684, :685, :692 |

The two highest-leverage single fixes in this list: **`SessionDetailView.swift:268`** should read `store.projectSummary(...)?.nvrsionActive` (the origin-aware value already exists), and **`AppStore.swift:6099` `currentProject`** should resolve through `projectSummary` rather than falling back to `projects.first` — today a remote chat silently retargets the Knowledge-Graph and Obsidian actions at an unrelated local project.

---

## 4. AppStore methods that ALREADY route to the owner — the existing common API

**The mutation seam: `sendToOpenSessionOwner(_ make: (SessionID) -> ClientMsg, onSent: () -> Void) async -> Bool` — `AppStore.swift:13255-13266.`** Send the wire verb, apply the optimistic local edit, follow with `.listSessions`; on failure set `lastError = "…'s Mac isn't reachable right now — nothing was changed."` **This is the pattern to generalize.**

Routed through it (open-session verbs):

| method | line | wire verb |
|---|---|---|
| `renameOpenSession(to:)` | :13148 | `.renameSession` |
| `setOpenSessionModel(_:)` | :13165 | `.setSessionModel` |
| `setOpenSessionEffort(_:)` | :13181 | `.setSessionEffort` |
| `setOpenSessionOrchestra(_:)` | :13195 | `.setSessionEffort` (supervisor) |
| `setOpenSessionAuto(_:)` | :13213 | `.setSessionAuto` |
| `setOpenSessionAutoShip(_:)` | :13221 | `.setSessionAutoShip` |
| `setOpenSessionShipBranch(_:)` | :13229 | `.setSessionShipBranch` |
| `setOpenSessionArchived(_:)` | :13237 | `.setArchived` |

Routed through `sendToPeer(_:host:about:)` — **`AppStore.swift:13332`** (summary-shaped sidebar verbs):

| method | line |
|---|---|
| `setSessionFavorite(_ summary:_:)` | :13280 |
| `setSessionArchived(_ summary:_:)` | :13288 (closes the open chat *origin-qualified* on `openHostID == hostID`) |
| `renameSession(_ summary:to:)` | :13300 |
| `deleteSession(_ summary:)` | :13319 |
| `discardOpenSession()` | :14084 |

Hand-rolled owner arms (not yet using either helper):

| method | line | remote arm |
|---|---|---|
| `respondToOpenApproval(_:_:)` | :12874 | `markApprovalAnswered` + `respondRemoteApproval(id, decision, on: hostID)` |
| `sendToOpenSession(_:attachments:)` | :12900 | `sendRemoteInput(AgentInput(text:), to:on:)` — **attachments are dropped** |
| `interruptOpenSession()` | :13067 | `sendCommand(.interrupt(id), to: hostID)` |
| `resolveOpenSessionStall(_:kill:)` | :13109-13124 | capability-gated `.resolveProcessStall` |

Origin-aware **read** accessors (the read-side half of the existing common API):

| accessor | line | how |
|---|---|---|
| `projectSummary(_:)` | :2182 | local `Project` → peer `dashboard.projects` → synthesized from `peer.sessions` |
| `summaries(for project: ProjectSummary)` | :10684 | delegates to `sessionPool` |
| `sessionPool(of:)` | :10730 | **the union point**: local `summaries` ∪ `remoteSummaries()` |
| `remoteSummaries()` | :10933 | `SessionSummary(wire:hostID:)` from `meshPeers[].sessions` |
| `orchestraActive(_ summary:)` | :6094 | resolves via `projectSummary` |
| `openSessionIsOrchestra` | :13157 | resolves via `projectSummary` |
| `openTranscript` / `openTranscriptSettledHistory` / `openApprovals` / `openStalls` | :898 / :902 / :929 / :937 | fully mirrored — **origin-neutral, already correct** |
| `localProjectID(forPeerProject:on:named:)` | :2158 | peer ProjectID → local ProjectID |
| `remoteSessionLocation(_:)` | :2210 | — |

The transcript/approval/stall triad and the two projectSummary-based predicates prove the target state is reachable: `Panels/PlanPanel.swift:27,34` and `SessionDetailView.swift:3011` are views with **zero origin awareness that already work identically** on both sides.

---

## 5. The natural seam

**Yes — there is one, and one of the two halves already exists.**

### The candidate seam: a `SessionProjection` resolved from `(openSessionID, openHostID)`

The right shape is a value type served by a single AppStore accessor, e.g.

```
public func projection(for id: SessionID, on hostID: String?) -> SessionProjection
public var openProjection: SessionProjection   // == projection(for: openSessionID, on: openHostID)
```

that carries the union of what the detail view actually needs: `session`, `project: ProjectSummary?`, `worktreePath`, `defaultBranch`, `shipBaseBranch`, `nvrsionActive`, `isNucleicControlled`, `workers`, `queuedWorkers`, `lockHolders`/`lockWaits`, `deadlocked`, `diffStat`, `pullRequest`, `capabilities: WireCapabilities` — filled from the local controller when `hostID == nil` and from the mirrored `PeerClient` state otherwise.

**Precedent A — the read half already exists in this codebase.** `sessionPool(of:)` at `AppStore.swift:10730` is exactly this pattern for *sidebar rows*: one accessor, two backing stores, one identical shape out. `projectSummary(_:)` at `:2182` is the same for *projects*. `SessionSummary` is already the wire-neutral row type. Extending `ProjectSummary` (which already carries `nvrsionActive`, `isNucleicControlled`, `defaultBranch`, `branches`, `hostLabel`) and adding a peer-side `worktreePath`/`shipBaseBranch` to `WireSessionSummary` is the minimum backing change.

**Precedent B — the iOS remote client already implements the whole idea.** `ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift` is a pure remote client that shows *N* Macs with **no host selector at all**:
- `openSessionHostID` — `RemoteStore.swift:627`, the exact analogue of `openHostID`, set from `connection(owningSession:)?.hostID` at `:2235`/`:2270`
- `contextConnection` — `:1051-1058`: "*the connection whose projection drives the host-specific flat values (capabilities, scope, catalog, connectivity, host name): the open session's Mac while a transcript is open*"
- `rebuildAggregate()` — `:1714-1775`: merges every host's projection into flat `@Published` state, with host-specific values **following the open session's Mac** (`:1753` capabilities, `:1760-1764` connectivity + scope)
- consequence: its views branch on **capability** (`conn.capabilities.canStreamComposer` :474, :515; `canAcknowledgeDispatch` :333; `canListPeers` :618) and **never on "is this remote"** — because everything is remote.

That is the target architecture stated as working code. The macOS app has the same discriminator (`openHostID`), the same capability record (`WireCapabilities`, `AppStore.swift:19324`), and the same mutation router (`sendToOpenSessionOwner`, `:13255`) — it is missing only `contextConnection`'s read-side equivalent.

### Named candidates, with `file:line`

| candidate | where | verdict |
|---|---|---|
| `AppStore.sessionPool(of:)` | AppStore.swift:10730 | **best base for the read seam** — generalize from `[SessionSummary]` to a per-session projection |
| `AppStore.projectSummary(_:)` | AppStore.swift:2182 | **already the project half**; make it the *only* project resolver the UI touches and delete `project(_:)` (:6072) from UI reach |
| `AppStore.sendToOpenSessionOwner` | AppStore.swift:13255 | **the mutation seam, already correct** — extend to the 12 verbs currently lacking a remote arm |
| `AppStore.capabilities` / `PeerClient.PeerPresence` | AppStore.swift:19324; used at :13118, :13398, :21259 | the legitimate branch axis; the *only* thing views should ever gate on |
| `SessionDetailView.projectionCache` | SessionDetailView.swift:105, :1856 | already an origin-neutral **transcript** projection — name-adjacent but a different layer; don't overload it |
| `AppStore.openSession` + `remoteSession(from:)` | AppStore.swift:954, :16074 | the existing *degenerate* projection — this is what should grow into `SessionProjection` rather than staying a display-only stub with `worktreePath: nil` |

### Views that would have to change to consume it

**Must change (they hold the drift):**
- `SessionDetailView.swift` — 28 drift sites. Replace `store.project(session.projectID)` (12 call sites) with `projection.project`; delete the 13 `store.openHostID == nil` guards at :515, :1695, :2972, :3001, :3033, :3045, :3056, :3098, :3115, :3700, :3947 and re-gate the two that are genuinely optional on `projection.capabilities` (Skip → a new `canSkipToolCall`; Interject → a new `canInterruptWithReason`). Keep :3886 (owner-only reconcile) and :3018/:3025 (already capability-gated).
- `Panels/WorkersPanel.swift`, `Panels/PaneledChatView.swift:134-135`, `TranscriptRow.swift:3350` — consume `projection.workers` / `projection.queuedWorkers` instead of `store.workerSummaries` / `orchestraQueuedWorkers`. Requires worker lineage (`spawnedBySessionID`, `rootSpawnedBySessionID`) on the wire — the single largest backing prerequisite.
- `ControlPanelView.swift:104, :999` — drop the `hostID == nil` filters once a `.releaseLocks` wire verb exists.
- `VersionPanelView.swift:383, :480, :514, :696` — drop `!project.isRemote` once nvrsion state rides `ProjectSummary`.
- `TodoView.swift`, `GitHubPullRequestCard.swift:25`, `PullRequestDetailView.swift:1343/:1568`, `Panels/PullRequestPanel.swift:19`, `NucleicApp.swift:498`, `ObsidianSettingsTab.swift:88` — switch from `store.projects` / `store.currentProject` to `projectSummary`-backed lists.
- `RootView.swift:373, :593, :875, :887, :959, :1063, :1382, :1402, :1415` — consume projection-backed badges.

**Need no change (already origin-neutral — the proof the seam works):** `Panels/PlanPanel.swift`, `Panels/PaneledChatView.swift:100-102`, the whole transcript rendering path, `SessionDetailView.swift:3011` (stall card), `:844` (isControlProject), `:1381`/`WorkersPanel:95` (origin-qualified selection).

**Should stay branched (genuine PRODUCT):** `RootView` host chips/tombstones (10 sites), `NewChatComposer` dispatch UI (5 sites), `RemoteAccessView`, `ActivityFeedView`, `SystemsPanelView`, the two Hydrangea diagnostics windows.

### Sequencing note

The seam is cheap on the read side (`sessionPool`/`projectSummary` already exist) and expensive on the wire side. Ordered by ratio of drift removed to wire surface added:

1. **Zero wire cost** — `SessionDetailView.swift:268` → `projectSummary`; `AppStore.swift:6099` `currentProject` → `projectSummary`. Fixes 2 real bugs today.
2. **`ProjectSummary` already carries the fields** — route `nvrsionActive`, `isNucleicControlled`, `defaultBranch`, `branches` through it: unblocks ~14 IMPLICIT DRIFT sites in SessionDetailView/VersionPanelView/TodoView.
3. **Add `worktreePath` + `shipBaseBranch` to `WireSessionSummary`** — unblocks Terminal/Finder/Copy-path/`targetBranch` label (5 sites).
4. **Add wire verbs behind new `WireCapabilities` flags** for `releaseLocks`, `integrate`, `export`, `diagnosticReport`, `note`, `skipToolCall`, `interruptWithReason`, `stopMonitors`, `cancelQueuedMessage`, `revert`, `acknowledgeAutoShipAlarm` — all 11 route through the existing `sendToOpenSessionOwner` (:13255) with no new plumbing, and convert 11 DRIFT sites into CAPABILITY sites (correctly degrading against an older peer, exactly as stall-resolution already does).
5. **Worker lineage on the wire** — last, largest; converts the remaining 9 worker-related IMPLICIT DRIFT sites.

**Not silently-degraded but actively misleading, and worth fixing first regardless of sequencing:** `SessionDetailView.swift:696` (Git ▸ "Release File Locks" posts *"Released file locks — agents waiting on these files can proceed"* into the transcript while both the release and the note are no-ops), and `:669`/`:1760` ("Merge into **main**" shown for a peer project whose default branch is something else, on menu items that do nothing).
