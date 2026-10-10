# F4 spike: Claude Code mid-turn resume (`claude --resume`)

Validation spike for `hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md` F4. Claude Code CLI only (Codex is a separate spike). Run on 2026-10-08.

**Question (F4):** does a session paused right after a tool result (a step boundary) continue the *same turn* on another host, via `claude --resume`, without a user prompt? This decides whether Claude gets a CLI-adapter path in A4/A5 or needs a Hydrangea-native agent loop.

## Verdict

**Yes, but only through one mechanism, and not through the hooks the plan assumed.** An adapter path is viable for Claude.

- The **step boundary** that works is a **`PreToolUse` hook returning `permissionDecision: "defer"`** (a documented headless feature of `claude -p`). It pauses the run just before tool call N executes, with tool results 1..N-1 already persisted. The CLI reports `terminal_reason: "tool_deferred"` plus the pending call (`deferred_tool_use`) and writes a `hook_deferred_tool` marker into the session JSONL.
- **`claude -p --resume <session-id>` with no new user message** then re-fires the same hook for the same `tool_use` id, executes it (no new model call first), and the model proceeds to the next tool call and finishes the original task. Verified for 4 no-prompt spellings, on the same host, on a fresh config dir holding only the transcript, and under a different cwd. A 4-hop "one tool call per resume, fresh host every hop" loop completed the task.
- **Everything else fails the "same turn, no prompt" test.** `PostToolUse` blocking only feeds text to the model; `continue:false` halts cleanly but the session is then *not* resumable without a prompt; SIGKILL/SIGSTOP in `PostToolUse` loses the tool result because the CLI persists it only after the `PostToolUse` hooks return; the `Stop` hook only fires at the end of the whole turn.
- Without a `defer` marker, a resume needs a user message ("Continue."); the model then recovers from the transcript, but that is a new user turn with at-least-once tool semantics, not a continuation.

Recommendation for A4/A5 is at the end. Biggest caveats: `defer` exists only at tool-call boundaries, so sudden death is not covered by it; parallel tool calls lose one call on resume; the feature is version-coupled to the CLI.

## Environment

| | |
|---|---|
| CLI | Claude Code `2.1.293` (`/usr/bin/claude`, same CLI the agent images install with `@latest`) |
| Model | `claude-haiku-5-5` (smallest available; per supervisor instruction) |
| Where it ran | The **session container** (Linux 6.18.15-hydrangeaos26.07, 9 visible CPUs / 32 GiB, cgroup limits `max`), **not** a scratch container. The supervisor authorized this because scratch `linux_container`s have the CLI but **no Claude credentials** (no `ANTHROPIC_*`/`CLAUDE_*` env, no `~/.claude`, no `/run/nucleic/proxy.sock`, nothing on `127.0.0.1:9098`; `claude -p` there returns `Not logged in`). |
| Auth | `ANTHROPIC_BASE_URL=http://127.0.0.1:9098` (the ClaudeTokenProxy, which overwrites `Authorization` on every request) plus a **placeholder** `CLAUDE_CODE_OAUTH_TOKEN`: the CLI refuses to send anything with no client-side credential at all, even though the proxy replaces it. No real credential was read, copied or printed. |
| Host isolation | Each "host" is `env -i` + its own `CLAUDE_CONFIG_DIR`. Nothing crosses between hosts except what the procedure copies. |
| 429s | 0 retries across all runs (the backoff code path exists but never fired). One raw `curl` probe of the proxy before the spike did get a real upstream 429. |
| Prior spike script | `hydrangea/.build/spike/resume-spike.sh` does not exist in this checkout; nothing to reuse. |

Latency numbers go through the loopback proxy to the live API from a shared 9-CPU container, so treat them as **indicative**; re-run in a scratch container with real credentials for clean numbers (script is parameterized, see Reproduce).

## Procedure

