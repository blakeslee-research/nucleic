# Claude Opus 5.6 and Sonnet 5.6 in the Intelligence router (December 2026)

Research behind updating the Claude lane in `IntelligenceRouter`
(`Sources/NucleicCore/IntelligenceRouting.swift`) and retiring `claude-opus-5-5` /
`claude-sonnet-5-5` via `ModelSuccession` after Anthropic's December 21, 2026 release of
**Claude Opus 5.6** (`claude-opus-5-6`) and **Claude Sonnet 5.6** (`claude-sonnet-5-6`).
Gathered 2026-12-29.

## Method: fairness and anchoring

Same rules as `docs/research/GEMINI4_ROUTING_2026-12.md`:

1. **Independent evidence first.** Artificial Analysis (AA) runs by effort level, CodeRabbit's
   independent code-review harness, Cognition's FrontierCode 2.0, and Arena's human-preference
   boards.
2. **Anchor, don't inflate.** Existing GPT-6 and Gemini 4 competence scores stay fixed; Claude
   5.6 is placed relative to them so the ±4 `marginalCompetenceBand` remains honest. Where a
   peer still leads (`analysis` → Gemini 4 Neon, `mathScience` → GPT-6 Astra, `quickFix` →
   GPT-6 Luna, `planning.max` → Fable 5.2), it keeps its lead.
3. **Cross-version eval caution.** Some AA evals bumped versions between the Dec 7 Gemini 4
   capture and Dec 21 (e.g. AutomationBench v1.5, GDP.pdf v1.1; CritPt v2 retired in AA v5.1),
   so cross-version jumps are discounted rather than taken at face value.
4. **Sentiment moves a score at most one point**, and only for complaints repeated across
   independent developer reports.

## Specifications & effort economics

- **Model IDs:** `claude-opus-5-6` ($4 / $20 per 1M tokens, T2, 1M context, flat long-context
  pricing) and `claude-sonnet-5-6` ($2 / $10 per 1M tokens, T1, 1M context). Same price, window,
  and effort ladder (`low`, `medium`, `high`, `xhigh`, `max`) as 5.5 — strict successors.
- **Always-on adaptive thinking** defaulting to `medium`.
- **Neither routes at `max`:**
  - **Opus 5.6** peaks on FrontierCode 2.0 at `xhigh` (**57.6%**, ~$3.12/rollout) and *drops* at
    `max` (56.0%, ~$12.68/rollout). On AA Intelligence Index, `xhigh` is 62 (~$3.48/task, 8.8
    min) vs `max` 65 (~$11.56/task, 26.1 min, ~199K output tokens). Top routed rung stays `xhigh`.
  - **Sonnet 5.6** at `max` scores 59 on AA at ~$7.89–$7.96/task (~222K output tokens), whereas
    Opus 5.6 at `medium` scores 59 for ~$1.62/task (~5× cheaper). Top routed rung stays `xhigh`.

## Evidence

### Artificial Analysis Intelligence Index by effort level

| Model | low | medium | high | xhigh | max | $/task (top routed) |
|---|---|---|---|---|---|---|
| **Claude Opus 5.6** | **59** | **59** | **61** | **62** | 65 | $3.48 (`xhigh`) / $11.56 (`max`) |
| **Claude Sonnet 5.6** | **46** | **49** | **54** | **57** | 59 | ~$1.6 (`xhigh`) / $7.96 (`max`) |
| Gemini 4 Neon | 44 | 55 | 60 | 62 | n/a | $6.44 (`xhigh`) |
| Gemini 4 Hydrogen | 27 | 41 | 51 | 54 | n/a | $3.16 (`xhigh`) |
| Claude Opus 5.5 (retired) | 35 | 48 | 52 | 58 | 59 | $10.04 (`max`) |
| Claude Sonnet 5.5 (retired) | 26 | 31 | 41 | 50 | 55 | $10.02 (`max`) |
| GPT-6.2 Astra (upper bound for GPT-6 Astra) | 46 | 57 | 60 | 62 | 62 | $4.00 |
| GPT-6.2 Sol (upper bound for GPT-6.1 Sol) | 41 | 52 | 55 | 56 | 57 | $1.01 |

### Independent task evals & arenas

