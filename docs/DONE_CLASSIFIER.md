# DONE_CLASSIFIER — a purpose-built turn-disposition classifier for session Done-detection

> **Status:** planned, 2026-08-02. Nothing implemented yet; this document is the
> self-contained specification. Sibling of docs/PURPOSE_CLASSIFIER.md — it deliberately
> reuses that project's dataset pipeline, training/export discipline, artifact contracts,
> and rollout machinery (`ml/purpose-classifier/`), and its conventions are assumed
> throughout. An agent picking up any work item in §10 should be able to execute it from
> this document plus the referenced files.

---

## 0. Summary and goals

Every turn end, Nucleic decides how the agent's turn *ended* — finished the work
("Done"), asked the user something ("needs you"), or declared it will wait for an
external event (the dead-wait posture). That verdict is `TurnDisposition`
(`Sources/NucleicProtocol/CoreIdentifiers.swift`), and it is load-bearing: it gates the
sidebar's Done/Awaiting state, the unread dot, turn-end notifications, the fleet activity
feed, VM/container reaping (`cancelDoneReap`), **whether an autoship turn ships**, and
the one-shot stalled-turn auto-continuation (`AppStore.classifyDisposition`).

Today that verdict comes from three stacked mechanisms:

1. `HeuristicTurnClassifier.classify` — keyword/shape analysis of the reply tail
   (`Sources/NucleicCore/Intelligence.swift`);
2. `HeuristicTurnClassifier.isWaitingPosture` — a hand-grown keyword list detecting the
   external-wait posture, checked *before* classification to trigger the dead-wait
   continuation; and its sibling `isPreamblePosture`, which catches the *other* stalled
   ending — a short reply that leads with a first-person announcement of imminent work
   ("I'll start by reading the file…") on a turn that then ran nothing at all. That one
   is evidence-gated at the call site (`turn.actions.isEmpty` — zero tool calls, zero
   file changes), not text-only, and both flavors share one nudge budget;
3. AFM guided generation (`AppleIntelligence.classifyTurn`) — a ~3B generalist chat model
   answering `DONE`/`AWAITING` over the last 600 characters, with a documented history of
   prompt-sensitivity regressions across macOS seeds (see the measurement notes in
   `Sources/NucleicApp/AppleIntelligence.swift`).

This is the same shape of problem PURPOSE_CLASSIFIER solved for prompt routing: a small
fixed-label classification over short text, currently served by an LLM that is
simultaneously overkill (seconds of latency, a whole model) and underfit (no in-domain
training; the 17-case hand-tuned prompt is the accuracy ceiling, and each OS beta moves
it). This plan replaces the AFM layer — and subsumes the `isWaitingPosture` keyword
list — with a **trained, calibrated, cross-platform classifier ladder** over the last
few lines of the agent's reply plus a handful of deterministic turn signals.

**Goals**

1. **Accuracy, direction-weighted:** ≥ 96% overall on the frozen eval set, with
   per-direction gates (§8) because the costs are asymmetric — a false AWAITING silently
   stops autoship; a false DONE tears down or ships a chat that was asking the user
   something; a missed WAITING_EXTERNAL leaves a chat dead-ended forever.
2. **Determinism & auditability:** same input → same verdict; a misclassification is
   traceable to training data, not to a generation's mood or an OS-seed behavior shift.
3. **Latency:** classification runs once per turn end, off every interactive path, so
   the budget is loose — lite p95 ≤ 20 ms on CPU, deep p95 ≤ 150 ms on its accelerator.
   The win over AFM's seconds is responsiveness of the sidebar flip and the freed AFM
   queue slot (turn classification currently occupies its own priority tier,
   `AFMRequestQueue.Priority.turnClassification`).
4. **Cross-platform:** one canonical ONNX artifact serving macOS *and* the Windows port.
   Unlike the purpose classifier (a composer/renderer concern), disposition
   classification is **host-side** — it runs where turn ends are ingested (`AppStore`
   today; `nucleic-hostd.exe` on Windows) — so the Windows story is Swift-callable ONNX
   Runtime, not the C# renderer (§6).
