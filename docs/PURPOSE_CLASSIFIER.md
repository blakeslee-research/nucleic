# PURPOSE_CLASSIFIER — a purpose-built prompt classifier for Intelligence routing

> **Status:** plan, 2026-07-30. Follow-on to the Intelligence slider (the purpose-routed
> model/effort feature in `Sources/NucleicCore/IntelligenceRouting.swift` +
> `PromptPurpose.swift`). This document specifies replacing the *generic* on-device LLM
> layer of the purpose classifier with a **purpose-built classifier** — smaller, faster,
> deterministic, and more accurate — and doing it **cross-platform**, with first-class
> Windows parity via Windows ML. Written to be self-contained: an agent picking up any work
> item in §10 should be able to execute it from this document plus the referenced files.

---

## 0. Summary and goals

The Intelligence slider routes each prompt by (purpose × level) → (model, effort). Purpose
comes from a layered classifier; today the model layer is Apple Foundation Models (AFM)
guided generation — a ~3B *generalist* chat model pressed into an 8-way labeling job. That
is simultaneously overkill (hundreds of ms, a whole LLM) and underfit (no task-specific
training; prompt-engineering ceiling). An 8-way intent classifier over short coding prompts
is a classic small-model problem.

**Goals**

1. **Accuracy:** ≥ 95% on the held-out eval set (vs. the ~90% acceptance gate the layered
   AFM path was specced to). Misroutes must still never cross more than one cost tier —
   the routing matrix's tier-smoothness invariant (`IntelligenceRoutingTests`) stays the
   damage bound *independent of any classifier*.
2. **Latency:** p95 ≤ 20 ms per classification (vs. seconds for AFM) — cheap enough to run
   on every debounce tick, not just the settled draft.
3. **Determinism & auditability:** same input → same verdict; a misclassification is
   traceable to exemplars/training data, not to a generation's mood.
4. **Cross-platform:** one canonical model artifact that serves macOS *and* the Windows
   port (WINDOWS_PORT.md), where AFM does not exist. Today Windows parity for
   classification is heuristics + optional agent-CLI escalation only.
5. **No architectural churn:** the classifier slots into the existing layer stack behind
   `PurposeVerdict.Source`; routing, session plumbing, UI, and wire stay as shipped.

**Non-goals:** classifying anything beyond `PromptPurpose.classifiable` (8 labels);
server-side classification (privacy posture stays local-only); replacing the deterministic
heuristics (they remain the fast path and the last-resort fallback everywhere).

---

## 1. Current state (as shipped)

Layering (see `Sources/NucleicApp/PromptPurposeService.swift`, mirrored in
`DelegatedIntelligenceProvider.classifyPromptPurpose`):

| Layer | What | Where it runs today |
|---|---|---|
| L0 | `HeuristicPurposeClassifier` (keyword buckets + structure) — HIGH-confidence verdicts are final | Everywhere (pure Swift, NucleicCore — compiles on macOS/Linux/Windows) |
| L1 | AFM guided generation (`PurposeVerdictGen`, fixed label set) | macOS only (`AppleIntelligence.swift`) |
| L2 | One-shot `claude -p --model haiku` escalation (`AgentCLIIntelligenceBackend`) | Anywhere with a logged-in agent CLI |
| L3 | `PurposeVerdict.general` → the deliberately mid-tier routing row | Everywhere |

Shared assets already in place that this plan builds on: the 82-prompt labeled fixture set
(`Tests/NucleicCoreTests/Fixtures/purpose-prompts.json`), the eval harness
(`PromptPurposeClassifierTests`, incl. the `NUCLEIC_PURPOSE_EVAL=1` end-to-end gate), the
tier-drift invariant, the additive wire kind `classifyPromptPurpose`, and the
`PurposeVerdict.Source` provenance enum.

---

## 2. Why purpose-built beats generic AFM here

- A fine-tuned/trained small encoder sees *thousands* of in-domain examples; AFM sees an
  instruction and 8 label definitions. On short, jargon-heavy coding prompts that gap is
  typically 5–15 accuracy points.
