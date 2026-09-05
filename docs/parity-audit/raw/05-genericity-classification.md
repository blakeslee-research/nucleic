<!-- Raw worker report captured 2026-09-03 by the supervising session. Read-only source material for docs/UI_PARITY_AUDIT.md; line numbers are as of commit ade56ce61 on dev. -->

## Hydrangea vocabulary audit: what of the parity plan is generic, and what is Nucleic

**Read-only run — no file was modified.** Every claim below cites `file:line` in the worktree at `nucleic/brisk-harbor-ibis-uame`.

---

## 0. Headline

The owner's instinct is right, but the proposed wire surface is much larger than the actual gap. Three things came out of the read:

1. **~40% of the proposed additions already exist.** `nvrsionActive`, `defaultBranch`, `branches` are already on `WireProject` (`Sources/NucleicProtocol/Sync/Dashboard.swift:82`, `:72`, `:89`). Attachments on remote input already exist end-to-end (`Sources/NucleicProtocol/CoreIdentifiers.swift:176-179`). `integrate` is already a `ClientMsg` case (`Sources/NucleicProtocol/Sync/MessageEnvelope.swift:47`). Revert already has `SessionSummary.revertEpoch` (`Sources/NucleicProtocol/Sync/WireMessages.swift:706`) plus `HostMsg.transcriptReverted`. **The per-host lock projection already exists and is already host-attributed** — `AppStore.swift:10432` folds `hydrangeaNode.diagnostics.lockFold(projectUUID:)` into `LockParticipant(hostID:hostLabel:)` (`Sources/NucleicCore/Conflict.swift:146-147`) and `WaitingSession(hostID:hostLabel:)` (`:228-229`).

2. **A large share of the remaining drift is not a wire problem at all.** The clearest proof is `Sources/NucleicApp/RootView.swift:1412-1414`, whose own comment says: *"the wire verb (`ClientMsg.markSessionDone`) exists and phones use it, but this sidebar doesn't yet track `canMarkSessionDone` per peer, so a peer's row stays hidden."* The vocabulary is there; the Mac just never learned to read `WireCapabilities` per peer the way `SessionDetailView.swift:3016-3020` does for `canResolveProcessStall`. That is a Nucleic client bug, not an SDK extension.

3. **The genuinely new generic vocabulary is small: 5 SessionSummary fields, 1 WireProject field, 4 verbs.** Everything else is either already carried, or Nucleic residue that should live in a Nucleic-owned layer on both ends.

---

## 1. What Hydrangea already owns (the precedent baseline)

`hydrangea/docs/HYDRANGEA_SDK_DESIGN.md:51-53` (Goal 5): *"Hydrangea owns the vocabulary. The entire wire vocabulary — including chat, dashboard, and approval messages — and the canonical session/project/worktree/transcript descriptor types are Hydrangea's."*

`:70-72` (non-goal): *"Not absorbing the app. Agent backends, container and sandbox management, **Orchestra supervision**, and all UI stay in Nucleic. Hydrangea schedules and moves work; **it does not run agents**."*

`:472-473` (§3.4 rule): *"if a viewer window or the phone renders it, it is SDK vocabulary; if only the Mac GUI renders it (palettes, panel layout), it is not."*

Those two pull in opposite directions and that tension is the whole question. The §3.4 rule taken literally makes *everything* SDK vocabulary, because the phone renders autoship state today. The §1 non-goal says Orchestra is out. The resolution has to come from a third criterion — "would a second, different product need it" — which is what the classification below applies.

**The SDK facade already ingests more Nucleic vocabulary than the wire does.** `HYDRANGEA_SDK_DESIGN.md:318-333` (as-built note on `HydrangeaDurabilityDataSource`) records that `HydrangeaLockContext` is project-keyed and carries `HydrangeaLockProjectContext(uuid, rootPath, defaultBranch, isNucleicControlled, resolvedTrunkPath)` plus `HydrangeaLockSessionContext(sessionID, liveness, worktreePath, branch, parentRef, rootRef, domainRef, domainOrigin, isNvrsionTrunkSession, lockOwnerSessionID)`. So `worktreePath`, `rootPath`, nvrsion-ness, and the Orchestra supervisor's lock ownership **already cross the facade** — just not the wire. Whatever the owner decides, that boundary is already porous and worth naming.

