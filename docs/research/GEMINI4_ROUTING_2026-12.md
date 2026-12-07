# Gemini 4 in the Intelligence router (December 2026)

Research behind three changes to `IntelligenceRouter` (`Sources/NucleicCore/IntelligenceRouting.swift`):
the Google lane (Gemini 4 through Antigravity), two new routing purposes (`analysis`, `mathScience`),
and Antigravity quota in usage-based routing. Gathered 2026-12-07.

## Method: how the scores were placed

The matrix's `competence` scores are per-cell judgements, comparable only within a cell. Gemini was
added to an existing matrix whose Claude/GPT scores came from earlier research, so the question for
every cell was "where does Gemini sit relative to the candidates already here?", answered by one
rule applied in every cell:

1. **Independent evidence first.** Artificial Analysis (AA) runs its own evaluations; Arena ranks by
   human preference and is the only source that lists the routed **GPT-6 Astra** and **GPT-6.1 Sol**
   next to Gemini and Claude (AA lists only the newer GPT-6.2 Astra/Sol, which are used only as an
   upper bound for the routed GPT models).
2. **Anchor, don't re-rank.** Gemini is placed against the Claude and GPT candidates already in the
   cell using like-for-like evidence; the existing Claude-vs-GPT relationships are not re-litigated
   here. Rough exchange rates: about 10 Arena points, or 1 to 2 points on a task-specific eval, per
   competence point; one AA Intelligence Index point per competence point only for reasoning rows.
3. **Vendor numbers count half, and only where independent data is silent** (Google's own tables,
   e.g. GraphWalks long context, SEC-bench, Chartography).
4. **Sentiment moves a score at most one point**, and only for a complaint repeated across
   independent reports.
5. **No credit for unverified claims.**

## Claims checked

| Claim | Verdict | Why |
|---|---|---|
| Gemini 4 excels at system architecture | **Not supported** | No benchmark measures Gemini 4 on system design. The architecture benchmarks that exist (SAKE, the file-system-design study) test older models, where Claude/GPT led. Anecdotes conflict: one early-access reviewer praised Argon's upfront planning; a T3 Code review scored its architecture review 3.95/10; Argon placed 18 of 24 on iac-bench. `planning` gives Gemini no architecture credit. |
| Gemini 4 excels at analytical tasks | **Partly supported, narrowly** | Supported for data/document work: Neon leads AutomationBench-AA and all Gemini 4 models hallucinate far less on AA-Omniscience. Not supported for math/science: GPT-6.2 Astra leads all three independent science evals. Hence two separate purposes. |
| Gemini 4 is strong at security work | **Unverified** | Every cyber number found is vendor-reported or covers older models (Vals CyberBench lists Argon, not Neon/Carbon). No `security` purpose was added. |

## Evidence

### Artificial Analysis (independent runs)

Intelligence Index v5.0.x by effort level:

| Model | low | medium | high | xhigh | max | $/task (top level) |
|---|---|---|---|---|---|---|
| Gemini 4 Neon | 44 | 55 | 60 | 62 | n/a | $6.44 |
| Gemini 4 Carbon | 54 | 58 | 60 | n/a | n/a | $7.76 |
| Gemini 4 Hydrogen | 27 | 41 | 51 | 54 | n/a | $3.16 |
| Claude Opus 5.5 | 35 | 48 | 52 | 58 | 59 | $10.04 |
| Claude Sonnet 5.5 | 26 | 31 | 41 | 50 | 55 | $10.02 |
| GPT-6.2 Astra | 46 | 57 | 60 | 62 | 62 | $4.00 |
| GPT-6.2 Sol | 41 | 52 | 55 | 56 | 57 | $1.01 |

Task evals (top level of each model):

| Eval | Neon | Carbon | Hydrogen | Opus 5.5 | Sonnet 5.5 | Astra 6.2 | Sol 6.2 |
|---|---|---|---|---|---|---|---|
| Terminal-Bench 4.1 | 65.2 | 66.2 | 55.1 | 59.1 | 65.2 | 64.6 | 60.1 |
| FrontierCode-AA 2.0 | 44.4 | 40.6 | 39.0 | 46.9 | 41.9 | 45.4 | 44.4 |
| HLE-Diamond | 71.3 | 69.1 | 58.8 | 67.9 | 53.3 | 72.2 | 64.0 |
| Terminal-Bench-Science | 70.0 | 64.8 | 49.5 | 59.0 | 53.3 | 78.1 | 67.6 |
| CritPt v2 (hard) | 60.5 | 69.0 | 66.0 | 68.0 | 59.0 | 71.5 | 62.5 |
| AutomationBench-AA | 79.3 | 77.8 | 76.1 | 69.5 | 71.8 | 77.2 | 71.3 |
| GDP.pdf | 28.0 | 28.4 | 27.6 | 26.2 | 25.8 | 29.8 | 30.0 |
| AA-Briefcase (Elo) | 1697 | 1611 | 1566 | 1794 | 1810 | 1641 | 1611 |
| AA-Omniscience accuracy | 60.5 | 58.3 | 50.5 | 65.5 | 51.5 | 68.6 | 61.6 |
| AA-Omniscience non-hallucination | 85.6 | 88.6 | 91.5 | 49.7 | 56.7 | 40.9 | 44.6 |