- Guided generation guarantees an on-menu label but not a *calibrated* one; a trained
  classifier gives usable softmax margins, which the layering contract (accept / corroborate
  / escalate) is built around.
- AFM availability is environmental (model downloaded? Intelligence setting on? macOS
  only). A shipped classifier is always there — including on Windows.
- LoRA-adapting AFM itself was considered and **rejected**: Apple's adapter toolkit pins
  adapters to the base-model version, and Apple retrains the base across OS updates — a
  perpetual retrain-and-reship treadmill that buys nothing over a task-owned model for a
  fixed 8-label task.

---

## 3. Phase 1 — embedding + centroid classifier (Apple platforms, days of work)

A stopgap that likely already beats generic AFM, and produces the confidence machinery
Phase 2 reuses.

- **Mechanism:** embed the normalized prompt head (≤ 600 chars) with Apple's
  `NLContextualEmbedding` (on-device, macOS 14+; asset download via `requestAssets` with a
  graceful "not ready → skip layer" path). Classify by cosine similarity against
  per-purpose **centroids** computed from a curated exemplar set; confidence = top-two
  margin mapped onto `PurposeVerdict.Confidence` (thresholds picked on the fixture set).
- **Exemplars:** `Sources/NucleicApp/Resources/purpose-exemplars.json` (~30–60 per
  purpose), seeded from the fixture set plus hand-written variants. Reviewable in PR like
  any code; a misclassification is fixed by editing exemplars and re-running the eval.
- **Placement:** new L1 ahead of AFM. `PurposeVerdict.Source` gains `.custom`. AFM demotes
  to "only when the centroid margin is low"; everything else in the stack is untouched.
- **Not portable:** `NLContextualEmbedding` is Apple-only. Windows keeps its current
  ladder until Phase 2 — this phase must not be the parity story, only the quick win.

Deliverables: `PurposeCentroidClassifier` (NucleicApp), exemplar resource (first
`resources:` block for the NucleicApp target in Package.swift), thresholds derived from and
locked by `PromptPurposeClassifierTests` extensions.

---

## 4. Phase 2 — trained cross-platform classifier (the real thing)

### 4.1 Dataset

- **Synthesis:** generate ~5,000–8,000 labeled prompts with a frontier model — per purpose,
  varied register (terse/verbose), length (2 words → pasted stack traces), domain (web,
  systems, mobile, data), language quirks, and deliberate near-boundary cases
  (backend-vs-writing "update the API docs…", refactor-vs-quickFix "rename X everywhere").
  Store under `ml/purpose-classifier/data/` with a generation manifest (prompts used,
  model, date) so the set is reproducible and auditable.
- **Curation:** dedupe (near-duplicate embedding filter), spot-check ~10% by hand, keep the
  82 shipped fixtures **out of training** — they join the held-out eval set.
- **Splits:** ~80/10/10 train/val/test, stratified per purpose; test set frozen at ~500+
  prompts and versioned. The CI accuracy gate runs against the frozen test set.
- **Local feedback corpus (opt-in, local-only):** when a user overrides the resolved chip's
  routed pick, append (normalized-prompt-hash, predicted purpose, chosen model) to a local
  JSONL under Application Support. Never leaves the machine; harvested manually during
  development as hard-case candidates for the next training round.

### 4.2 Model and training

- **Architecture:** MiniLM-class sentence encoder (6-layer, 384-dim) + linear
  classification head, fine-tuned end-to-end on the 8 labels; int8-quantized. Artifact
  budget: **≤ 25 MB** on disk, CPU inference ≤ 10 ms for a 128-token input on Apple
  silicon / modern x64 — no GPU/NPU required (and none requested; see §6).
- **Pipeline:** Python under `ml/purpose-classifier/` (train.py, export.py, eval.py),
  pinned requirements, one-command retrain. Outputs the canonical artifact + a metrics
  report the PR must include.