| Eval | Opus 5.6 | Sonnet 5.6 | Neon | Hydrogen | Opus 5.5 | Sonnet 5.5 | Astra 6.2 | Sol 6.2 |
|---|---|---|---|---|---|---|---|---|
| Terminal-Bench 4.1 | **73.0–73.7** | **67.9–68.7** | 65.2 | 55.1 | 59.1 | 65.2 | 64.6 | 60.1 |
| FrontierCode 2.0 | **57.6** (`xhigh`) | **52.1** | 44.4–46.2 | 39.0 | 46.9–47.3 | 41.9 | 45.4 (6.3: 44.1) | 44.4 |
| HLE-Diamond | **~73–75** | **65.7** | 71.3 | 58.8 | 67.9 | 53.3 | 72.2 | 64.0 |
| Terminal-Bench-Science | **79.3** | **70.5** | 70.0 | 49.5 | 59.0 | 53.3 | 78.1 | 67.6 |
| AA-Omniscience accuracy | **76.2** | **71.6** | 60.5 | 50.5 | 65.5 | 51.5 | 68.6 | 61.6 |
| AA-Omniscience non-halluc. | 69.0 | 65.4 | **85.6** | **91.5** | 49.7 | 56.7 | 40.9 | 44.6 |
| AA-Briefcase (Elo) | 1757 | 1732–1801 | 1697 | 1566 | 1794 | 1810 | 1641 | 1611 |
| CodeRabbit recall (`low`) | **~73%** | **70.3%** | — | — | ~60% (`xhigh`) | 60.8% (`xhigh`) | — | — |
| WebDev Arena | **1853** (#2) | ~1355 (Design) | 1759 | 1701 | 1818 | 1772 | 1763 (6.0) | 1747 (6.1) |
| Agent Arena | 1362–1380 (#4) | 1341–1349 (#5) | 1314 | 1262 | 1348 | 1281 | 1282 (6.0) | 1238 (6.1) |

*(Fable 5.2 still leads Agent Arena at ~1435–1449 and Work Index.)*

### Qualitative reviews & developer sentiment (repeated reports only)

- **Strengths:** Major leap in spatial/visual/UI reasoning (WebDev Arena 1853, BenchCAD 91.4),
  strong bug recall even at `low` effort (CodeRabbit: both 5.6 models at `low` beat 5.5 at
  `xhigh`), and Sonnet 5.6 widely praised as a fast, half-price daily driver.
- **Repeated complaints:**
  - **Over-aggressive safety classifiers / false positives** (Hacker News): benign data-analysis
    workloads (ordinary datasets, genealogical history files, routine security/ML research)
    trigger false-positive blocks and silent fallback to 5.5. Applied as **−1 on `analysis`**,
    reinforcing Gemini 4 Neon's #1 rank there.
  - **Tool-call overhead & occasional over-complication** (HN, Projet Celsius, Evolink): Sonnet
    5.6 invokes ~10% more tools by default; Opus 5.6 can over-engineer simple tasks. Keeps
    `quickFix` anchored on the T0 band (Luna/Haiku).
  - **Persistent "Claude-voice" cadence in prose** (HN): combined with flat/slightly lower
    AA-Briefcase Elo (1757 vs 1794), `writing` scores stay unchanged rather than rising.

## Summary of matrix adjustments

- **`planning`**: Light/Balanced/Deep rise +1 to +2 (keeping Neon and Astra inside the ±4 swap
  band); `planning.max` stays on Fable 5.2.
- **`backendImpl`, `refactor`, `debugging`, `general`**: +1 across Sonnet 5.6 / Opus 5.6 stops
  reflecting the FrontierCode 2.0 and Terminal-Bench 4.1 gains while keeping Neon and Astra
  within the swap band for quota pacing.
- **`frontendImpl`**: Unchanged scores (already ≥5 ahead of non-Claude lanes at every stop,
  reinforced by Opus 5.6's 1853 WebDev Arena score).
- **`quickFix`**: Unchanged scores; Luna keeps Light–Max so the row stays in the T0 cheap band.
- **`review`**: Sonnet 5.6 leads Light (83 vs Sol 82); Opus 5.6 rises to tie Sol at Balanced
  (88) and Deep (92) and rises to 97 at Max, backed by CodeRabbit recall and AA-Omniscience.
- **`adversarialReview`**: Opus 5.6 closes the gap at Quick (80) and Light (87) thanks to strong
  `low`/`medium` performance, and edges up to 94 at Balanced; Deep/Max unchanged.
- **`writing`**: Unchanged scores (AA-Briefcase flat; Claude-voice sentiment).
- **`analysis`**: Gemini 4 Neon stays #1 (85.6% non-hallucination, no safety false positives);
  Opus 5.6 rises to tie Astra one point behind Neon (89/93/96); Sonnet 5.6 rises to 80 at Light.
- **`mathScience`**: GPT-6 Astra stays ranked #1 (CritPt v2 missing for 5.6); Opus 5.6 rises to
  tie Astra from Balanced up (91/95/98, ahead of Neon) and Sonnet 5.6 enters Astra's band at
  Light (81), reflecting the +12–20 pt jumps on HLE-Diamond and Terminal-Bench-Science.
