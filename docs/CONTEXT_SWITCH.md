# CONTEXT_SWITCH — mid-chat model handover when the work's domain shifts

> **Status:** v1 runtime implementation complete and dark-shipped, 2026-08-04. The runtime
> portions of work items 1–9 are implemented with focused core/app/wire tests plus macOS
> and iOS builds. The kill switch intentionally remains default-false until canary review;
> that review and the resulting default-on decision are rollout operations, not missing
> runtime machinery. Work item 10 remains on the parallel classifier-training roadmap and
> can improve drift quality without changing this runtime contract. This document remains
> the self-contained specification. Sibling of docs/PURPOSE_CLASSIFIER.md (whose layered
> classifier stack and Intelligence-routing matrix this feature rides) and
> docs/DONE_CLASSIFIER.md (whose turn-end hook discipline it mirrors). An agent picking up
> any work item in §11 should be able to execute it from this document plus the referenced
> files. Product decisions in §0.1 were confirmed with the maintainer on 2026-08-03/04 and
> are fixed; everything else is design.

---

## 0. Summary and goals

A chat routed by the Intelligence slider is classified **once**, at creation: purpose ×
level → (model, effort), and the purpose is deliberately frozen for the chat's lifetime
(`SessionDetailView.lockedRoutedPurpose`, seeded at :366/:411; the comment at :408-410 is
explicit). Real work drifts: a backend chat finishes the API and the user starts asking for
the settings UI. Today nothing notices — the chat keeps running on the backend lane's model
(e.g. GPT-6.1 Sol/xhigh) doing frontend work the matrix would have routed to the Claude
lane (e.g. Sonnet 5.5/medium at Balanced).

**Context Switch** closes that gap:

1. **Detect** — classify the natural-language signal in the session (the user's composer
   draft before send, and each turn's prompt + agent-reply prose at turn end — *language,
   not code*) with the existing layered purpose classifier. When it reads HIGH-confidence
   as a different purpose than the chat's routed purpose, and the routing matrix picks a
   different model for that purpose at the chat's level, offer a switch.
2. **Offer** — an inline card in the composer's glass reveal slot (the approval-bar
   pattern): *"This is looking like frontend work — switch to Claude Sonnet 5.5 (Medium)?"*
   with **Switch** / **Not now**.
3. **Hand over** — on accept, the **outgoing agent writes a handover brief** as one
   machine-injected *private* turn (its context is cache-hot; it knows its own decisions
   and dead ends). The brief is plain portable Markdown — no reasoning traces, no
   harness-specific artifacts — because the incoming model/harness processes context
   differently and must not inherit the old model's internal residue. Neither the prompt
   nor the brief appears in the chat: it is a machine artifact for the next engine, not a
   message the user asked for.
4. **Swap in place, then wait** — the same chat continues: the controller shuts the old
   engine down, swaps in the new backend, clears `backendSessionID` so the next turn
   `start`s a fresh native conversation (never `resume`s), and **stops**. The brief is held
   on the session (`pendingHandover`, durable) and folded into the backend prompt of the
   next message the user sends. One transcript, one worktree, one branch, one diff — a
   divider note marks the seam.

### 0.1 Confirmed product decisions (fixed)

| Decision | Choice |
|---|---|
| Switch shape | **Same chat, in-place engine swap.** `Session.backend` becomes mutable; the controller swaps backends between turns. No successor session, no worktree changes. |
| Target selection | **Same Intelligence level.** Re-run `IntelligenceRouter.route` with the new purpose at the chat's existing `routedLevel`, `backendLock: nil` — the matrix cell supplies both model *and* its tuned effort (so "Deep backend = Sol/xhigh" becomes "Deep frontend = Opus/high", not Opus/xhigh). |
| Handover author | **The outgoing agent**, via one injected turn — behind a pluggable seam (`HandoverComposer`, §5.4) so a different generator (side summarizer, dedicated model) can replace it later without touching the flow. Deterministic digest fallback always available. |
| Handover timing | **On accept only.** No tokens are ever spent on offers the user declines. |
| Handover visibility | **Invisible.** The brief never enters the transcript — not as assistant text, not as `runFinished.finalText`. It is a machine artifact for the incoming engine. |
| Handover delivery | **Held for the next message.** Accepting a switch starts no turn: the brief waits on `Session.pendingHandover` (durable across relaunch) and is prepended to the backend prompt of the next message the user sends. A draft sent while the brief was being written *is* that next message and fires immediately. |
| Detection points | **Both** draft-time (pre-send, debounced) and turn-end (prompt + reply prose). |
| Eligibility | **Intelligence-routed chats only** (a live `RoutingNote`). A deliberate manual model pick — which already clears the routing note (`SessionController.setRoutingNote(nil)`) — is never second-guessed. Orchestra chats excluded. |
| Sensitivity | **Single HIGH-confidence signal** fires the offer (draft or turn). The decline cooldown (§3.4) is the noise control. |

**Goals**

1. The right model for the work the chat is *now* doing, without asking the user to notice
   the drift themselves or to shepherd a manual "new chat + re-explain" migration.
2. A clean context boundary: the incoming model receives a purpose-written brief, not a
   foreign transcript. This is also the cost-honest design — see §2.