- **Calibration:** temperature-scale on the validation split; map calibrated top-1
  probability and top-2 margin onto HIGH/MEDIUM/LOW using the same acceptance semantics the
  layers already implement (HIGH/MEDIUM accepted; LOW must agree with L0 to win).
- **Fallback option (if the ONNX toolchain fights us on macOS):** Create ML
  `MLTextClassifier` on the same dataset for the Apple side only, keeping ONNX for Windows.
  Two artifacts from one dataset — acceptable but second-choice; see parity gate below.

### 4.3 Artifacts, conversion, versioning

- **Canonical artifact: ONNX** (opset ≥ 17), one file, one tokenizer spec (exported
  vocab + normalization rules — no runtime HuggingFace dependency).
- **macOS runtime:** convert ONNX → Core ML (`coremltools`) at build time in the pipeline;
  ship the `.mlmodelc` as a NucleicApp resource; run via Core ML on CPU/ANE.
  **Numeric-parity gate:** eval.py must score the Core ML artifact and the ONNX artifact on
  the frozen test set; label agreement ≥ 99.5% and identical accuracy-to-the-gate, or the
  conversion is rejected (this is what makes "one model, two runtimes" honest).
- **Windows runtime:** the ONNX artifact as-is, via Windows ML (§6).
- **Versioning:** artifacts named `purpose-classifier-v<N>.<onnx|mlmodelc>`; the version
  string rides `PurposeVerdict.reason` provenance and the session routing note, so field
  behavior is attributable to a model version. Old artifact kept for one release for a fast
  revert (`nucleic.purposeClassifierVersion` defaults key as the pin/kill switch).

---

## 5. macOS runtime integration