`scripts/spikes/claude-midturn-resume.sh` (helpers in `scripts/spikes/claude-midturn-resume/`). Prompt (`prompt.txt`): *Read `a.txt`; Write `b.txt` containing a.txt upper-cased; Read `b.txt`; reply `DONE <content>`*, with exactly one tool call per step, `--tools Read,Write`. A control run with no halt makes exactly Read>Write>Read and answers `DONE HYDRANGEA RESUME SPIKE ALPHA`.

Every run: `claude -p … --model claude-haiku-5-5 --output-format stream-json --verbose --include-partial-messages --permission-mode bypassPermissions --tools Read,Write --settings settings.json`, with `PreToolUse`/`PostToolUse`/`Stop` hooks (`F4_HALT_MODE` selects the behaviour).

1. **Halt** at the first step boundary with each mechanism (table below), then snapshot host A's config dir and workdir when the process is gone.
2. **Move to host B**: a fresh config dir with either all of host A's config dir (`full`) or only `projects/<hash>/<session>.jsonl` (`jsonl`), the workdir restored from the snapshot, same absolute cwd or a different one (transcript placed under the new or the old project-hash dir).
3. **Resume with no new user message**, four spellings: `-p --resume <id> ''`, `-p --resume <id>`, `-p --continue`, `-p --resume <id> --input-format stream-json` with empty stdin (also stdin held open). Control: `-p --resume <id> 'Continue.'`.
4. **Positions**: synthetic truncations of the transcript, orphaned `tool_use`, stale marker.
5. **Step loop** (adapter-shaped): defer every call, approve exactly the reported `deferred_tool_use.id`, resume on a fresh transcript-only config dir, repeat.
6. **Latency**: 10 runs each, median and p90 (linear interpolation), timestamps taken per stream-json line by `measure.py`.