3. Bounded detection cost. Everything the *user* types — the draft-time watcher and the
   user-prompt half of the turn-end watcher — is classified by the deterministic heuristic
   (< 1 ms) and the bundled Core ML classifier (p95 ≤ 20 ms, ANE): free, local, no
   network. The *agent-reply* half spends one AFM call per settled turn, and reaches the
   network only when the user has chosen a cloud classifier (Settings › Agents ›
   Intelligence › Classify with a cloud model) *and* AFM was unsure — see §3.2 for why
   purpose-lite cannot read reply prose yet, and what retires that call. The bound on it:
   `nucleic.contextSwitchEnabled` is default-false, and the §3.1 eligibility gate runs
   before any classification is scheduled, so an ineligible session costs nothing.
4. No architectural churn: the offer card is an app-originated composer card (the
   `LockContentionBanner` precedent), the swap is a controller-level operation between
   turns, and every routing primitive already exists.

**Non-goals:** automatic (unconsented) switching — the card is always a user decision;
switching *effort only* (that's the in-session Intelligence rail's job); re-routing within
a turn; Orchestra supervisor/worker re-targeting; classifying code or diffs (language
only); iOS-originated offers in v1 (§7); compaction or context-window management.

---

## 1. Current state (what this builds on)

**Routing & classification**
- `PromptPurpose` / `PurposeVerdict` / `HeuristicPurposeClassifier` —
  `Sources/NucleicProtocol/Intelligence/PromptPurpose.swift` (8 classifiable labels incl.
  `backendImpl`, `frontendImpl`; HIGH requires ≥2 hits and a ≥2 lead).
- `PurposeMLClassifier` — `Sources/NucleicApp/PurposeMLClassifier.swift` (bundled
  purpose-lite Core ML, `.cpuAndNeuralEngine`, calibrated HIGH/MEDIUM/LOW).
- `PromptPurposeService` — `Sources/NucleicApp/PromptPurposeService.swift` (the layered
  L0→L4 stack with debounce + `isSubstantialChange`; today instantiated **only** by
  `NewChatComposer` — the in-session composer does no classification at all).
- `IntelligenceRouter.route` / `.matrix` / `Limits` / `RoutingNote` and
  `EffortLadder.clampedEffort` — `Sources/NucleicCore/IntelligenceRouting.swift` (:90,
  :270, :110, :63, :53). The in-session rail passes `backendLock: session.backend`
  (`SessionDetailView.swift:869`) — that lock is precisely what this feature removes, with
  consent.
- Session provenance: `Session.routedPurpose/routedLevel/routedReason`
  (`Session.swift:93+`), written by `SessionController.setRoutingNote`
  (`SessionController.swift` — cleared on manual pick).

**Turn plumbing (the swap's foundation)**
- `SessionController.startConversationalTurn` (`SessionController.swift:1357`): resumes
  via `ResumeSpec` **only when `session.backendSessionID` is non-nil**, else `start`s a
  fresh `RunSpec` with `session.model`/`resolvedEffort`. Every turn is a fresh process —
  so an engine swap between turns is structurally natural.
- `Session.backend` is a `let` (`Session.swift:49`); `SessionController.backend` is a
  `private let` (:11), built once via `AppStore.BackendFactory` (`AppStore.swift:374`,
  concrete switch in `Sources/NucleicApp/NucleicApp.swift:104-157`). Both become mutable
  (§6).
- `setModel` / `setEffort` / `setRoutingNote` (`SessionController.swift:1652/1661/1673`)
  apply to the next turn.
- Machine-injected steering turns: `sendInput(_:display:echoToTranscript:)`
  (`SessionController.swift:1254`) with `echoToTranscript: false` — the
  `deadWaitContinuationPrompt` pattern (`AppStore.swift:10482`, sent at :10551).
- Transcript notes: `SessionController.note(_:icon:…)` (:2018) → muted `NoteEvent` row.
- Turn-end hooks: `AppStore.ingestUI` (`AppStore.swift:9108`) already runs
  `classifyDisposition` / `maybeRenameSession` per settled turn — the drift watcher lands
  beside them.

**Digest & summary machinery (fallback + inputs)**
- `HeuristicSummary.sessionDigest` (`Sources/NucleicCore/Intelligence.swift:1305`),
  `lastTurn` (:436), `actionDescription` (:464), `coarsePhrases` (:495).
- `ConversationExport.markdown` (`Sources/NucleicCore/ConversationExport.swift:7`).
- `TranscriptReader.readReverseBatch` (`Sources/NucleicCore/Transcript.swift:387`) for
  bounded tail reads on very long chats.

**UI precedents**
- The composer reveal slot: `SessionDetailView.floatingBottomCluster`
  (`SessionDetailView.swift:3036-3131`) — approval/question cards render *inside the
  composer's glass* ("the composer growing an input section"). Gate:
  `hasComposerRevealContent` (:2835); animation keys at :3103-3112; card transition
  `ComposerMotion.inputTransition`.
- `ApprovalBar` chrome (:4384-4722) — `.padding(12)`, tinted `.rect(cornerRadius: 10)`
  fill + stroke, title row, body, trailing button row, primary
  `.keyboardShortcut(.defaultAction)`.
- `LockContentionBanner` (:4281) — the proof that an **app-originated** card (no
  `ApprovalRequest`) can live in the slot.
- `ModelFailoverBanner` (`Sources/NucleicApp/ModelFailoverBanner.swift`) — the
  offer-with-dismiss pattern, incl. the "re-offer when the offer's *identity* changes"
  `dismissedKey` idea. (It only changes the app default for new chats; it never touches a
  live session — this feature is its in-session counterpart.)

---

## 2. Relationship to the "routing is chat-creation-only" decision

PURPOSE_CLASSIFIER §9 (resolved 2026-07-30) rules out silent per-turn re-routing because
changing a running chat's model — or even effort, on providers whose cache keys include
it — invalidates the provider prompt cache and re-pays the whole accumulated context at
uncached rates on every later turn.

Context Switch does not reopen that decision; it is the sanctioned escape hatch:

- **Never silent.** The user consents per switch, with the cost visible in the card
  (one handover turn on the old model, a fresh start on the new one).
- **Never a cache re-pay.** The swap deliberately does *not* carry the native conversation
  to the new model. The new engine starts a **fresh, small context** (the brief), so there
  is no accumulated-context multiplier — the exact failure mode the resolved decision
  guards against cannot occur.
- The routing note is **rewritten, not cleared**: after a switch the chat's routed purpose
  becomes the new purpose at the same level (the chip/tooltip stays truthful, and
  detection re-baselines — §3.4). A manual model pick still clears it, and with it this
  feature's eligibility.

---

## 3. Detection

### 3.1 Eligibility gate (all required, checked before any classification is scheduled)

- `session.routedPurpose != nil && session.routedLevel != nil` (Intelligence-routed chat;
  manual picks cleared the note and are exempt).
- `!OrchestrationMode.isOrchestra(session.effort)` and `session.spawnedBySessionID == nil`
  (no Orchestra supervisors/workers, no subagent children).
- Session idle: status `awaitingInput`, with the controller in its safe between-turn window —
  offers never surface mid-turn. A `.finished` session is terminal in `SessionController` and
  cannot enter the switch seam, so it is deliberately excluded even though no turn is in flight.
- No pending approval for the session (`store.openApprovals` empty for it — the reveal
  slot is theirs; see §4 ordering).
- Not muted (`session.contextSwitchMuted`, §3.4) and not inside a decline cooldown.
- Global toggle on: `nucleic.contextSwitchEnabled` (§8).
- And, after resolution (§3.3): the target model differs from `session.model`.

### 3.2 The two watchers

**Draft-time (pre-send).** `SessionDetailView` gains a `PromptPurposeService` instance for
the in-session composer (the `NewChatComposer` wiring at
`Sources/NucleicApp/NewChatComposer.swift:101,177` is the template): debounced
classification of the draft as it changes, same `isSubstantialChange` gating. A verdict
fires the offer when `purpose != routedPurpose && confidence == .high && purpose ∈
classifiable`. The drafted text is captured on the offer — accepting routes *that very
prompt* to the new model (§5.3). If further edits drop confidence or return to the routed
purpose, the offer retracts (identity-keyed, §3.4).

**Turn-end.** In `AppStore.ingestUI`, beside `classifyDisposition`: when an eligible
session's turn settles, classify
- the turn's **user prompt** (in-domain for the classifier stack), and
- the **agent's final reply prose** — code-stripped (fenced blocks and tool payloads
  removed deterministically, the DONE_CLASSIFIER §3.2 "prose-preferring extraction"
  discipline; "language, not code" is a product requirement), tail-biased (~1,200 chars —
  "the API is done; next I'd tackle the settings screen" lands at the end).