- New `PurposeMLClassifier` (NucleicApp) conforming to a small
  `PurposeModelClassifying` seam: `classify(head: String) async -> PurposeVerdict?`
  (nil = model unavailable/not loaded — layering skips it, exactly like AFM's nil).
- `PromptPurposeService` layer order becomes: L0 heuristics → **L1 PurposeMLClassifier**
  (Phase 1: centroid; Phase 2: Core ML) → L2 AFM (only while it still beats or backstops
  L1 — removed once §8's gates pass two releases in a row) → L3 agent CLI → L4 general.
- Loading: lazily on first classification, off the main thread, kept warm per app run.
  Classification stays purely a debounce-time affair; the send path's 400 ms grace and
  synchronous-heuristic fallback are unchanged.
- Kill switch: `nucleic.purposeClassifierEnabled` (default true once shipped) — distinct
  from the slider toggle, so support can disable the model layer without losing routing.

---

## 6. Windows parity

### 6.1 Research findings (July 2026) — what "the right way" currently is

The suggested "Windows ML powered by the ONNX Runtime with DirectML" is *half* right, and
the half that changed matters:

- **Windows ML (the new one) is the correct runtime.** It reached **GA** and ships in the
  **Windows App SDK (1.8.1+)**, targeting Windows 11 **24H2 (build 26100) or later**. It
  embeds a shared, OS-managed **ONNX Runtime** — apps stop bundling their own ORT — with
  APIs in `Microsoft.Windows.AI.MachineLearning` (and the `Microsoft.ML.OnnxRuntime`
  surface on .NET 8+ / C++20). ([Get started](https://learn.microsoft.com/en-us/windows/ai/new-windows-ml/get-started),
  [overview](https://learn.microsoft.com/en-us/windows/ai/new-windows-ml/overview),
  [GA report](https://windowsforum.com/threads/windows-ml-ga-production-ready-on-device-ai-runtime-for-windows-11.381965/))
- **DirectML is legacy.** Microsoft lists DirectML as a *legacy* execution provider in
  sustained engineering; new development moved to Windows ML's **execution-provider
  catalog**, which downloads and manages vendor EPs dynamically (QNN for Qualcomm NPUs,
  OpenVINO for Intel, NvTensorRT-RTX for NVIDIA, VitisAI, MIGraphX) per device.
  ([Supported execution providers](https://learn.microsoft.com/en-us/windows/ai/new-windows-ml/supported-execution-providers),
  [EP install/initialize](https://learn.microsoft.com/en-us/windows/ai/new-windows-ml/initialize-execution-providers),
  [DirectML status issue](https://github.com/microsoft/onnxruntime/issues/23783))
- **Plan accordingly:** target Windows ML with the **CPU EP** as the required baseline —
  a ≤ 25 MB int8 text classifier needs single-digit milliseconds on CPU; NPU/GPU EPs are a
  free upgrade via `ExecutionProviderCatalog` when present, never a requirement. Do not
  take a DirectML dependency; do not bundle a private ONNX Runtime (the App SDK's shared
  runtime is the point). Phi Silica / Foundry Local (Windows' local LLMs) were considered
  and rejected for this task for the same reason AFM is being demoted: generalist LLMs are
  the wrong tool for a fixed 8-label classifier (Phi Silica remains the planned Windows
  analogue for the *generative* soft-AI surfaces per WINDOWS_PORT.md §UI table).

### 6.2 Where it runs in the Windows architecture

WINDOWS_PORT.md D1 splits the product into `nucleic-hostd.exe` (Swift, authority) and
`Nucleic.exe` (WinUI 3 C#, a *renderer* over the sync protocol, like the iPhone). That
split decides everything:

- **Classification runs in the C# renderer** (`Nucleic.exe`), where the composer and the
  keystrokes live — same reasoning that put Phi Silica calls on the C# side of the port's
  responsibility table. Implementation: `PurposeClassifier.cs` over Windows ML, loading the
  same canonical `purpose-classifier-v<N>.onnx` + tokenizer spec, applying the same
  calibrated thresholds (shipped alongside the artifact as JSON so C# and Swift can't
  drift on acceptance rules).
- **L0 heuristics on Windows:** `HeuristicPurposeClassifier` is pure NucleicCore Swift and
  already compiles for Windows — but hostd, not the renderer, runs Swift. Rather than
  reimplement keyword buckets in C#, the renderer treats the model as its only local
  layer and defers L0 to the routing request (below). The HIGH-fast-path saving matters
  on macOS (skip an LLM); on Windows the model itself is ~10 ms, so a fast path buys
  nothing.
- **Routing stays in hostd (single source of truth).** Add an additive request/response
  pair to the sync protocol: the renderer sends draft-purpose + level
  (`WireRouteIntelligence { purposeRaw, level, backendLockRaw? }`), hostd answers with the
  `IntelligenceRouter` resolution (model, effort, reason) — hostd applies connected
  providers, the pin, degradation, codexPro, and clamps, exactly as the macOS composers do
  in-process. The chip renders the answer; send passes the resolved strings through the
  existing `startChat` verb unchanged. (Alternative considered: project the whole matrix
  wire-side like `WireModelCatalog` and route in the renderer — rejected for now; the
  matrix changes more often than the wire should, and hostd knows liveness/pins locally.)
- **Escalation on Windows:** hostd can already run L2 (`AgentCLIIntelligenceBackend`,
  `claude -p` works on Windows once the CLI is present) — the routing request's answer may
  carry hostd's own verdict when the renderer sends "purpose unknown/low", preserving the
  full ladder without the renderer knowing about CLIs.
- **Degradation ladder on Windows** (each step is a strict subset, never a failure):
  Windows ML unavailable (App SDK < 1.8.1, OS < 24H2, artifact missing) → renderer sends
  "purpose unknown" → hostd answers with L0 heuristics (+L2 if available) → worst case the
  `general` row. Windows never blocks a send on classification, same contract as macOS.

### 6.3 Windows work items land with, not after, the port

The Windows composer (WinUI) does not exist yet (WINDOWS_PORT §7 is in execution). The
parity requirement on this plan is that the **artifacts and wire verbs be
renderer-agnostic** from day one — the same routing request also gives the iOS composer a
path to the slider later, for free.

---

## 7. Wire & delegation changes (all additive)

- `WireRouteIntelligence` request/response on the renderer sync protocol (§6.2) —
  additive message kinds, tolerated-by-ignoring on old peers per SYNC's forward-compat
  rules; `WireMessageTests` round-trip coverage.
- No change to `IntelligenceRequestKind.classifyPromptPurpose` (the host→device delegation
  path); the prompt-twin rule in `IntelligenceDelegation.swift` continues to apply to the
  L2/L3 templates only.
- `PurposeVerdict.Source` += `.custom`; session routing note gains the classifier version
  string (§4.3). Both are additive Codable.

---

## 8. Evaluation and rollout gates

1. **Frozen test set** (~500+, incl. the 82 shipped fixtures): accuracy ≥ 95%; per-purpose
   recall ≥ 85% (no label allowed to rot silently while the average looks fine).
2. **Tier-drift invariant** re-run over *model* predictions (not just heuristics): every
   test-set misroute within one cost tier at all levels/lanes. This test already exists —
   extend it to consume the model's predictions file emitted by eval.py.
3. **Parity gates:** Core ML↔ONNX label agreement ≥ 99.5% (§4.3); C#↔Swift threshold
   config is one shared JSON so acceptance semantics can't fork.
4. **Latency:** p95 ≤ 20 ms (M-series CPU and a mainstream x64 laptop), measured in eval.py
   and asserted loosely in a perf smoke test.
5. **Rollout:** ship dark behind `nucleic.purposeClassifierEnabled=false` for one canary
   cycle with A/B logging *locally* (both verdicts recorded in the routing note's reason);
   flip default on when disagreement analysis shows the model ≥ AFM on real drafts; remove
   the AFM layer (L2 demotion, §5) after two clean releases.

---

## 9. Risks / open questions

- **Windows ML floor:** 24H2+ and App SDK 1.8.1+ — older Windows 11 installs silently get
  the hostd-side ladder only. Acceptable (parity of *behavior contract*, not of layer
  count); revisit if the port's minimum OS lands lower than 24H2.
- **Tokenizer drift:** shipping our own exported tokenizer spec avoids runtime deps but
  means the exporter must be tested against golden tokenizations (add to eval.py).
- **Dataset bias:** synthetic prompts skew toward the generator's phrasing. Mitigations:
  multiple generator models, the local override corpus (§4.1), per-purpose recall gates.
- **NucleicApp resources:** first `resources:` block for the app target (Phase 1) — verify
  `scripts/package-app.sh` carries bundle resources into the packaged .app.
- **Open:** should the in-session per-turn re-route also use the model on Windows
  renderers, or only at chat start? (Proposed: same as macOS — every turn; the wire
  request is cheap.)

---

## 10. Work items

| # | Item | Deliverables |
|---|---|---|
| 1 | Phase-1 centroid classifier (Apple) | `PurposeCentroidClassifier`, exemplar JSON resource, `.custom` source case, thresholds locked in tests |
| 2 | Dataset pipeline | `ml/purpose-classifier/` synth+curate+split scripts, frozen test set v1, generation manifest |
| 3 | Training + export | train/export/eval scripts, canonical ONNX ≤ 25 MB, tokenizer spec, calibration JSON, metrics report |
| 4 | macOS Core ML runtime | ONNX→Core ML conversion in pipeline, parity gate, `PurposeMLClassifier`, lazy warm loading, kill-switch key |
| 5 | Eval hardening | test-set accuracy + per-purpose recall gates, tier-drift over model predictions, latency smoke |
| 6 | Wire routing verbs | `WireRouteIntelligence` request/response, hostd handler over `IntelligenceRouter`, `WireMessageTests` |
| 7 | Windows ML runtime (with the port's §7 renderer) | `PurposeClassifier.cs` (Windows App SDK 1.8.1+, CPU EP baseline, EP catalog opportunistic), shared threshold JSON, degradation ladder |
| 8 | Rollout | dark-ship + local A/B logging, default flip, AFM layer retirement |

Items 1–5 are independent of the Windows port's schedule; 6 can land any time (additive);
7 rides the port's renderer milestone.