Provenance: the `env`, `latency` and `report` phases were run through the script. The `halt`/`resume`/`position`/`step`/`parallel`/`streamjson` runs were executed by invoking the same `run-variant.sh` subcommands one at a time with the exact arguments the script uses (the script's dry-run prints them); the script was not re-run end to end in one go, to stay inside the call budget. A few early halts ran before the flush-aware modes were added to `post-tool-use.sh`; the modes they use are unchanged. Raw outputs: `scripts/spikes/claude-midturn-resume/results/` (verbatim stream-json minus `stream_event` deltas, hook logs, transcripts for key runs, `summary.md` with every run).

## Verdicts per variant

"Same turn continues" = the assistant proceeds to the next tool call and finishes the original task with no new user message.

| # | Halt mechanism (first step boundary) | State left behind | Resume with **no prompt** | Resume **with** `Continue.` |
|---|---|---|---|---|
| a1 | `PostToolUse` exit 2 + stderr | Not a halt. Model got the stderr, replied "I stopped after step 1" itself; turn ended `completed`; `Stop` hook fired | **No**: `Error: No deferred tool marker found in the resumed session…` (rc 1) | Model continues (Write, Read) |
| a2 | `PostToolUse` `{"decision":"block"}` | Same as a1 | **No** (same error) | Model continues |
| a3 | `PostToolUse` `{"continue":false}` | Clean halt: `result` subtype `success`, `terminal_reason: hook_stopped`, `result: ""`. Transcript ends `[assistant tool_use][user tool_result]`. `Stop` did **not** fire | **No**: same error for `''`, no arg, `--continue`; `--input-format stream-json` + empty stdin exits 0 with no output and does nothing | **Yes, with a prompt**: Write then Read, correct final answer |
| b1 | `PostToolUse` SIGKILL claude | Transcript holds **only the user prompt** (tool_use and tool_result not flushed yet); rc -9 | **No** (same error) | Redoes everything (Read, Write, Read) |
| b2 | `PostToolUse` SIGSTOP claude (driver SIGKILLs after snapshot) | Same as b1 | **No** | Same as b1 |
| b3 | Flush-aware: hook waits up to 5 s for the tool_result in the JSONL, then SIGKILL / SIGSTOP / just sleeps | Wait **timed out every time**; transcript ends at `assistant tool_use` with **no tool_result** | **No** | CLI inserts a synthetic error result for the orphan; the model re-runs the Read |
| b4 | `PreToolUse` #2 SIGKILL (before the 2nd call runs) | Transcript ends at `tool_result` 1; the 2nd `tool_use` was not persisted | **No** | Model continues (Write, Read) |
| c | `Stop` hook | Fires once, after the final answer (end of turn), and not at all after `continue:false`. It is not a mid-turn boundary | n/a | n/a |
| **d** | **`PreToolUse` `permissionDecision: "defer"` on the 2nd call** | `result` `terminal_reason: tool_deferred`, `deferred_tool_use` = the pending Write. Transcript ends `[…tool_result 1][assistant tool_use Write][hook_success][hook_deferred_tool marker]`; `b.txt` not written | **YES** (see matrix) | n/a (not needed) |

Variant d resume matrix (all rc 0, all finish with `DONE HYDRANGEA RESUME SPIKE ALPHA`, deferred Write executed with the *same* `tool_use_id` through a re-fired `PreToolUse`, then the model issued Read):

| Resume spelling | Host B | Result |
|---|---|---|
| `-p --resume <id> ''` | same cwd, full config | continues |
| `-p --resume <id>` | same cwd, full config | continues |
| `-p --continue` | same cwd, full config | continues |
| `-p --resume <id> --input-format stream-json`, stdin EOF | same cwd, full config | continues |
| `''` | same cwd, **transcript only** | continues |
| `''` | **different cwd**, transcript under the **new** hash dir, full or transcript-only | continues |
| `''` | **different cwd**, transcript under the **old** hash dir | continues |
| `--continue` | different cwd, transcript under the old hash dir | **fails** (same "No deferred tool marker" error; `--continue` is cwd-scoped) |
| stream-json, stdin EOF, session also *created* with stream-json input | fresh config, transcript only | continues |
| stream-json, stdin **held open**, no message | fresh config, transcript only | continues (process then stays alive after the `result`, as a long-lived backend would) |

## What the `defer` pause actually does (details A4/A5 need)

- **Marker.** At the clean exit the CLI appends an `attachment` of type `hook_deferred_tool` (`toolUseID`, `toolName`, `toolInput`, `permissionMode`) after the pending assistant `tool_use` and the `hook_success` attachment. A resume with no prompt requires that marker near the tail. The marker is consumed: resuming the already-resumed session again fails with the same error (the message says "marker is stale (tool already ran)"), so there is no double execution. Dropping the marker from the transcript makes it unresumable without a prompt.
- **No model call before the replay.** The resumed stream starts with the replayed `tool_result` (about 0.65 s after spawn), then the model's next call. Earlier assistant messages are not re-emitted; only post-resume events come out. The session id is unchanged and the resumed run appends to the same JSONL.
- **Absolute paths are replayed from the transcript.** The deferred `Write` carried `/tmp/f4-run/hostA/work/b.txt`. On a different-cwd host B it wrote to the old host-A path (the model even noted the cwd change). The re-fired `PreToolUse` hook can fix this: returning `permissionDecision: "allow"` with `updatedInput` rewrote the path and the file landed in host B's cwd (verified).
- **Permission mode is not restored on `-p` resume.** `--permission-mode` / `--settings` must be passed again (the spike always did).
- **Stdin held open:** with `--input-format stream-json` and an open stdin, the CLI emits the `tool_deferred` `result` but **does not exit** (killed by the 45 s timeout in the spike). An adapter must treat that `result` event as the pause signal and close stdin or kill the process itself. The marker was already on disk at that point.
- **Parallel tool calls break the "one call per hop" model.** With two parallel `Read`s and both deferred, the run ended `tool_deferred` reporting only the *last* call. On resume only that call executed; the first parallel call was dropped and the model re-issued it (new id), which deferred again. No crash, but that call's execution was lost and re-decided by the model. The docs say `defer` is ignored with parallel calls; this CLI version deferred them anyway.
- **Hook cost:** `PreToolUse` hook durations were 31 ms median, 90 ms max (bash + jq).

## Transcript-position findings

- A resume picks up from the **last persisted entry** in `projects/<cwd-hash>/<session-id>.jsonl`. The JSONL is the only session state that matters: after a run the config dir holds the JSONL plus empty `memory/`, `sessions/`, `backups/`; a transcript-only transplant resumed identically to a full config copy.
- **Persistence lags the hooks.** At the moment `PostToolUse` #1 fires, the JSONL has only the user prompt (the assistant `tool_use` appears within a few seconds). The `tool_result` line is written only **after all `PostToolUse` hooks return**: it was still absent after the hook had been blocking for 5 s (in the SIGKILL, SIGSTOP and hold variants alike; longer waits were not tried). Any hard kill in that window loses the result (and sometimes the `tool_use`). `continue:false` (or letting the hook return) is what gets the result persisted.
- **Transcript cut right after a `tool_result` (no assistant message after it)**, from `continue:false`, from the `PreToolUse` kill, or synthetically (`drop-tool-use`): it is **not** treated as a finished turn and **not** resumable without a prompt (no-prompt resume errors). With a prompt the model continues the task from the tool result (Write, Read) with nothing repeated.
- **Transcript ending at a `tool_use` with no result** (b3, `drop-result`, `drop-marker`): the CLI synthesizes an `is_error` tool_result: *"[Tool call interrupted: the session ended before this call's result was recorded, so its outcome is unknown. Check whether it took effect before relying on it or running it again.]"*. The model then decides what to do: it re-ran an interrupted `Read`, and after an interrupted `Write` it first `Read` the target (not found) and then wrote it. So recovery after a hard kill is **at-least-once and model-driven**, and needs a user-role message to start.
- **Completed turn** (a1/a2): a new prompt starts the next turn; here the model picked the task back up from history, which is a model decision, not a CLI guarantee.
- **Project-hash dir name is irrelevant to `--resume <id>`** (found under the old or the new hash); `--continue` only looks at the current cwd's dir.

## Latency

n=10 per row, seconds from process spawn (monotonic clock, per stream-json line), median / p90. Haiku, tiny transcript (about 9k cached prompt tokens on resume), `--include-partial-messages`, shared 9-CPU container through the loopback proxy.

| Marker | Cold spawn, trivial prompt | `--resume` of the deferred session, warm config dir | `--resume`, fresh host (empty config dir + transcript only) |
|---|---|---|---|
| First stream line (`command_lifecycle`/`system:init`) | 0.450 / 0.599 | 0.431 / 0.558 | 0.401 / 0.580 |
| Replayed deferred tool result emitted | n/a | 0.647 / 0.759 | 0.626 / 0.802 |
| **First assistant output** (first content block) | **1.175 / 1.366** | **1.141 / 1.291** | **1.121 / 1.313** |
| First streamed token | 1.175 / 1.366 | 1.348 / 1.480 | 1.273 / 1.545 |
| **Resume start to next tool call** (start of the `tool_use` block) | n/a | **1.409 / 1.713** | **1.276 / 1.547** |
| Next `tool_use` message complete | n/a | 1.529 / 1.850 | 1.406 / 1.646 |
| Turn result | 1.210 / 1.407 | 2.165 / 2.471 | 2.062 / 2.276 |

So first output after a resume is about 1.1 to 1.4 s, essentially the same as a cold spawn: roughly 0.4 s CLI start, 0.2 s hook plus the replayed tool, 0.5 to 0.7 s for one model round trip. **"ms handoff" cannot mean first Claude output in milliseconds**; with this backend it bounds to about 1.3 s median, 1.7 s p90 for the next tool call, before any transfer time. The 4-hop step loop took 2.0, 4.4, 2.4, 2.4 s per hop (n=1; the 4.4 s hop is a Write plus a slower model call). Not measured: long transcripts (resume cost should grow with history and prompt-cache state), a larger model, a cold prompt cache.

## Surprises

1. Plan assumption "PostToolUse gives the step boundary" is wrong for Claude. The tool result is not on disk during that hook, and the halting forms of that hook either do not halt (block) or produce a session that is not no-prompt resumable (`continue:false`).
2. The actual mechanism is the headless **`defer`** feature, which is exactly shaped for this (and the "single tool call" restriction is real).
3. Every no-prompt resume of a non-deferred session fails with the same "No deferred tool marker…" text, including `--continue` from a cwd that has no session of its own, so the message does not distinguish "no marker" from "no such session".
4. With stdin held open the CLI will not exit after `tool_deferred`.
5. The transcript lags hook time, so SIGKILL/SIGSTOP of the CLI as a pause mechanism is unsafe without flushing, and flushing cannot be forced from a `PostToolUse` hook.
6. The CLI refuses to run without any client-side credential even behind a proxy that injects auth, so scratch containers need a token or the proxy socket wired in.

## Recommendation for A4/A5

An adapter path for Claude is viable and a Hydrangea-native agent loop is **not** needed for the planned case (planned handoff between tool calls). Use **`PreToolUse` `defer` as the A4 step boundary**: the adapter's hook returns `defer` for the next call when a pause is requested, treats the `result` event (`terminal_reason: tool_deferred`, `deferred_tool_use`) as "checkpoint reached" (and closes stdin or kills the process if it runs `--input-format stream-json`), and the A4 checkpoint is the session JSONL (transcript-only is enough) plus a workspace snapshot consistent with that boundary. A5 resumes on another host with `claude -p --resume <id>` and the same hook and permission flags, no prompt, and a `PreToolUse` `updatedInput` rewrite for any absolute paths that differ between hosts. Do **not** use `PostToolUse` or `Stop` for this. Keep a documented fallback for what `defer` cannot cover: sudden death and parallel tool calls leave a transcript with no marker (or a dropped call), where recovery is a resume with a synthetic user message and at-least-once tool semantics decided by the model, so side-effecting tools need idempotence checks; this is a degraded path, not a same-turn continuation. Because `defer` is a CLI feature (third-party sources say it arrived in 2.1.89; measured here on 2.1.293; `-p` only; the marker format is undocumented), pin the CLI version in the agent images and add a contract test that runs `scripts/spikes/claude-midturn-resume.sh` phases `halt,resume,step` against the pinned build.

## Not tested / open items

- Long transcripts and large-model latency; cold prompt cache; transfer time; concurrent resume of one session id on two hosts (split brain); `--fork-session`.
- `defer` with MCP tools, `AskUserQuestion`, plan mode, subagents, Bash tool (only Read/Write were exercised); the marker "tail-scan window" limit named in the error text.
- Whether the real `ClaudeCodeBackend` flags (MCP approval server, `--permission-prompt-tool`, harness env) change any of this; the stream-json stdin shape was matched but not the full flag set.
- Real-credential, scratch-container re-run for clean latency numbers.
- Codex thread resume (separate spike).

## Reproduce

```sh
# inside a scratch linux_container with claude installed
scripts/spikes/claude-midturn-resume.sh                       # all phases, 10 latency reps
F4_PHASES=halt,resume,step scripts/spikes/claude-midturn-resume.sh
F4_DRY=1 scripts/spikes/claude-midturn-resume.sh              # print the plan only
# real credentials instead of the proxy:
CLAUDE_CODE_OAUTH_TOKEN=… ANTHROPIC_BASE_URL=https://api.anthropic.com scripts/spikes/claude-midturn-resume.sh
```

With no usable credentials the `env` phase stops with exit 3 and "NOT RUN: credentials missing". The owner needs to provide, for scratch containers: either the token-proxy socket and `ANTHROPIC_BASE_URL=http://127.0.0.1:9098` bridge that agent containers get, or a `CLAUDE_CODE_OAUTH_TOKEN`/`ANTHROPIC_API_KEY`.