5. **A model ladder, one contract:** a bundled **done-lite** every machine runs, and a
   downloadable **done-deep** that spends ANE/NPU headroom on the genuinely ambiguous
   endings (polite closers, buried asks, wait-vs-done phrasing). Same labels, same
   calibration semantics, same wire; machines differ only in which artifact answers.
6. **No architectural churn:** slots in behind `IntelligenceProviding.classifyTurn`'s
   existing seam; `TurnDisposition`, session plumbing, UI, and wire stay as shipped.

**Non-goals:** classifying a *monitor-armed* background wait (that is structural —
`RunFinished.waitingOnBackground`, set by the Claude backend for `nucleic_monitor` or by the
session controller when a queued edit lock outlives its turn — and never reaches classification;
§2.1); summarization or any other
soft-AI surface; server-side classification (privacy posture stays local-only); replacing
the deterministic heuristics (they remain the fallback everywhere, and the shipped
keyword lists are the L0 corroborator for LOW-confidence verdicts).

---

## 1. Current state

The runtime path, end to end (`AppStore.classifyDisposition`, ~line 10359):

1. A turn ends (`RunFinished`). If `waitingOnBackground` is set (monitor armed), the session
   controller persists `.waitingBackground` with that terminal event; the UI host pins background
   resources and skips classification.
2. Otherwise `classifyDisposition` extracts the agent's final reply
   (`HeuristicSummary.lastTurn(events).reply`; no reply → stays plain awaiting-input).
3. **Stalled-ending check:** on a clean completion, if `isWaitingPosture(reply)` fires —
   or the turn ran no tools at all and `isPreamblePosture(reply)` fires — and the session
   hasn't been nudged this streak, inject the matching one-shot continuation
   (`deadWaitContinuationPrompt` steering the agent to a foreground wait,
   `preambleContinuationPrompt` telling it to actually carry out what it announced),
   backend-only so it never reads as the user nagging, and stop.
4. Otherwise `intelligence.classifyTurn(lastReply:)`:
   - **AFM path** (`AppleIntelligence.classifyTurn`): tail-600 chars, classifier-not-
     assistant framing, one word `AWAITING`/`DONE`, heuristic fallback on ambiguity.
   - **Delegated path** (`DelegatedIntelligenceProvider` via
     `IntelligenceRequestKind.classifyTurn`): the same template answered by a mesh peer's
     AFM.
   - **Heuristic default** (`HeuristicTurnClassifier.classify`): trailing `?` or ask
     markers in the tail-400 → `.awaitingInput`, else `.completed`.
5. The verdict is stamped (`controller.setDisposition`), broadcast to remotes, and drives
   the unread dot, feed, notification, and autoship consumers.

What exists to build on: the two heuristic keyword classifiers with clear doc-comments on
their cost asymmetries; the 17-case labeled set referenced in `classifyTurn`'s
measurement note (to be recovered/expanded into fixtures, §4.4); the AFM queue tier;
the delegation wire kind; and the entire `ml/purpose-classifier/` pipeline — validation,
dedupe/split/audit/review machinery (`purpose_data.py`, `prepare_data.py`,
`audit_data.py`, `review_data.py`), the hardened Codex teacher runner
(`label_nucleic_prompts.py`), the SWE-chat import contract (`export_swe_chat.py`,
`label_swe_chat_prompts.py`), MiniLM fine-tune/QAT/distillation training (`train.py`,
`train_mlx.py`, `cache_teacher.py`), fixed-shape ONNX/Core ML export (`export.py`,
`convert_coreml.py`, `quantize_coreml.py`), and the MLX ModernBERT deep stack
(`deep_contract.py`, `deep_model_mlx.py`, `train_deep_mlx.py`).

---

## 2. Why purpose-built beats AFM here