**Already-Nucleic-flavoured fields on the wire today** (the owner's "some arguably Nucleic-specific already"):

| existing field | file:line | honest classification |
|---|---|---|
| `autoShip` | `WireMessages.swift:753` | NUCLEIC — "ship when the turn ends" is a Nucleic product policy |
| `shipBranch` | `WireMessages.swift:755` | AGENT-GENERIC (a per-session merge target is reasonable for any agent host) |
| `routedPurpose` | `WireMessages.swift:749` | NUCLEIC — the Intelligence router's purpose taxonomy is Nucleic's |
| `routedLevel` | `WireMessages.swift:748` | NUCLEIC — "the rail's stop" is a Nucleic UI concept named on the wire |
| `isNucleicControlled` | `Dashboard.swift:77` | NUCLEIC — the name is literally the product |
| `nvrsionActive` | `Dashboard.swift:82` | NUCLEIC — nvrsion is a Nucleic feature |
| `sandboxed` | `Dashboard.swift:85` | AGENT-GENERIC |

So the precedent cuts both ways: the wire has already absorbed 4-5 clearly-Nucleic concepts. Adding 12 more is a difference of degree, not of kind — but it is a big enough degree that the owner is right to stop and ask.

---

## 2. Classification: every proposed field and verb

### 2.1 `SessionSummary` additions (`WireMessages.swift:691`)

| item | what it means | who consumes it | class | precedent in current DTOs | generic form exists? |
|---|---|---|---|---|---|
| `spawnedBySessionID` | direct parent in the spawn tree | Workers panel (`WorkersPanel.swift:30`), composer worker card (`SessionDetailView.swift:3100`), sidebar nesting | **GENERIC** | none — closest is `arrivedFrom` (`:783`), which is *device* lineage, not session lineage | already generic. Call it `parentSessionID` |
| `rootSpawnedBySessionID` | tree root, so an intermediate worker's panel still rolls up | `workerSummaries(for:)` (`AppStore.swift:11043`) | **GENERIC** | none | `rootSessionID`. Derivable client-side from `parentSessionID` if every ancestor is published — publishing it is a denormalization for correctness under partial mirrors, not new vocabulary |
| `isQueued` | worker prepared but parked on a concurrency slot | `WorkerRunState(summary:isQueued:)` (`WorkersPanel.swift:202`, `:390`), `WorkerProgress` (`SessionDetailView.swift:3100`) | **AGENT-GENERIC** | `SessionStatus` + `TurnDisposition` (`:696`) already refine liveness | **yes, and this is the right fix.** `AppStore.orchestraQueuedWorkers` is a memory-only `Set<SessionID>` (`AppStore.swift:11552`) that isn't even persisted locally. It should be a `SessionStatus` case (`.queued`) or a `TurnDisposition`, not a bool named after Orchestra |
| worker task label | the short label passed to `nucleic_worker` | Workers panel rows | **NUCLEIC** | `title` (`:698`) already exists and is the same string in practice | **already generic — use `title`.** This row should be dropped |
| `worktreePath` | absolute checkout path of the session | projection token (`SessionDetailView.swift:1867`), paneled chat (`PaneledChatView.swift:87`), file pickers | **GENERIC** | `branch` (`:699`) is the sibling half of the same fact; `HydrangeaLockSessionContext.worktreePath` already crosses the facade (`HYDRANGEA_SDK_DESIGN.md:318-333`) | already generic |
| `createdAt` | session creation time | worker ordering (`AppStore.swift:11047` sorts by `createdAt`) | **GENERIC** | `updatedAt` (`:761`), `lastUserMessageAt` (`:767`) — the same class, already carried | already generic. Today `init(wire:hostID:)` fakes it as `wire.updatedAt` (`AppStore.swift:421`), which silently reorders peer worker lists |
| `shipBaseBranch` | the branch manual Integrate merges into | header target label (`SessionDetailView.swift:1758-1761`) | **AGENT-GENERIC** | `shipBranch` (`:755`) already carried | **partly redundant.** `Session.shipBaseBranch(in:)` (`Sources/NucleicCore/Session.swift:431`) is *derived*: `storedShipOverride → project.autoShipBranch → parentRef → project.defaultBranch`. Three of four inputs are already on the wire; the missing one is `parentRef`. Carry **`parentRef`** (GENERIC — "what I branched from") and let the viewer derive |
| `orchestraBatch` | worker's batch label for `nucleic_supervise {batch}` | Workers panel grouping | **NUCLEIC** | none | a generic `group: String?` would carry the bytes, but nothing generic *consumes* it — grouping semantics are Orchestra's. See §4 |
| `orchestraSequence` | ordinal within a serialized sequence | Workers panel ordering | **NUCLEIC** | none | `createdAt` already orders. This exists only because `OrchestraSequencePlacement` needs stable slots |
| `autoShipFailed` | autoship errored, sidebar alarm | sidebar amber pulse + Acknowledge (`RootView.swift:1402`) | **NUCLEIC** | `autoShip` (`:753`) — same product feature | no |
| `autoShipConflict` | autoship hit a merge conflict | same | **NUCLEIC** | same | no |
| `lastEventWasAutoship` | last transcript event was an autoship note | sidebar row subtitle | **NUCLEIC** | none | no — and it's a *rendering* detail, exactly the §3.4 "only the Mac GUI renders it" case |

**Verdict on SessionSummary: 4 GENERIC (`parentSessionID`, `rootSessionID`, `worktreePath`, `createdAt`), 1 GENERIC substitute (`parentRef` in place of `shipBaseBranch`), 1 AGENT-GENERIC (`isQueued`, better as a `SessionStatus` case), 1 redundant (worker label → `title`), 5 NUCLEIC.**

### 2.2 `WireProject` additions (`Dashboard.swift:69`)

| item | who consumes it | class | status |
|---|---|---|---|
| `nvrsionActive` | `SessionDetailView.swift:268`, `NewChatPreparingView.swift:56` | NUCLEIC | **already exists** — `Dashboard.swift:82` |
| `defaultBranch` | `SessionDetailView.swift:3259` | GENERIC | **already exists** — `Dashboard.swift:72` |
| `branches` | composer base-branch picker | GENERIC | **already exists** — `Dashboard.swift:89` |
| `rootPath` | `VersionPanelView.swift:384`, `GitHubPullRequestCard.swift:25`, `PullRequestDetailView.swift:1343`/`:1568`, projection token `SessionDetailView.swift:1867` | **GENERIC** | genuinely missing from both `WireProject` and `ProjectSummary` (`Sources/NucleicCore/Project.swift:1560-1580`). Note: a peer's `rootPath` is a path on *another machine* — useful as an identity key and a label, never as something to open |
| `shipBaseBranch` | header target | AGENT-GENERIC | `Project.autoShipBranch` (`Project.swift:1409`) is the project-level input to the derivation. Fold into the `parentRef` answer above rather than adding a second precomputed field |
| `hasKnowledgeGraph` | `NucleicApp.swift:504`, `ProjectView.swift:98` | **NUCLEIC** | I was wrong earlier that no symbol exists — it does, at `AppStore.swift:4567`, and it is `projectID != Self.ephemeralProjectID`. It is a one-line local predicate about a pseudo-project, not project state worth a wire field |

**Verdict on WireProject: 1 genuinely new GENERIC field (`rootPath`). Three already exist. Two should not be added.**

### 2.3 `SessionSnapshot` addition (`WireMessages.swift:905`)

| item | who consumes it | class | note |
|---|---|---|---|
| supervisor's approvals across its spawn tree | supervisor chat's attention rollup | **AGENT-GENERIC** | Current `SessionSnapshot` carries `summary, recentEvents, pendingApprovals, cursor, toolSummaries` — per-session only. But once `parentSessionID`/`rootSessionID` are on `SessionSummary`, and every session in the tree is already in `sessionList`, **the viewer can compute this itself** from `pendingApprovalCount` (`:711`). No new field needed. The same is true of `workerTokenRollup` (`AppStore.swift:11060`), which is already a pure client-side fold over `workerSummaries` |

### 2.4 Per-host lock projection

| item | who consumes it | class | status |
|---|---|---|---|
| holders + waiters, host-attributed | Control panel (`ControlPanelView.swift:999`) | AGENT-GENERIC | **already exists.** `AppStore.swift:10429-10465` folds the Hydrangea lock ledger per project and builds `LockParticipant(hostID:hostLabel:)`; `openLockParticipant` (`:10526`) even routes a click to the owning host |
| deadlocks | `store.deadlockedSessions` → toolbar alarm (`ControlPanelView.swift:194`, `:453`, `:508`, `RootView.swift:593`) | **AGENT-GENERIC** | genuinely local-only: `deadlockedSessions = await lockManager.deadlockedSessions()` (`AppStore.swift:8145`, `:8189`, `:9260`). Same for `sessionsWaitingForAccess = Set(raw.waits.map(\.session))` (`:9259`). The *mesh* snapshot is truthful; these two derived sets are not. **This is a Nucleic fold bug, not missing wire vocabulary** — the ledger already carries every waiter and holder needed to run the cycle detector mesh-wide |

**Verdict: nothing new on the wire. One local fold to widen.**

### 2.5 Owner verbs

| verb | what it does | consumer | class | status / precedent |
|---|---|---|---|---|
| `integrate` | squash-merge session → base | header menu | AGENT-GENERIC | **already exists** — `MessageEnvelope.swift:47` |
| attachments on remote input | send files with a message | composer | GENERIC | **already exists** — `AgentInput.Part.attachment(WireAttachment)`, `CoreIdentifiers.swift:176-179`, and its doc says it is *"only ever originated by a remote (the phone)"* |
| `releaseLocks` | force-release a session's locks | Control panel (`ControlPanelView.swift:999`, gated `holder.hostID == nil`) | AGENT-GENERIC | **half exists.** `ClientMsg.hydrangeaLockRelease` (`MessageEnvelope.swift:139`) already releases a *Hydrangea-domain* lock and the app already sends it (`AppStore.swift:7693`, `:7726`). The gap is the local `LockManager` engine, which has no wire release |
| `skipToolCall` | skip a running tool call | `SessionDetailView.swift:2971-2973` | **AGENT-GENERIC** | `SessionController.skipToolCall` (`SessionController.swift:2563`), `Backend.skipToolCall` (`Backend.swift:1542`). Any agent host has tool calls to skip. Comment at `:2982` says plainly: *"there is no remote Skip command yet"* |
| `interruptWithReason` | interrupt + inject a reason | "Interject" (`SessionDetailView.swift:3700`) | **AGENT-GENERIC** | `ClientMsg.interrupt(SessionID)` (`:13`) already exists — this is one optional `String?` on an existing verb, not a new verb |
| `stopMonitors` | end armed background watches | `SessionDetailView.swift:3947` | **AGENT-GENERIC** | `TurnDisposition.waitingBackground` (which drives `isMonitoring`, `:3086-3088`) is **already on the wire** via `disposition` (`WireMessages.swift:696`). A viewer can already *see* the state and cannot act on it — the asymmetric case |
| `revert` | rewind transcript to a seq | `SessionDetailView.swift:2967-2968` | **AGENT-GENERIC** | `revertEpoch` (`:706`) + `HostMsg.transcriptReverted` already exist; only the *command* is missing. `SessionController.revert(toSeq:)` at `SessionController.swift:2326` |
| `note` | append a UI note to a transcript | `noteToOpenSession` ×9 in `SessionDetailView.swift` | **NUCLEIC** | every call site is the outcome line of a *Nucleic* action (`:4339` "Integrated trunk →", `:4368` "Opened worktree in Terminal"). If the owner verbs move, the notes move with them |
| `export` | export a transcript | — | **NUCLEIC** | I found no `export` implementation in `NucleicCore`; the nearest is `diagnosticReportForOpenSession` (`AppStore.swift:13879`). Product feature |
| `diagnosticReport` | build a session diagnostic bundle | `SessionDetailView.swift:4413` | **NUCLEIC** | `AppStore.swift:13879`/`:13932`. `HYDRANGEA_SDK_DESIGN.md:498` has its own diagnostics-are-API section — Hydrangea's diagnostics are Hydrangea's, not this |
| `acknowledgeAutoShipAlarm` | quiet the amber sidebar pulse | `RootView.swift:1402-1405` | **NUCLEIC** | `AppStore.swift:13314`, `:13512`. The comment at `RootView.swift:1400` states it: *"Local-only: the mesh wire has no acknowledge verb"* |
| `promoteTrunk` / nvrsion actions | promote nvrsion trunk / one chat | `SessionDetailView.swift:4334`, `:4350` | **NUCLEIC** | nvrsion is a Nucleic feature by name |
| `openPullRequest` | open a GitHub PR | `AppStore.swift:22695`, `:22841` | **NUCLEIC** | `WorktreeManager.openPullRequest` (`Git/WorktreeManager.swift:951`). Forge integration is product |
| build/run controls | detect and run project build commands | `BuildRunControls` (`SessionDetailView.swift:643`, `ProjectView.swift:95`) | **NUCLEIC** | `BuildRunDetector.detect(in:)` (`BuildRunPanel.swift:40`). A whole subsystem |
| autoship PR suggestion actions | act on the post-ship "open a PR?" card | `SessionDetailView.swift:3045` | **NUCLEIC** | product |
| context-switch offer actions | accept/decline "move this to another project" | `SessionDetailView.swift:3033` | **NUCLEIC** | `ContextSwitchOffer` (`ContextSwitchCanaryLog.swift:23`) |
| project-misroute actions | act on the wrong-project halt | `SessionDetailView.swift:3056` | **NUCLEIC** | `ProjectMisroute.swift`, `docs/PROJECT_MISROUTE.md` |

**Verdict on verbs: 2 already exist; 5 AGENT-GENERIC (4 genuinely new, 1 a parameter on an existing verb); 10 NUCLEIC.**

---

## 3. The minimal generic core

Strict reading — err toward NUCLEIC unless a second, different product would plausibly need it. Ask: *would a Codex-only host, a CI-runner mesh, or a non-Nucleic agent viewer need this to render a session tree and route a command?*

### 3.1 Additions to `SessionSummary` — 4 fields

```
parentSessionID: SessionID?     // direct spawn parent
rootSessionID: SessionID?       // tree root (denormalized for partial mirrors)
worktreePath: String?           // this session's checkout, on its owner
createdAt: Date                 // real creation time, not updatedAt
parentRef: String?              // what this branched from — completes shipBaseBranch derivation
```

That is genuinely 5, and `parentRef` is the marginal one; drop it and a viewer's Integrate target label falls back to `defaultBranch`, which is wrong only for stacked branches.

### 3.2 One `SessionStatus` / `TurnDisposition` refinement

A `.queued` state — *prepared but parked on a host-side concurrency slot*. Not a bool called `isQueued`, and nothing named Orchestra. `TurnDisposition.waitingBackground` is the exact precedent: a host-side wait state already named generically on the wire.

### 3.3 Addition to `WireProject` — 1 field

```
rootPath: String    // identity key + label; a path on the owner's disk
```

### 3.4 Four new `ClientMsg` verbs + one parameter

```
case skipToolCall(SessionID, ToolCallID)
case revert(SessionID, toSeq: UInt64)
case stopBackgroundWatches(SessionID)
case releaseLocks(SessionID, paths: [String]?)   // engine-level; hydrangeaLockRelease covers the domain case
case interrupt(SessionID, reason: String? = nil) // extend the existing verb, not a new one
```

Each gated on a new `WireCapabilities.can*` bit, following the 31 already there (`WireMessages.swift:149`).

### 3.5 One local fix, no wire change

Widen `deadlockedSessions` and `sessionsWaitingForAccess` (`AppStore.swift:9259-9260`) to run over the same mesh-wide ledger fold that `lockQueueSnapshot` already uses (`:10429-10465`). The data is present; only the derivation is local.

**That is the whole generic core: 5 fields, 1 enum case, 4 verbs, 1 parameter, 1 local fold fix.** Every one of them a viewer for *any* agent-running host would want, and none of them names a Nucleic feature.

---

## 4. The Nucleic residue, and where it should live

Everything else — Orchestra batch/sequence semantics, autoship alarm state and acknowledgement, nvrsion promote, PR suggestion, context-switch offers, project misroute, knowledge graph, Obsidian, build/run, export, diagnostic report, UI notes — is product vocabulary. It fails the second-product test: a Codex-only mesh has no batches to group, no trunk to promote, no misroute bar to dismiss.

**The owner's instinct is correct, and Hydrangea already has the seam for it.** The mechanism is `ClientMsg.castSubscribe` / the cast channel system (`MessageEnvelope.swift:206-208`, `CastMessages.swift`), which Nucleic already uses for `composer.typing` (`:216`) — a per-origin, per-channel, scope-gated, cursor-resumed opaque feed. That is precisely "generic carriage."

So:

- **Hydrangea publishes** the generic core above as first-class DTO fields, plus **one opaque per-session and per-project extension blob** (`extensions: [String: Data]` keyed by a reverse-DNS namespace, or a Nucleic-owned cast channel — either works; the blob is simpler because it rides the existing summary broadcast and needs no new subscription).
- **Nucleic owns a small codec on both ends**: `NucleicSessionExtension` / `NucleicProjectExtension` structs, encoded by the owner Mac, decoded by the Mac/iOS viewer. Autoship alarm bits, Orchestra batch/sequence, nvrsion trunk state, KG/Obsidian availability go in there.
- **Nucleic-specific commands** ride a single generic envelope — `ClientMsg.appCommand(SessionID, namespace: String, payload: Data)` — with the owner's Nucleic layer decoding and dispatching. That is one new wire verb instead of ten, and Hydrangea never learns the word "nvrsion."

The cost is honest and worth stating: the extension blob is not introspectable by a non-Nucleic viewer, and it moves the forward-compatibility burden (today handled uniformly by `decodeIfPresent ?? default` on every field) into Nucleic's codec. That is the right trade — but it does mean Nucleic must apply the same discipline inside the blob that Hydrangea applies outside it.

**One correction the owner should make regardless of which path they take:** the four already-landed Nucleic-named fields (`routedLevel`, `routedPurpose`, `nvrsionActive`, `isNucleicControlled`) are in exactly the category this proposal is trying to keep off the wire. If the extension layer is built, they should migrate into it. Leaving them where they are while refusing twelve more is a line drawn in an arbitrary place, and the next audit will find it.

---

## 5. The drift sites, bucketed

Raw grep of the prompt's token list across `Sources/NucleicApp` returns **109 lines in 21 files**. (`Sources/NucleicCore/AppStore.swift` has 124 more, but those are the projection layer itself — the machinery that would be *fixed*, not sites that drift.) The prior audit's "97" is very close to 109 minus the intentional sites below, so I take these to be the same population.

| bucket | count | share |
|---|---|---|
| **GENERIC** — fixed by `parentSessionID` / `rootSessionID` / `worktreePath` / `createdAt` / `rootPath` alone | **40** | 37% |
| **AGENT-GENERIC** — needs the `.queued` state, the mesh-wide lock fold, or one of the 4 new verbs | **34** | 31% |
| **NUCLEIC** — needs product data or a product verb | **21** | 19% |
| **not drift** — intentional remote marking or already-correct routing | **14** | 13% |

Excluding the 14 intentional sites, of the 95 real drift sites: **42% GENERIC, 36% AGENT-GENERIC, 22% NUCLEIC.**

**Where each bucket lives:**

- **GENERIC (40)** — `TodoView.swift` ×11 (`store.projects` is local-only, so the to-do project picker omits peer projects entirely; the dispatch verb `ClientMsg.dispatchTodo` already exists); `SessionDetailView.swift` ×12 (projection tokens at `:549`, `:616`, `:1862`, `:1867`, `:1874`, `:1884`, `:1908`, `:5802`; `defaultBranch` `:3259`; `projectName` `:4179`); `VersionPanelView.swift` ×6 (all want `rootPath`); `RootView.swift` ×4; `NewChatComposer.swift` ×3; `PullRequestDetailView.swift` ×2; `TranscriptRow.swift`, `PaneledChatView.swift`, `GitHubPullRequestCard.swift`, `RemoteAccessView.swift` ×1 each.

- **AGENT-GENERIC (34)** — `SessionDetailView.swift` ×13 (worker progress `:3098`-`:3124`, worker token rollup `:515`/`:1695`, skip `:2972`, lock wait `:1654`/`:3001`, Interject `:3700`, stop watches `:3947`, `isAnySessionRunning` `:654`); `ControlPanelView.swift` ×5 (deadlocks + release gating); `RootView.swift` ×5; `WorkersPanel.swift` ×4; and one each in `TranscriptRow.swift`, `EphemeralChatWindowView.swift`, `PaneledChatView.swift`, `Sheets.swift`, plus 2 doc-comment references in `WorkerStatus.swift`.

- **NUCLEIC (21)** — `SessionDetailView.swift` ×10 (nvrsion `:268`/`:4334`/`:4350`, build/run `:642`, PR sheet `:731`, ship control `:1513`, PR sheet `:1665`, ship branches `:1767`, context switch `:3033`, autoship PR suggestion `:3045`, misroute `:3056`); `NucleicApp.swift` ×2 + `ObsidianSettingsTab.swift` ×2 (KG/Obsidian); `NewChatComposer.swift` ×2; `RootView.swift` ×1 (`:1402` autoship acknowledge); `PullRequestPanel.swift` ×1; `NewChatPreparingView.swift` ×1.

- **not drift (14)** — `NewChatComposer.swift` ×5 (globe badges, "Here" host label, the working mesh-dispatch send at `:1637`); `SessionDetailView.swift` ×4 (`:218` routing key, `:3018`/`:3025` already-wired `canResolveProcessStall`, `:3886` deliberately owner-only so opening a peer chat doesn't reorder Recents mesh-wide); `RootView.swift` ×3 (`:259` remote project page, `:1381` selection identity, `:1415` the capability-tracking gap); `VersionPanelView.swift` ×1; `WorkersPanel.swift` ×1.

---

## 6. What this means for the decision

**About four fifths of the parity problem is not Nucleic-specific.** 42% falls out of five plain fields — parent, root, worktree path, created-at, project root — that any session-tree viewer needs and that Hydrangea arguably should have had from the start (`branch`, `updatedAt`, and `arrivedFrom` are all already there; `parentSessionID` and `createdAt` are conspicuous by their absence). Another 36% needs one liveness state and four verbs that describe things any agent-running host does: skip a tool call, undo a transcript, stop a watch, release a lock.

**Only ~22% of the drift sites genuinely need Nucleic vocabulary** — and they cluster tightly: nvrsion promote, autoship alarms, the three composer reveal cards, knowledge graph, Obsidian, build/run, PRs. That residue is small enough and coherent enough to live behind one opaque extension field plus one `appCommand` envelope, which is a much smaller ask of Hydrangea than 12 fields and 16 verbs.

So the owner's concern is well-founded but the remedy is cheaper than feared: **do not extend Hydrangea to fit Nucleic — extend it by 5 fields, 1 enum case, 4 verbs and 1 parameter that any agent mesh wants, add one namespaced extension slot and one command envelope, and put the rest in a Nucleic layer on both ends.** The single largest parity win — 42% of sites — costs five fields that name nothing product-specific at all.

One caveat worth flagging: I could not read the original 97-site audit (it exists only in the supervisor's conversation, not on disk), so the bucketing above is built from my own grep of the prompt's token list rather than from that audit's curated list. The populations look like the same one, but if the earlier audit included sites outside `Sources/NucleicApp` — iOS targets, say — those are not represented here.
