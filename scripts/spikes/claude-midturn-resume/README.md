# claude-midturn-resume helpers

Support files for `scripts/spikes/claude-midturn-resume.sh` (F4 spike; findings in
`docs/spikes/F4_CLAUDE_RESUME.md`). Run the top-level script, not these.

| File | Role |
|---|---|
| `prompt.txt` | The 3-step, sequential tool prompt (Read a.txt, Write b.txt, Read b.txt). |
| `prompt-parallel.txt` | Two parallel Reads in one assistant message (single-tool-call limit of `defer`). |
| `settings.json` | `PreToolUse` / `PostToolUse` / `Stop` hooks, passed with `--settings`. |
| `pre-tool-use.sh` | `predefer1/2`, `deferall` (Claude's documented `defer` pause), `prekill2`, `rewrite` (resume-side `updatedInput`). |
| `post-tool-use.sh` | Step-boundary halts after the first tool result: block (exit 2 / JSON), `continue:false`, SIGKILL, SIGSTOP, flush-aware variants, hold. |
| `stop.sh` | Logs when the `Stop` hook fires (end of turn only; it never halts anything). |
| `lib.sh` | Shared helpers: claude pid discovery, counters, wait-for-flush. |
| `run-variant.sh` | `halt`, `resume`, `cold`, `step`, `truncate`. Builds "host A" / "host B" config dirs and cwds. |
| `measure.py` | Runs one `claude` process, timestamps each stream-json line, derives latency markers. |
| `analyze.py` | `summary`, `latency` (median / p90), `collect` (compact evidence into `results/`). |
| `results/` | Evidence recorded by the run described in the doc: verbatim stream-json (without `stream_event` deltas), hook logs, transcripts, timing JSON, `summary.md`. |

"Another host" is simulated in a single container: host B gets a fresh `CLAUDE_CONFIG_DIR`
(all of host A's, or only the session transcript), a clean `env -i` environment, and either the
same absolute cwd (restored from a snapshot taken when host A's process died) or a different one.
Nothing but those files crosses over.