Rule: if the prompt verdict is HIGH for a purpose ≠ routed → offer that purpose. Else if
the *reply* verdict is HIGH for a purpose ≠ routed **and** the prompt verdict doesn't
contradict it (prompt classified to the routed purpose, `general`, or LOW) → offer the
reply's purpose. Reply-only triggers exist to catch agent-driven drift the user hasn't
typed yet.

**The two halves take different lanes.** User text — the draft-time watcher and the
turn-end watcher's prompt — uses **L0 heuristic + L1 Core ML only**, never AFM, never the
CLI layer (`ContextSwitchPurposeClassifier`). Agent-reply prose uses **AFM, then the opt-in
cloud classifier when AFM is unsure** (`ContextSwitchReplyClassifier`), and neither L0 nor
L1 at all. Turn-end classification runs off the main actor in a detached background task
with per-session dedupe; the AFM call goes in at `.background` priority with **no**
`coalesceKey` — coalescing supersedes (newest wins, older resumes nil), which is right for
a composer's keystrokes and wrong here, where two sessions settling at once are two
distinct questions.

*Why the reply lane leaves the local layers.* purpose-lite is trained on short user
prompts; agent-reply prose is up to 1,200 characters in a different register, so L1 is
out-of-domain for it. L0 looks register-agnostic but is worse: agent prose is thick with
the vocabulary of the work just *finished*, and keyword counting cannot tell "I built the
settings screen" from "next I'll build the settings screen". It answers HIGH on the
completed work and the offer arrives one beat too late — a switch into work the session
has already left. That distinction is the entire drift signal, and it is exactly what a
generative model can make and a keyword bucket cannot. With no lane available the reply
verdict is
**nil**, which `ContextSwitchTurnVerdict.select` already reads as "no reply-side signal";
prompt- and draft-triggered offers are unaffected.

*Why AFM first rather than cloud-replaces-AFM.* `LayeredPurposeClassifier`'s doctrine is
that opting into a cloud classifier *replaces* AFM — but that describes a debounced draft
path, and this one fires on every settled turn. A CLI spawn per turn is a materially
different cost than an ANE call, so here AFM answers and only a LOW-or-absent AFM verdict
reaches the cloud model.