- The task is narrower than purpose routing — 3 labels over a highly conventionalized
  register (coding-agent sign-offs) — and the failure history is documented in-code:
  the macOS 27 beta 4 seed flipped 4/17 cases until the prompt was reworded. A trained
  encoder is immune to OS-seed drift and prompt-wording cliffs.
- AFM availability is environmental (model downloaded? Intelligence on? macOS only).
  Turn-disposition drives *state*, not decoration — autoship and teardown decisions
  currently degrade to keyword heuristics whenever AFM is off, which is exactly when
  they shouldn't. A bundled classifier is always there, including on Windows, where
  today there is no model layer at all.
- `isWaitingPosture` is a 30-entry keyword list with a known false-negative posture
  ("leans inclusive" but only within its list). Wait-vs-done phrasing is fuzzy,
  generative, and adversarially diverse ("I'll keep an eye on the pipeline" vs. "keep an
  eye on the logs if you like") — the canonical trained-model-beats-keywords case.
- Calibration: guided generation guarantees an on-menu label but not a *confidence*.
  A calibrated softmax lets the runtime accept HIGH/MEDIUM and corroborate LOW against
  the heuristics — the same accept/corroborate/escalate contract purpose-lite shipped.

---

## 3. Label and input contract

### 3.1 Labels

Fixed order, canonical strings (dataset, heads, calibration JSON, and runtime all share
it):

| # | Label | Meaning | Runtime mapping |
|---|---|---|---|
| 0 | `done` | The turn reports finished work, states results, gives a final answer, or merely mentions possible future work without asking. Reporting that more could be done is still `done`. | `.completed` |
| 1 | `awaitingUser` | The text puts something to the *user*: ends with a question directed at them, presents options, states it is blocked on their information/approval, or hands the decision back before acting ("Let me know if you want me to proceed", "Your call"). Includes "waiting for your confirmation" phrasings. | `.awaitingInput` |
| 2 | `waitingExternal` | The text declares the agent will wait for a non-user event and be resumed later — a build/CI run, a background task or subagent, a timer, another agent ("I'll report back once CI finishes", "standing by until the deploy completes") — without putting anything to the user. | dead-wait continuation (once per streak), else `.awaitingInput` |

`waitingExternal` replaces `isWaitingPosture` *as a signal source*; the **policy** around
it is unchanged and stays in `classifyDisposition` (one nudge per streak, clean
completions only, never an Orchestra supervisor, never a queued-follow-up race). The
monitor-armed `.waitingBackground` disposition remains structural and out of scope —
by the time this classifier runs, `waitingOnBackground` was already false.

The **announced-but-unstarted** stall (`isPreamblePosture`) is deliberately *not* a
fourth label. Its decisive evidence isn't in the text — "I'll start by reading the file"
is a perfectly good `done` opener on a turn that went on to read the file — it's the
turn record (`turn.actions.isEmpty`). It stays a deterministic call-site check in
`classifyDisposition`, layered *after* this classifier's label, and only ever on replies
this classifier called `done`.

Precedence on genuinely mixed endings (defined for labelers and datagen alike): a
user-directed ask wins over an external wait ("I'll wait for CI — meanwhile, which of
the two flags do you want?" → `awaitingUser`); an external wait wins over reported
progress ("Tests pass; I'll keep monitoring the deploy" → `waitingExternal`).

### 3.2 Input

**Text:** the last lines of the agent's final reply — the tail, exactly where the ask or
wait declaration lands (both shipped heuristics and the AFM prompt already rely on this).
Fixed shape **1 × 256 tokens**, tail-biased truncation: keep the *last* 255 content
tokens (`[CLS]` + signal preamble + `…tail…` + `[SEP]`), dropping the head. 256 rather
than purpose-lite's 128 because reply endings are longer than prompts (multi-paragraph
recaps whose ask is the final line) and the preamble spends a few tokens; the artifact
stays well inside budget.

**Turn signals:** a deterministic, versioned preamble of cheap facts available at the
call site, serialized as text so the artifact keeps a single text input (one tokenizer
contract, no fused-feature graph, trivially portable):

```
[outcome=completed|maxTurns|interrupted|errored] [nudged=0|1] [approvals=N] [tools=N]
```

- `outcome` — `RunFinished.Outcome` (a maxTurns ending is rarely a genuine `done`);
- `nudged` — whether this streak already consumed its stalled-turn continuation
  (`autoContinuedStall`, shared by the dead-wait and announced-but-unstarted flavors), so
  the model sees the same context the policy does;
- `approvals` — open pending-approval count at turn end;
- `tools` — count of tool calls in the final assistant block before the prose (a reply
  directly after heavy tool use ends differently than pure prose).

The preamble grammar is frozen per artifact version and emitted by one shared Swift
function + one shared Python function, both golden-tested (same discipline as the
tokenizer spec). Training data carries real signals where the source has them (history,
SWE-chat) and sampled/neutral signals for synthetic records; an ablation must show the
signals help (or they are dropped from v2 — the text-only model is the fallback posture,
and the preamble tokens are cheap either way).

### 3.3 Confidence

Identical to purpose-lite's contract: temperature-scaled softmax mapped onto
HIGH/MEDIUM/LOW by calibrated top-1 probability and top-2 margin. HIGH/MEDIUM accepted;
LOW must agree with the L0 heuristic pair (`classify` + `isWaitingPosture`, which
jointly produce one of the same three labels) to win, else the heuristic verdict stands.
Verdict provenance (source + artifact version) rides into the session record next to the
disposition, mirroring `PurposeVerdict.Source`/routing-note provenance.

---

## 4. Dataset

Pipeline lives under `ml/done-classifier/`, importing the shared modules from
`ml/purpose-classifier/` rather than forking them (validation, normalization, dedupe,
deterministic splits, review ledgers, manifests — lift `purpose_data.py`'s machinery
into a shared package or import it directly; either way, one implementation).
Raw/intermediate text stays in gitignored `.artifacts/`; canonical JSONL, manifests, and
review ledgers are versioned.

### 4.1 Synthetic v1

Generated the same way purpose v1 was (datagen prompt docs checked in alongside),
targeting ~8–10k records across:

- **Register/length:** terse one-liners → multi-paragraph recaps with the signal in the
  last line; markdown-heavy endings (tables, checklists, code fences) since real agent
  replies end that way.
- **All three labels** with realistic base-rate skew *documented but not extreme* in
  training (evaluation reports per-class, so training can stay closer to balanced).
- **The boundary slices that decide this task** (each a named slice in the manifest,
  feeding the hard-slice gate):
  - *polite-closer:* "Let me know if anything else comes up" (`done`) vs. "Let me know
    if you want me to proceed" (`awaitingUser`);
  - *user-wait vs. external-wait:* "waiting for your go-ahead" vs. "waiting for the
    deploy";
  - *done-looking wait:* "All tests pass. I'll report back when CI finishes" —
    the autoship-poisoning case the dead-wait machinery exists for;
  - *mentioned-not-asked future work:* "A follow-up could tighten X" (`done`);
  - *rhetorical/embedded questions:* a `?` inside quoted code, a heading, or a
    self-answered question ("Why did this fail? Because…") — the heuristic's known
    false-AWAITING triggers;
  - *ask-above-the-fold:* the question sits a paragraph before a closing summary, so
    tail-biased truncation and attention both get exercised;
  - *maxTurns/errored endings* with confident-sounding text (signal-preamble
    discrimination).
- **`vague-eval` analogue:** endings whose disposition is genuinely indeterminate from
  the text ("Okay.", a bare code block) — abstention-only, never trained, gated LOW.

### 4.2 Nucleic history

The richest source, because the transcript records **what actually happened next** —
near-ground-truth the teacher can use:

- New `export_nucleic_turns.py` (pattern of `export_nucleic_prompts.py`): walk local
  transcripts, emit one candidate per *turn end* — final assistant reply tail, real
  signal preamble, plus teacher-only context: the next event after the turn (user sent a
  message answering a question? user said "go ahead"? session shipped/idle-reaped? the
  dead-wait nudge fired? a monitor tick resumed it?). Cap per-session and per-project
  concentration; exact/near-dedupe on the normalized tail (sign-off boilerplate is
  highly repetitive — expect a steep funnel, report it).
- Labeling via the hardened Codex runner (`label_nucleic_prompts.py` lineage):
  **tail + signals + what-happened-next** go to the teacher; **only the tail + signals**
  survive into the student record (the same context-rich-teacher / lean-student split as
  the SWE-chat purpose labeler, with the same `recoverableFromTail` decision — if the
  label is only knowable from the aftermath, the record is abstention-evidence, not
  training data). Same injection boundary: transcript text is untrusted data.
- Privacy: history is the user's own local data; the teacher call rides the existing
  subscription `codex exec` path already accepted for `label_nucleic_prompts.py`. The
  repository's secret/PII scan runs before any derived record is retained.

### 4.3 SWE-chat v2

Real multi-agent traffic, and the source most representative of non-Claude phrasing
(Codex, Gemini CLI, Cursor, OpenCode, Copilot CLI sign-offs read differently). Inherits
the **entire** acquisition/source contract from PURPOSE_CLASSIFIER §4.1 — gated access
via `HF_TOKEN`, pinned revision, ODC-By license and attribution, hashed manifests,
removal-request lineage, funnel reporting, secret/PII scan — and extends the extraction:

- Keep conversational `assistant_response` turns that **end a turn** (the next
  conversational event is a user message or the session ends); take the reply tail.
- Teacher context: the following user message (did they answer a question? give
  approval? start unrelated work?) — again teacher-only, never in the student record.
- Synthesize what signals the dataset supports (tool-call counts precede the response in
  the rows; outcome generally unavailable → neutral token, which the preamble grammar
  reserves).
- Split by repository (user-grouped where possible) before stratification; freeze a
  real-session holdout **before** any training touches the partition, and score the
  first trained artifact on it as the real-traffic baseline.

### 4.4 Fixtures and frozen set

- Recover/reconstruct the 17-case set from `classifyTurn`'s measurement note and expand
  to a **~150-record shipped fixture set**
  (`Tests/NucleicCoreTests/Fixtures/turn-dispositions.json`), hand-labeled, covering
  every slice in §4.1 plus real (sanitized) history endings. Fixtures stay entirely
  outside training, forever — they are the eval harness's spine and the
  `HeuristicTurnClassifier` regression net (both heuristics get scored against them too,
  giving the first measured baseline for the shipped keyword lists).
- Frozen test: fixture set + stratified synthetic/history/SWE-chat holdouts, membership
  and hashes locked in `data/dataset-v1-manifest.json` exactly like purpose v1. All
  `vague-eval`-analogue records are validation/test only.
- Same audit/review machinery: deterministic ≥ 10% human-review sample plus all
  boundary/mixed/injection-like cases; adjudicated ledger versioned before training.

---

## 5. Models

### 5.1 `done-lite`

- **Architecture:** MiniLM-class 6-layer/384-dim encoder + linear 3-way head, fine-tuned
  end-to-end; the purpose-lite recipe verbatim (distilled QAT via cached teacher logits,
  MLX on Apple Silicon, PyTorch parity) with the 1×256 tail-biased input. Artifact
  ≤ 25 MB int8-QDQ on disk; p95 ≤ 20 ms *on CPU* — turn ends are once-per-minutes
  events, so accelerator residency is a nicety here, not a policy (no debounce-tick
  energy argument; `.cpuAndNeuralEngine` remains the macOS default because it is free
  to request).
- **Bundled everywhere** (macOS resource + Windows artifact): classification must never
  depend on a download, because disposition drives state.

### 5.2 `done-deep`

- **Architecture:** ModernBERT-class encoder on the existing MLX deep stack
  (`deep_contract.py`/`deep_model_mlx.py` generalized to take this label contract),
  **base (~150M) first**, 512-token window (the ask-above-the-fold and long-recap cases
  are where capacity pays). Heads: primary 3-way (same calibration contract), plus an
  auxiliary binary *user-directed-question-present* head (cheap supervision that
  sharpens the `done`/`awaitingUser` boundary; advisory, not consumed by routing).
- **Earn-your-size ladder, same rule as purpose:** base ships only on a **≥ +3-point
  hard-slice win over done-lite**; large (~400M) is trained as an ablation rung only if
  base ships and must beat base by ≥ 2 points on the hard slice — otherwise the delta
  funds dataset work. Given the task is 3-way and narrower than purpose, the honest
  expectation is that lite saturates it; deep exists to prove or disprove that with
  gates, not vibes.
- **Distribution & selection:** rides the *same* on-demand asset plumbing and runtime
  selection ladder PURPOSE_CLASSIFIER items 8–9 build (download/verify/pin, accelerator
  residency checks, idle-unload, power-transition stepping). Deep answers when present
  and accelerator-resident; lite is the always-loaded floor. If purpose-deep's asset
  machinery is not yet shipped when done-deep is ready, done-deep waits — it must not
  grow parallel plumbing.

### 5.3 Artifacts, conversion, versioning

Identical contract to PURPOSE_CLASSIFIER §4.5: canonical ONNX (opset ≥ 17) + exported
tokenizer/normalization spec + signal-preamble grammar + calibration JSON, one
`.mlmodelc` conversion for macOS with a ≥ 99.5% label-agreement parity gate, fp16 and
int8-QDQ variants, naming `done-lite-v<N>`/`done-deep-v<N>`, version string riding the
disposition provenance, previous artifact kept one release for revert
(`nucleic.doneClassifierVersion`).

---

## 6. Runtime integration

### 6.1 macOS

- New `TurnDispositionMLClassifier` (NucleicApp) behind a small seam:
  `classify(tail: String, signals: TurnSignals) async -> DispositionVerdict?`
  (nil = unavailable → layering skips it, exactly like AFM's nil). Lazy load on first
  turn end, warm per app run, own actor — the `PurposeMLClassifier` pattern.
- `AppleIntelligence.classifyTurn` layering becomes: **L1 model** (HIGH/MEDIUM accept;
  LOW corroborate against L0 heuristics) → L2 AFM (kept only through the canary cycle,
  then removed — this plan's whole point) → heuristic default. The
  `classifyTurn(lastReply:)` protocol signature stays; the provider computes the signal
  preamble from context it already has (an additive optional `signals` parameter with a
  neutral default keeps every existing conformer compiling).
- `classifyDisposition` change is minimal and behavioral-contract-preserving: the
  dead-wait branch consults the classifier's `waitingExternal` (falling back to
  `isWaitingPosture` when the model abstains LOW without heuristic agreement); every
  policy guard around it is untouched.
- Kill switch `nucleic.doneClassifierEnabled` (default false until rollout);
  `nucleic.doneClassifierModel` (`auto`|`lite`|`deep`|`off`).

### 6.2 Windows (hostd-side — the divergence from the purpose plan)

Turn ends are ingested by `nucleic-hostd.exe` (Swift), so classification lives there,
not in the WinUI renderer:

- **Runtime:** ONNX Runtime's **C API** called from Swift via a small C shim target —
  the App SDK's Windows ML shared runtime exposes the ORT ABI, so hostd links the
  OS-managed runtime rather than bundling a private ORT (same no-bundle rule as
  PURPOSE_CLASSIFIER §6.1). EP policy is simple here: `MAX_EFFICIENCY` always — a
  once-per-turn-end CPU inference of a 23 MB model is milliseconds; there is no
  debounce-tick energy story, and deep gates on an NPU/GPU EP taking the graph exactly
  as the purpose plan specifies.
- **Degradation ladder:** runtime unavailable (OS < 24H2, App SDK < 1.8.1, artifact
  missing, shim init failure) → the pure-Swift `HeuristicTurnClassifier` pair, which
  already compiles for Windows in NucleicCore. Windows never blocks turn-end processing
  on classification.
- Because this is hostd-side, it needs **no renderer, no new wire verbs, and does not
  wait on the port's §7 milestone** — it lands with hostd itself. (If the Swift↔ORT shim
  proves hostile in practice, the recorded fallback is delegating classification to the
  C# renderer over an additive sync verb — explicitly second choice, since it makes a
  state decision depend on a renderer being connected.)

### 6.3 Wire & delegation

- No new wire kinds. `IntelligenceRequestKind.classifyTurn` (mesh delegation) is kept
  for peers, and the signal preamble rides inside the existing text payload — additive,
  content-minimal, old peers tolerate it as ordinary prompt text.
- Once the local model is default-on, the delegated path demotes the same way AFM does:
  a machine with a bundled classifier never delegates turn classification (the model is
  strictly cheaper than a wire round-trip).

---

## 7. Evaluation and rollout gates

1. **Frozen set gates** (`done-lite`): overall ≥ 96% on label-scorable records;
   per-class recall ≥ 90%; plus the **direction gates**, the real contract:
   - true-`done` misread as `awaitingUser`/`waitingExternal` (stops autoship) ≤ 3%;
   - true-`awaitingUser` misread as `done` (ships/tears down a chat that asked) ≤ 4%;
   - true-`waitingExternal` misread as `done` (permanent dead-end) ≤ 5%.
   `vague-eval` analogue: LOW ≥ 90%, abstention-scored only. **`done-deep`:** ≥ +3
   points over lite on the frozen hard slice or it doesn't ship (§5.2).
2. **Baselines, measured not assumed:** the shipped heuristics and (on one macOS
   machine) the AFM path are scored on the same frozen set before the first model
   candidate is judged — the model must beat both, and the report becomes the first
   quantitative record of what AFM Done-detection actually delivers.
3. **Parity:** Core ML ↔ ONNX label agreement ≥ 99.5%; the Swift and Python
   preamble/tokenizer implementations pass shared golden files; calibration JSON is the
   single source of acceptance thresholds on all platforms.
4. **Latency:** lite p95 ≤ 20 ms CPU; deep p95 ≤ 150 ms on its gated accelerator;
   asserted in eval.py and a loose perf smoke test. Never on any user-visible path.
5. **Behavioral invariants** (unit-tested against the runtime, not the model): the
   stalled-turn continuations still fire at most once per streak *between them*; a queued user follow-up
   still suppresses the nudge; Orchestra supervisors are still exempt; `.waitingBackground`
   turn ends still bypass classification entirely; a LOW-without-corroboration verdict
   reproduces today's heuristic behavior bit-for-bit.
6. **Rollout:** ship dark behind `nucleic.doneClassifierEnabled=false` for one canary
   cycle with **local A/B logging** — model, AFM, and heuristic verdicts all recorded in
   the disposition provenance on real turn ends; flip default-on when disagreement
   analysis shows the model ≥ AFM on real traffic; **remove the AFM classifyTurn layer**
   (and the mesh-delegated template with it) after two clean releases — that removal is
   this document's definition of done. `isWaitingPosture` stays in the tree as the L0
   corroborator/fallback but stops being the sole dead-wait trigger at default-flip.
   `isPreamblePosture` is untouched by this project — it guards a different stall and
   keys off the turn record rather than the label.
   Deep follows one cycle after lite, gated as in §5.2.

---

## 8. Risks / open questions

- **Class imbalance & rarity of `waitingExternal`:** real traffic is mostly
  `done`/`awaitingUser`; the external-wait posture is rare but the most expensive to
  miss. Mitigations: synthetic slice weighting, per-class recall gates, and keeping the
  heuristic as a belt-and-suspenders OR-trigger during the canary cycle (either source
  can fire the nudge; disagreements get logged for the next data round).
- **Sign-off boilerplate near-duplication:** agent endings are templated ("Let me know
  if you'd like…") — near-dedupe will cut deep, and a model can overfit surface
  templates while missing the semantic ask. The boundary slices (§4.1) and
  fixture diversity are the defense; report the dedupe funnel honestly.
- **Signal-preamble leakage:** teacher labels must come from text + aftermath, never
  from the preamble alone (an `outcome=maxTurns` token must not become a label shortcut
  that overrides a genuinely finished-sounding reply). The ablation (§3.2) and a
  no-preamble eval column keep this measurable.
- **Tail truncation vs. ask-above-the-fold:** 256 tokens of tail may clip a question
  followed by a long code block. The slice exists to measure it; the recorded fallback
  is prose-preferring tail extraction (strip trailing fenced blocks before truncation,
  deterministically, in the shared normalization spec).
- **Swift↔ONNX Runtime on Windows:** the C-shim approach is unproven in this codebase;
  the renderer-delegation fallback is specified (§6.2) but second-choice. De-risk with a
  spike before committing item 6's schedule.
- **Shared-module coupling with `ml/purpose-classifier/`:** importing its data machinery
  avoids a fork but couples releases; extracting a shared `ml/common/` package is the
  clean cut. Decide at item 1, favoring extraction only if the import proves awkward in
  practice.
- **Open:** should `waitingExternal` HIGH-confidence eventually stamp a distinct visible
  disposition (sidebar "Waiting on CI…") instead of riding `.awaitingInput` after the
  nudge? Deliberately out of scope — it changes UI semantics, not classification; the
  label contract already supports it additively.

---

## 9. Work items

| # | Item | Depends on | Deliverables |
|---|---|---|---|
| 1 | Fixture set + baselines | — | ~150-record `turn-dispositions.json` fixtures; eval harness scoring both heuristics (+AFM on one Mac) against them; shared-module decision (import vs. `ml/common/`) |
| 2 | Synthetic v1 + signal grammar | 1 | datagen docs, ~8–10k records with slices per §4.1, preamble grammar + golden files (Swift/Python), frozen v1 manifest |
| 3 | Nucleic-history exporter/labeler | 2 | `export_nucleic_turns.py`, teacher labeling with aftermath context + `recoverableFromTail`, review ledger, funnel report |
| 4 | `done-lite` training + export | 2 (3 augments) | distilled-QAT int8-QDQ ONNX ≤ 25 MB, tokenizer+preamble spec, calibration JSON, frozen reports incl. direction gates |
| 5 | macOS runtime + dark-ship | 4 | `TurnDispositionMLClassifier`, layering + kill switch/pin, behavioral-invariant tests, A/B disposition provenance logging |
| 6 | Windows hostd runtime | 4; ORT-shim spike | Swift↔ORT C shim, `MAX_EFFICIENCY` session, heuristic degradation ladder, shared threshold JSON |
| 7 | SWE-chat v2 turn-endings pass | 2; purpose §4.1 importer contract | gated pinned import, turn-end extraction + teacher labeling, repo-grouped split, frozen real-traffic holdout, `dataset-v2-manifest.json` |
| 8 | Rollout: default flip + AFM retirement | 5 (+6 for Windows), one canary cycle | disagreement analysis, default-on, AFM classifyTurn layer + delegated template removal after two clean releases |
| 9 | `done-deep` (conditional) | 4, 7, purpose deep-asset plumbing | ModernBERT-base heads on the shared MLX stack, hard-slice gate vs. lite, asset-ladder integration; large only per §5.2 |

Items 1–4 are pure pipeline work, independent of app releases. Item 5 can land dark at
any time. Item 9 is optional by construction — if lite holds every gate, deep is a
measurement that proved the doc's saturation expectation, not a shipping obligation.
