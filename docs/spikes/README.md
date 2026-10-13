# F4 spike results

Write-ups for the F4 validation spikes in
[HYDRANGEA_PLATFORM_PLAN](../../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md) (extending
AGENT_EVACUATION E0). Scripts live in [scripts/spikes](../../scripts/spikes/README.md).

| Doc | Spike | Status | Outcome |
|---|---|---|---|
| [F4_CLAUDE_RESUME.md](F4_CLAUDE_RESUME.md) | Claude mid-turn resume | done (2026-10-08) | Works via a `PreToolUse` hook returning `permissionDecision: "defer"`, then `claude -p --resume <id>` with no prompt. About 1.1 s resume to first output (indicative). Adapter path for A4/A5. |
| [F4_CODEX_RESUME.md](F4_CODEX_RESUME.md) | Codex mid-turn resume | mechanics verified against a mock model; real-model run pending credentials | Use the app-server protocol, not `codex exec`. The step boundary is the `function_call_output` rollout record; `thread/resume` then `turn/start` with empty input continues the turn. About 0.34 s to next tool call plus model TTFT. Adapter path for A4/A5. |
| [F4_TWO_MAC_PROCEDURE.md](F4_TWO_MAC_PROCEDURE.md) | Two-Mac live transfer, bulk hand-off, LAN RTT/jitter, UNVERIFIED deadlines | procedure written; owner to run | Results go to `F4_TWO_MAC_RESULTS.md` and `results/` once run. |
| [OWNER_DOGFOOD_2026-10-12.md](OWNER_DOGFOOD_2026-10-12.md) | Owner dogfood of the F2-flipped build on octopus, atlas and the iPhone | checklist written; owner to run | Flip confirmation, two-Mac downgrade/upgrade drill, regression pass, gate G3 (old pin), F4 pointers, A4 step-boundary check, one-day log gather. |
| [B2_REAL_CLI_E2E.md](B2_REAL_CLI_E2E.md) | Real-CLI two-Mac mid-turn move (Claude and Codex app-server) with step boundaries on | procedure written; owner to run | Gates turning `stepBoundaries` on by default. Dev build only: `NUCLEIC_STEP_BOUNDARIES` / `nucleic.runtime.stepBoundaries` or the dev-only Settings toggle. |