*The path back to a free local lane:* the dataset pipeline (`ml/purpose-classifier/`)
closes the domain gap with an **assistant-prose slice** — labeled reply tails from
SWE-chat's `assistant_response` rows under the same gated-import/teacher contract
(PURPOSE_CLASSIFIER §4.1, DONE_CLASSIFIER §4.3 extraction), with the teacher taught the
same next-outranks-just-finished rule the AFM template carries. A purpose-lite trained on
that slice can be put back in front of the AFM call, and the AFM dependency retires with
it — the label set and `select`'s rules don't change, only which layer answers. The
purpose-deep **secondary-purpose / mixed-intent head** (PURPOSE_CLASSIFIER §4.3) serves
drift directly for the same reason: a genuinely mixed prompt ("fix the API then update the
screen") is *known* mixed and must not trigger.

*Extraction parity is a hard contract.* A prose slice is worth nothing if the training text
differs from the text the runtime hands the classifier, so the extraction exists twice —
`HeuristicSummary.contextSwitchReplyProse` and `ml/purpose-classifier/prose_extract.py` —
and the two are pinned to one fixture,
`Tests/NucleicCoreTests/Fixtures/context-switch-prose.json`, asserted by both
`ContextSwitchTests.replyProseMatchesTheSharedParityFixture` and
`tests/test_prose_extract.py`. Changing either extraction without the other fails a test.
The fixture deliberately covers the places Swift and Python disagree by default: the
character limit counts **grapheme clusters** (a ZWJ emoji or a combining mark is one
character, not several), and trimming uses Unicode `White_Space` — which, unlike Python's
`str.strip()`, leaves U+001C–U+001F alone.

### 3.3 Target resolution

```
resolution = IntelligenceRouter.route(
    purpose: detected, level: session.routedLevel,
    connected: connectedProviders, pinned: intelligencePinnedProvider,
    backendLock: nil,                      // ← the whole point: lanes may change
    degraded: degradedProviders, limits: currentLimits, codexPro: codexPro)
```

- `backendLock: nil` allows cross-harness targets; quota `Limits`, degradation, and a
  pinned provider apply exactly as at chat creation, so a quota-blocked or unpinned lane
  is never offered.
- `resolution.model == session.model` → no offer (purpose drifted, model didn't — the
  common `refactor`↔`quickFix` case stays silent).
- The matrix cell's effort is taken as-is (decision §0.1); `EffortLadder.clampedEffort`
  is re-applied defensively. Re-resolve at accept time too (§5.1) — quota may have moved
  while the card sat.

### 3.4 Throttle, retraction, re-offer

Per-session in-memory state on `AppStore` (`ContextSwitchThrottle`):

- **Offer identity** = `(toPurpose, resolution.model)`. A visible offer retracts when its
  identity stops being justified (draft edited back, new resolution differs) — the
  `ModelFailoverBanner.dismissedKey` pattern.
- **"Not now"** → suppress offers *for that identity* for this chat for 10 user turns or
  20 minutes, whichever is later. A different detected purpose (or a different resolved
  target) is a new situation and may offer sooner.
- **Sending a diverging draft anyway** (implicit decline) → short cooldown (2 user turns)
  for that identity.
- **"Don't offer again for this chat"** (card ⋯ menu) → `session.contextSwitchMuted =
  true`, persisted (new `Session` Bool, GRDB column addition, default false).
- **Accept** → throttle cleared; the rewritten routing note re-baselines detection, so
  the next offer requires fresh divergence from the *new* purpose.

Tunables live as internal constants in one place; they are not user settings in v1.

---

## 4. The offer card

`ContextSwitchBar`, an app-originated card in the composer reveal slot — chrome cloned
from `ApprovalBar`, tinted with the app accent (an *offer*, not an attention/amber
blocker):

```
┌─ ⇄ Context switch? ───────────────────────────────────────────────────┐
│ This chat was routed for Backend implementation                        │
│ (GPT-6.1 Sol · Extra). The last turn reads like Frontend               │
│ implementation.                                                        │
│                                                                        │
│ Balanced level → Claude Sonnet 5.5 · Medium effort                     │
│                                                                        │
│ (⋯)                        [ Not now ]   [ Switch to Claude Sonnet 5.5 ]│
└────────────────────────────────────────────────────────────────────────┘
```

- The classifier's verdict (`PurposeVerdict.reason` / matched terms / confidence /
  source) is deliberately **not** rendered in the card — the offer speaks plain language
  only and never exposes detection mechanics. The verdict rides the offer struct
  internally, for the dark-ship log and switch provenance (§8).
- Primary button `.keyboardShortcut(.defaultAction)`; ⋯ menu holds "Don't offer again for
  this chat".
- **Slot ordering:** approval card > lock banner > context-switch card. A pending approval
  hides the offer (it returns after, if still valid). Mount alongside the existing checks
  at `SessionDetailView.swift:3056-3068`; extend `hasComposerRevealContent` (:2835), the
  reveal `VStack`, and add an `.animation(…, value: store.openContextSwitchOffer?.id)`
  line beside :3107. `.id(offer.id)` + `ComposerMotion.inputTransition` for card swaps.
- **Phases** (one card, morphing): `.offered` (above) → `.preparing` — spinner row
  *"Preparing handover — the current agent is writing a brief for Claude Sonnet 5.5…"*
  with **Cancel** → on failure `.failed(message)` with **Use digest instead** / dismiss
  (§5.2). Accepting flips the composer's status line to the preparing copy the same way
  `progressText` (:2864) swaps today.
- State: `AppStore.openContextSwitchOffer: ContextSwitchOffer?` (@Observable), mirroring
  `openApprovals`/`openLockWait` — plus the offer registry per session so background
  sessions can hold an offer the user sees on focus. v1 surfaces offers only in
  `SessionDetailView` (the ephemeral chat window and dashboard do not render them).

`ContextSwitchOffer` (NucleicCore, not wire): `id`, `sessionID`, `fromPurpose`,
`toPurpose`, `level`, `resolution` (model/effort/reason), `trigger`
(`.draft(text)` | `.turnEnd(seq)`), `verdict` (confidence/source/reason), `phase`.