### Arena (human preference)

| Board | Ranking (score) |
|---|---|
| Agent Arena | Fable 5.2 1435, Opus 5.5 max 1348, Neon xhigh 1314, Carbon 1305, GPT-6 Astra 1282, Sonnet 5.5 max 1281, Opus 5.5 high 1276, Hydrogen 1262, GPT-6.1 Sol max 1238 |
| Agent coding index | Fable 1483, Opus 1381, Neon 1317 |
| Work index | Fable 1431, Opus 1318, Neon 1310 |
| WebDev | Opus 5.5 1818, Fable 5.2 1818, Sonnet 5.5 xhigh 1772, GPT-6.2 Astra 1771, GPT-6 Astra 1763, Carbon 1759, Neon 1759, GPT-6.2 Sol 1752, GPT-6.1 Sol 1747, Sonnet 5.5 high 1713, Hydrogen 1701 |
| Text (overall) | Carbon 1527, Argon 1520, Neon 1512, Opus 5.5 high 1507 |

### Vendor-reported (half weight, only where the above is silent)

Google's tables (deepmind.google/models/gemini): GraphWalks 256K–1M Carbon 96.2, Neon 95.2, Sol 80.1,
Astra 71.8, Opus 66.8; Chartography Sol 75.1, Neon 73.5, Carbon 72.5, Opus 66.3; Vals Index Neon
70.9, Carbon 70.4, Opus 70.2. Google also says Neon at high costs 32% less per task than Carbon.

### Sentiment (one point at most, repeated complaints only)

- **Neon**: many developers rate it near Opus for coding and cheaper. Repeated complaints:
  hallucinated values across tool calls, and regressions introduced while hunting bugs (−1 on
  agentic implementation, debugging and adversarial review). The Antigravity harness is rated below
  Claude Code (not scored: a harness issue, and Nucleic drives the same harness).
- **Gemini 4 generally**: arithmetic slips (dropped minus signs) on math-heavy work (−1 in
  `mathScience`).
- **Hydrogen**: close to Sonnet 5.5 for less money, behind it for terminal agents (consistent with
  Terminal-Bench, so already in the score); verbose on structured extraction (not scored).
- **Carbon**: "knows more and guesses more" than Argon; slow; trails Opus on agentic coding.

## Resulting placements (summary)

- **Lane policy**: Google is a primary lane (in the swap), not a fallback like Grok. Neon and
  Hydrogen are routed; Carbon is offered but routed nowhere (Neon matches or beats it on most
  independent evals at lower cost per task); Argon is enterprise-only and not offered.
- **Effort**: Hydrogen at `medium` (Quick) and `high` (Light); Neon at `medium` (Balanced), `high`
  (Deep), `xhigh` (Max). No Gemini model has a `max` rung.
- **Cost tiers**: Hydrogen T1 ($1.50/$7.50); Neon T2 ($3/$15, placed with Opus on the conservative
  side); Carbon T2.
- **Rows Gemini leads**: `analysis` (Neon first by a point over Astra). Everywhere else Gemini sits
  inside the band as a near-peer, so it takes routes when it is the account's lane, when it is
  cheaper inside the band, or when another lane's quota is under pressure.
- **Rows that stay as they were on a Claude+OpenAI account**: all of them. The band is measured from
  the first candidate the account can run, so adding Gemini changes no route for an account without
  Antigravity connected.
- **New rows**: `analysis` (Neon > Astra > Opus > Sol) and `mathScience` (Astra > Neon > Opus > Sol).
  In both, Opus at `high` and above scores under Astra: an evidence-backed exception to the
  matrix-wide Opus-over-Astra rule, allowlisted by name in the tests.

## Usage-based routing

Antigravity meters Gemini with **Weekly** and **Five Hour** windows (antigravity.google/docs/models).
`agy usage --json` (agy's own quota subcommand) is parsed by `AntigravityUsage.parse`; the binding
window is chosen like Claude's (exhausted first, otherwise furthest ahead of pace). Nucleic never
calls Google's quota service itself. The schema is unpublished, so the parser is tolerant and needs
pinning against a real capture.

## Sources

- Google: blog.google posts introducing Gemini 4 Neon, Carbon and Hydrogen; deepmind.google/models/gemini;
  antigravity.google/docs/models
- Artificial Analysis: artificialanalysis.ai/leaderboards/models and the model pages for Gemini 4 Neon,
  Carbon, Hydrogen, Claude Opus 5.5, Claude Sonnet 5.5, GPT-6.2 Astra, GPT-6.2 Sol
- Arena: arena.ai/leaderboard (agent indexes), /webdev, /text
- Architecture benchmarks: SAKE (arXiv 2606.29520), file-system design study (arXiv 2608.00280); iac-bench
  (massdriver.cloud, 2026-11)
- Sentiment: Hacker News threads on Gemini 4 Neon (items 50552424, 50554374, 50568130 and replies);
  Hydrogen reviews (DataCamp, WidelAI, Ofox, dreaming.press, BenchLM); Carbon reviews (DEV Community,
  University-365, VentureBeat); Argon early-access review (jgunnink.substack.com)
- Security: Vals.ai CyberBench and the CyberGym aggregators (no independent coverage of Neon/Carbon)