---

## 5. Accept flow — the handover

### 5.1 Sequence

On **Switch**:

1. Re-check eligibility + re-resolve the target (§3.3). If the target vanished
   (quota/degradation), show `.failed` with the reason; done.
2. Phase → `.preparing`. Capture the pending draft (draft-triggered offers carry it
   already; also drain any composer text typed since).
3. **Handover turn (old engine):** `controller.beginPrivateTurn(AgentInput(text:
   handoverBriefPrompt(for: target)))` — a machine-authored turn that is invisible on both
   sides. The prompt never renders as user text, and the agent's *reply* — the brief
   itself — is diverted to the caller instead of the canonical record: no seq, no JSONL,
   no fan-out (§5.4). The transcript reads as if the switch simply happened.
4. The composer reads that turn's events off the stream `beginPrivateTurn` returned
   (returning it from the same actor hop that submits the turn is what removes the
   attach-after-start race) and waits for its `runFinished`:
   - clean completion → brief = `HeuristicSummary.lastTurn(events).reply`;
   - **abort conditions** → interrupt + fallback (§5.2): a `toolCallStarted` during the
     handover turn (the prompt forbids tools; an agent that reaches for them anyway is
     burning time), an `approvalRequested`, an `.errored`/`.maxTurns` outcome, or a
     120-second ceiling.
5. **Swap** (§6): `controller.switchEngine(…)` — old backend shut down, new backend in,
   `backendSessionID`/`nativeTranscriptPath` cleared, model/effort set, routing note
   rewritten, divider note ingested:
   `⇄ Context switched — Backend implementation → Frontend implementation ·
   GPT-6.1 Sol (Extra) → Claude Sonnet 5.5 (Medium) · your next message carries the handover
   brief`.
6. **Hold the brief:** `controller.setPendingHandover(brief)` — stored on
   `Session.pendingHandover` and persisted. **Nothing runs.** The new engine sits idle and
   the session settles to `.awaitingInput`; the divider note is the only thing the switch
   adds to the chat. (A brief already pending from an earlier switch is *joined*, never
   replaced — the second brief's author has seen none of the original work.)
7. **The next message carries it.** `startConversationalTurn` — the single choke point
   every turn passes through, so an immediate send and a `finishRun` queue flush behave
   identically — folds a waiting brief into that turn's backend-bound input and clears it
   (persisting the clear, so a relaunch can't re-send it). Only the *prompt* is wrapped:
   the caller already echoed the user's own text, so the transcript shows what they typed
   and nothing more. A draft the user sent while the card was `.preparing` is that next
   message: `performContextSwitch` sends it right after `setPendingHandover`, so it fires
   immediately, carrying the brief exactly as any later message would. The input is:

   ```
   You are taking over work in progress in this repository. A previous agent worked on
   it; its handover brief follows. Trust the brief, verify against the code, and do not
   redo completed work.

   --- HANDOVER BRIEF ---
   <brief>
   --- END BRIEF ---

   <"The user's next request:\n" + draft | "Continue with the next steps in the brief.">
   ```

   Because `backendSessionID` is nil, `startConversationalTurn` takes the `RunSpec` path —
   a genuinely fresh native conversation on the new engine
   (`SessionController.swift:1389+`). On Codex this is a fresh `thread/start`, which is
   also the only place Codex accepts a model, so the swap is correct there by
   construction.
8. Phase cleared; composer returns to normal. The session's next turns run on the new
   engine via ordinary resume.

**Sends during `.preparing`:** the store stashes them onto the offer's captured draft
(joined), shown as a queued pill on the card — *not* pushed into the controller's
`pendingQueue`, so the queue-flush at the handover turn's `finishRun` can never race the
swap by starting a queued turn on the old engine. **Cancel** during `.preparing`
interrupts the handover turn, restores the stash to the composer, and applies the
"Not now" cooldown.

### 5.2 The brief prompt and the fallback digest

`handoverBriefPrompt(for:)` — a static beside `deadWaitContinuationPrompt`
(`AppStore.swift:10482`), one canonical template:

> You are handing this work over to a different AI agent (<target display name>) that has
> **no access to this conversation**. Write a complete handover brief in plain Markdown.
> Do not use any tools — write only from what you already know. Cover: (1) the original
> goal and the current state; (2) what was done — files created/changed, by path, and
> why; (3) key decisions and their rationale, and approaches you ruled out; (4) known
> issues, failing tests, and dead ends; (5) the exact next steps; (6) anything the next
> agent must not redo or break. Plain portable prose only: no tool names, session IDs,
> internal reasoning fragments, or references to this interface.

**Fallback digest** (used on any §5.1-4 abort, and composable later for error-state
chats): deterministic, instant, built app-side from
`HeuristicSummary.sessionDigest(events)` plus structured facts the app already tracks —
the original prompt, changed-file list + diffstat (the session's live diff vs `baseSHA`),
current todo state, and the last settled-turn excerpts. Labeled inside the doc as
*"Auto-generated digest (the previous agent could not write a brief)"* so the incoming
model calibrates trust.

### 5.3 Pluggable authorship

The generation step sits behind a seam so the author can change without touching
detection, UI, or swap:

```swift
protocol HandoverComposing: Sendable {
    func compose(session:, controller:, events:, target:) async -> HandoverBrief
    // HandoverBrief: markdown + provenance(.outgoingAgent(model) | .digest | …)
}
```

v1 ships `OutgoingAgentHandover` (§5.1-3/4, with the digest as its internal fallback) and
`DigestHandover`. A future `SideSummarizerHandover` can ride
`IntelligenceProviding.generateText` / a one-shot `claude -p`
(`AgentCLIIntelligenceBackend`, `Sources/NucleicCore/DelegatedIntelligence.swift:34`) with
an `IntelligenceDelegation` twin template — deliberately not built in v1.

### 5.4 Private turns (how the brief stays out of the record)

`SessionController.beginPrivateTurn(_:)` submits a turn and returns an `AsyncStream` of its
events to the caller alone. While it is in flight, `ingest` — the single-writer pipeline —
diverts the turn's *prose* to that stream **before** anything can make it canonical: no
`transcript.append` (so no seq, no JSONL), no `history.append`, no subscriber fan-out.

The cut is by event kind, not by whole run:

| Diverted (never canonical) | Recorded normally (and mirrored to the caller) |
|---|---|
| `assistantText`, `thinking`, `toolCallStarted`, `toolCallInputDelta`, `toolCallCompleted`, `toolResult`, `raw` | `usage`, `rateLimit`, `codexUsage`, `turnCompleted`, `runFinished`, `error`, `note`, approvals, `sessionStarted`, `fileChange` |

Dropping the whole run would be wrong twice over: the tokens were really spent, so
suppressing `usage`/`rateLimit`/`codexUsage` would silently falsify cost and quota
accounting (and the `contextSwitchPreparationTokens` guards read them), and suppressing
lifecycle events would leave the session unable to settle. `fileChange` is deliberately
never suppressed — the truth about the worktree is not hidden, even though the brief
prompt forbids tools. Skipping status derivation for the diverted kinds is safe:
`SessionStatus.transition` maps every one of them to `.running`, which the session already
is, and none of them stamp `updatedAt`.

`RunFinished.finalText` is the second leak path — `TranscriptRenderIndex` turns it into a
searchable excerpt and payload — so the canonical copy of the terminal event is rewritten
with `finalText = nil` while the caller receives it intact (the abort ladder reads it as a
fallback). One exception: an `.errored` outcome keeps its `finalText`, because there it is
the harness's failure reason rather than agent prose, and both the transcript's auth-error
banner and the fleet feed read it to explain what went wrong.

---

## 6. The engine swap (core changes)

`SessionController.switchEngine(to:)` — actor method, legal only between turns:

```swift
public func switchEngine(
    to model: String, effort: String?,
    backendID: BackendID, backend newBackend: any AgentBackend,
    routingNote: RoutingNote, dividerText: String
) async throws
```

1. Guard `runTask == nil && !preparingTurn && pendingQueue.isEmpty && !session.status.isTerminal`,
   else throw (`AppStore` guarantees this by holding sends during `.preparing`).
2. `await backend.shutdown()` — idle, so no live process; clears the adapter's
   coordinator/server state.
3. `backend = newBackend` (**`private let backend` → `private var`**).
4. `session.backend = backendID` (**`Session.backend: let` → `private(set) var` with a
   controller-only setter**), `session.backendSessionID = nil`,
   `session.nativeTranscriptPath = nil`, `session.model = model`,
   `session.effort = EffortLadder.clampedEffort(effort ?? …, for: model, codexPro:)`.
5. `setRoutingNote(routingNote)` (rewrite — §2), persist, `updatedAt` bump.
6. `await note(dividerText, icon: "arrow.triangle.2.circlepath")`.

`AppStore.acceptContextSwitch` builds `newBackend` by feeding the **updated** session
value through the existing `backendFactory` (`AppStore.swift:374`; the switch on
`session.backend` in `NucleicApp.swift:104-157` needs no changes).

**Knock-on effects to handle (each is a §11 work item with a test):**

- **Transcript header** (`SessionHeader.backend`, `Transcript.swift:4`) stays the
  *creation-time* engine — historical, correct as-is; every post-swap `AgentEvent`
  already carries its own `backend` field. Readers deriving "current backend" must read
  the Session row (they already do).
- **Revert across the seam:** `SessionController.revert(toSeq:)` +
  `truncateNativeTranscript` (:1451/:1556) must not rewind past the divider — the old
  native session no longer matches the live backend. Clamp revert targets at the latest
  switch divider (evaluate reusing the existing `revertEpoch` bump as the mechanism; if
  it fits, a switch increments the epoch and the clamp falls out).
- **Containers (Control projects):** container spec is re-derived per turn
  (`preparedContainerSpec()`, `SessionController.swift:1365`), and the per-backend
  container split keys off the session's backend — verify the fresh turn lands in the
  new backend's container and the old backend's approval-server/interceptor registrations
  are torn down by `shutdown()`.
- **Always-allow rules:** per-session rules persist keyed by tool name; across harnesses
  tool vocabularies differ, so rules simply stop matching — acceptable v1, documented.
  A destructive rule can never over-apply (destructive is never always-allowed).
- **Quota/usage UI:** the composer's Claude-only quota pills and Codex gauges key off the
  session's backend — must re-derive on change (they read `@Observable` state; verify).
- **Model/effort menus & `/override:`** already read `session.backend`
  (`ModelCatalog.models(for:)`, `SessionDetailView.swift:700/988`) — reactive, but
  verify the `/override:` cache (`ComposerModelOverrideCache`) doesn't pin the old lane.
- **`lockedRoutedPurpose`** (`SessionDetailView.swift:168`) — @State seeded once; add an
  `onChange(of: session.routedPurpose)` re-seed so the rail and future detection compare
  against the new baseline.
- **Disposition/autoship/locks:** unchanged — same session ID, same worktree, same lock
  domain (`rootRef`), same ship semantics. The handover turn itself classifies as an
  ordinary completed turn; autoship-eligible chats keep their guards (a switch never
  fires a ship — the divider note is not a completion).

---

## 7. Wire & iOS

- The offer/accept flow is **Mac-only in v1**. No new wire kinds for the offer.
- The *result* must sync: the session-summary projection carries model/effort today and
  the phone renders a backend badge — **verify the backend field is in the summary wire
  and that NucleicRemote re-renders it on change** (the phone's mid-stream model picker
  currently assumes "the chat's fixed backend lane", `MessageEnvelope.swift:34-40`; its
  model list must key off the *current* backend field, tolerated-by-ignoring on old
  phones per SYNC forward-compat).
- v2 (out of scope, designed-for): broadcast the offer like an approval
  (first-responder-wins), letting the phone accept a switch remotely.

---

## 8. Settings, defaults, rollout

- `nucleic.contextSwitchEnabled` — the kill switch. **Ships default-false (dark) for one
  canary cycle**: detection runs and *logs* would-have-offered events locally
  (identity, verdict, resolution — visible in the AI/debug surface), no UI. Flip
  default-on when the log shows sane trigger rates on real use (a false-offer is one
  dismissal, but trust erodes fast — the gate is subjective review of the canary log,
  not a numeric threshold).
- Settings › Intelligence: "Offer context switches — When a chat's work drifts to a
  different kind of task, offer to hand the chat over to the better-fit model." toggle.
- Per-chat: `session.contextSwitchMuted` via the card's ⋯ menu.
- Settings › Agents › Intelligence › **Classify with a cloud model** is not only the
  composer's setting any more: it is also the second lane for reply classification here
  (§3.2). Off (the default) means reply prose never leaves the machine — AFM answers or
  nothing does. On means a *bounded* subset leaves: only the tail-biased prose of a
  settled turn, only in an eligible Context Switch session, and only when AFM was unsure.
- Provenance: every switch leaves (a) the divider note, (b) the rewritten routing note
  (`reason` prefixed `"context-switched from <purpose>: …"`), (c) the brief itself in the
  transcript — the full audit trail with zero new storage.

---

## 9. Verification

**Unit (NucleicCoreTests):**
- Eligibility matrix: manual-pick (no note) / orchestra / spawned child / mid-turn /
  pending approval / muted / cooldown / disabled → no offer; routed+idle+HIGH+different
  target → offer.
- Turn-end rule: prompt-HIGH wins; reply-HIGH fires only without prompt contradiction;
  code-stripping (a reply that is 90% Swift with one backend sentence must classify on
  the sentence); MEDIUM/LOW never fire.
- Throttle: identity-keyed retraction, decline cooldown, implicit-decline cooldown,
  accept re-baseline, mute persistence.
- Resolution: `backendLock: nil` crosses lanes; quota-blocked lane never offered;
  same-model resolution suppresses; clamp on unsupported effort; re-resolve-at-accept
  failure path.
- `switchEngine`: guard rejections; field resets (backendSessionID/nativeTranscriptPath
  nil, model/effort/backend set); routing-note rewrite; divider note ingested; revert
  clamped at the seam.
- Handover flow with scripted fake backends: clean brief capture; each abort condition
  (tool call, approval, error, timeout) → digest fallback; stashed sends never reach the
  old engine; the handover turn's prose reaches neither `transcriptSoFar()` nor the on-disk
  JSONL while its `usage`/`runFinished` still reach the normal fan-out; accepting with no
  draft starts zero runs and leaves `pendingHandover` readable back from
  `GRDBMetadataStore`; the next ordinary send carries `--- HANDOVER BRIEF ---` in the
  prompt while its `userText` event is only what the user typed, and the clear is
  persisted; post-swap turn takes the `RunSpec` (fresh-start) path and the *next* takes
  `ResumeSpec` with the **new** `backendSessionID`.
- Codex specificity: post-swap first turn is `thread/start` carrying the new model.

**Fixtures:** a drift-scenario set under `Tests/NucleicCoreTests/Fixtures/` —
prompt/reply pairs per (from-purpose → to-purpose) boundary, including the must-not-fire
cases: mixed intent ("fix the API then the screen"), one-off tangent, frontend words
inside code blocks, reply questions ("should I also update the UI?" — a question, not
drift).

**Manual (make build, run app):** create a routed backend chat → drift the draft → card
appears pre-send → accept → confirm the divider is the *only* thing added (no brief text
anywhere) and no turn starts → send the next message and confirm one fresh run on the new
model that clearly has the prior context → repeat with a quit/relaunch between the switch
and that message, which must not lose it; decline/cooldown paths;
Codex→Claude and Claude→Codex both directions; a Control-project session with the
per-backend container split on; iPhone shows the updated model/backend after a switch.

---

## 10. Risks / open questions

- **Reply prose is out-of-domain for purpose-lite**, so the reply lane doesn't use it — it
  runs on AFM, falling through to the opt-in cloud classifier only when AFM is unsure
  (§3.2). Two live consequences. *Cost:* detection is no longer free — one AFM call per
  settled turn in an eligible session, bounded by the default-false kill switch and the
  §3.1 gate. *Coverage:* with Apple Intelligence off and no cloud classifier chosen, the
  reply verdict is nil and reply-only drift goes undetected; prompt- and draft-triggered
  offers still work. Both close when a purpose-lite trained on the assistant-prose slice
  ships (§3.2, PURPOSE_CLASSIFIER §4.1) and takes the lane back. The residual risk is a
  quiet one (missed offers), not a loud one.
- **A reply that only offers work is not that work.** "Should I start on the settings
  screen?" states no purpose, and the reply-only trigger must not fire on it. The runtime
  carries `replyEndsInQuestion`; the prose slice's teacher is instructed to reject
  offer-only replies, and `label_swe_chat_prose.py` reports the rejection rate among
  question-ending replies so a teacher prompt that stops holding is visible.
- **Mixed-intent prompts** can misfire single-label HIGH. The purpose-deep mixed-intent
  head is the real fix; until then the fixture set pins the worst cases and the heuristic
  layer's two-hit HIGH bar is the guard.
- **The handover turn is a real agent turn**: it can ignore "no tools", stall, or write a
  poor brief. Bounded by the abort ladder + digest fallback. Since the brief is private
  (§5.4) a poor one is *not* reviewable in the transcript — the cost of keeping the chat
  clean is that diagnosing brief quality means reading the incoming engine's first reply,
  or instrumenting the composer. If field quality disappoints, the §5.3 seam is the
  designed replacement point.
- **Handover cost is nonzero** (one old-model turn, cache-hot). Accepted per §0.1;
  surfaced honestly in the preparing copy.
- **Error/interrupted chats** can't run a handover turn and are ineligible in v1 — but an
  errored chat is arguably when a switch is most wanted. Follow-up: offer with
  `DigestHandover` on error states.
- **Cross-harness always-allow rules** silently stop matching after a lane change —
  the user re-answers a few prompts. Acceptable; revisit if it reads as a regression.
- **Sync assumptions**: the wire summary already carries the current backend, and the iOS
  model picker is now re-keyed from that field. New remote surfaces must preserve that
  per-update behavior rather than caching a session's initial backend.
- **Open:** should acceptance be offerable from the dashboard card / ephemeral window
  (v1: session detail only)? Should a switch be undoable ("switch back" reusing the same
  machinery with the purposes reversed — cheap to add since the old native session is
  retained on disk)? Both deliberately deferred.

---

## 11. Work items

| # | Item | Depends on | Deliverables |
|---|---|---|---|
| 1 | Core mutability + `switchEngine` | — | `Session.backend` → `private(set) var` (+ GRDB save path), `contextSwitchMuted` column, `SessionController.backend` → `var`, `switchEngine` + `setPendingHandover`/`pendingHandover` (v43 column) consumed in `startConversationalTurn`, revert clamp at the seam, unit tests |
| 2 | Offer model + resolution + throttle | — | `ContextSwitchOffer`, eligibility gate, `route(backendLock: nil)` target resolution + accept-time re-resolve, `ContextSwitchThrottle`, tests |
| 3 | Turn-end drift watcher | 2 | prose extraction (code-strip, tail-bias) in `HeuristicSummary` style, `ingestUI` hook beside `classifyDisposition`, prompt-wins combination rule, fixtures + tests |
| 3a | Reply lane onto AFM + cloud | 3, 10 | `classifyReplyPurpose` wire kind + reply-framed template twin, `IntelligenceProviding.classifyReplyPurpose` (nil default), AFM/delegated/cloud overrides, `ContextSwitchReplyClassifier` (AFM → cloud-when-unsure, `minReplyLength`), turn-end wiring, lane tests. Retired by item 10's trained model |
| 4 | Draft-time watcher | 2 | `PromptPurposeService` instance in `SessionDetailView`, debounce reuse, offer/retract wiring |
| 5 | Handover generation | 1, 2 | `handoverBriefPrompt`, `HandoverComposing` seam, `OutgoingAgentHandover` (abort ladder + 120 s bound) and `DigestHandover`, `SessionController.beginPrivateTurn` + `ingest` diversion (§5.4), send-stash during `.preparing`, tests with fake backends |
| 6 | Accept orchestration | 1, 2, 5 | `AppStore.acceptContextSwitch/declineContextSwitch`, phase machine, divider + routing-note rewrite, container/quota/menu knock-on verifications (§6 list) |
| 7 | `ContextSwitchBar` UI | 2 | card (offered/preparing/failed), reveal-slot integration + animations + slot ordering, ⋯ mute, Settings toggle |
| 8 | Dark-ship + rollout | 3–7 | `nucleic.contextSwitchEnabled` default-false, local would-have-offered logging, canary review, default flip |
| 9 | iOS/wire audit | 6 | backend-field sync verification, remote model-picker re-key off current backend |
| 10 | Classifier extension (parallel track) | ml pipeline | assistant-prose dataset slice per PURPOSE_CLASSIFIER §4.1 conventions (`prose_extract.py` + shared parity fixture, `export_swe_chat_prose.py`, `label_swe_chat_prose.py`); mixed-intent consumption when purpose-deep ships |

Implementation status (2026-08-05): the runtime portions of items 1–9 are complete, as is
item 3a. Item 8's canary review still gates changing the default from false to true. Item
10's tooling is complete and tested — the extraction port and its parity fixture, the
turn-end exporter, and the prose labeler — and rides the existing `ml/purpose-classifier/`
roadmap from here: a gated import run, a labeling canary, then a purpose-lite trained on
the merged corpus.

Items 3a and 10 are two halves of one problem. 3a is the bridge: reply classification runs
on AFM (plus the opt-in cloud lane) *because* purpose-lite can't read prose of that length
and register yet, at the cost of goal 3's "free" detection on that half. 10 is the exit:
when a purpose-lite trained on the prose slice ships, it goes back in front of the AFM
call and the lane is local and free again. The label set, `select`'s rules, and the offer
UI are unchanged throughout — only which layer answers moves.
