# F4 spike: Codex mid-turn resume

Part of F4 in `hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md`: *does a Codex session halted right after a tool
result continue the same turn on another host, with no new user prompt?* The answer decides whether Codex
gets a CLI-adapter path in A4/A5 (step boundaries from item events, native resume) or needs a
Hydrangea-native agent loop. Reproduction: `scripts/spikes/codex-midturn-resume.sh` (helpers in
`scripts/spikes/codex-midturn-resume/`).

## 0. Read this first: what was and was not run

**Status: mechanics run against a scripted model server; real-model run NOT run (credentials missing).**

* The scratch containers have `codex` 0.161.0 but **no credentials**: `codex login status` says
  `Not logged in`, there is no `~/.codex/auth.json`, and no `OPENAI_API_KEY`/`CODEX_*` variable is set. Nucleic's
  login (`CodexCredentialBroker` → host `~/.codex/auth.json`, mirrored into agent containers by `CodexAuthFile`)
  lives on the owner's Mac and is not mounted into scratch containers. Per the brief I did not look for
  credentials any other way.
* So every number and verdict below was produced against `mock_responses_server.py`, a local stand-in for the
  OpenAI Responses API that replays a fixed three-tool script (it is not a model). That is sufficient for the
  **client-side mechanics**: what Codex persists, what it refuses, and exactly which model request it sends after
  a resume. It is **not** evidence about how a real model reacts to that request. Section 8 lists what the owner
  must supply to close that gap (`SPIKE_MODE=real`).
* The OpenAI endpoints are reachable from the containers (HTTP 401/405 from `api.openai.com` and
  `chatgpt.com/backend-api/codex/responses`), so the only missing input is a login.

## 1. Verdict

| Question | Verdict (mechanics, mock model) |
|---|---|
| App-server: halt at a durable step boundary, move to another host, `thread/resume` + `turn/start{input: []}` | **Continues the task with no user message.** First post-resume model request has the same input as an uninterrupted loop's next request (identical modulo ids and the tool-output text itself, §5.2). The two remaining tool calls and the final message follow. Holds for same cwd, different cwd (Codex appends a context message), rollouts-only, and a repaired sqlite. |
| `codex exec resume <id>` with no prompt | **Impossible**: CLI exits 1 (`No prompt provided via stdin.`) and sends no request, for no argument, `""`, `-`, and `--last`. A prompt is required, so exec resume always adds a new user message. |
| Halting on the stdout/JSON-RPC `item.completed` event | **Not a durable boundary.** The tool result is not in the rollout yet (0/20 halts had it). Resuming then synthesizes `aborted` for the call and, for a write, the side effect already happened. |
| Graceful `turn/interrupt` as the pause | Works, but Codex injects a `<turn_aborted>` user-role message telling the model *"The user interrupted the previous turn on purpose"*. Not a clean continuation. |
| A killed/truncated rollout (no assistant message after the result) | Resumes cleanly; **not** treated as complete. |

**Recommendation (one paragraph, repeated in §9):** Codex does **not** need a Hydrangea-native loop on this
evidence. Use the **app-server** path for A4/A5 (not `codex exec`): the step boundary is the `function_call_output`
record becoming durable in the rollout JSONL (the `item/completed` notification for a tool item is only an early
hint that precedes it), ship the rollout file (and either no sqlite state or a path-rewritten one) to the new host,
then `thread/resume` and `turn/start` with `input: []`. This still needs one real-model run to confirm the model
carries on rather than, say, stopping to ask; the script has a real mode for it, but that mode is untested.

## 2. Environment

| | |
|---|---|
| CLI | `codex-cli 0.161.0` (both containers). **Nucleic's decoders were validated against 0.141.0** (see `CodexExecBackend` header); the resume semantics here must be re-checked on the version Nucleic ships. |
| Containers | Two scratch Linux containers (`ghcr.io/blakeslee-research/hydrangeaos-agent:26.07`), kernel `6.18.15-hydrangeaos26.07`, **aarch64, 5 vCPU, 4058 MB RAM** each (the VM does not expose a CPU model). Host A `192.168.64.7`, host B `192.168.64.11`, same L2 network. |
| Host A | creates and halts the sessions; serves the hand-off tarball over HTTP :8123 |
| Host B | fetches the tarball, restores it, resumes; also runs every latency series |
| Shared cwd | `/root/f4-spike/work` (identical absolute path on both hosts); "different cwd" is `/root/f4-spike/other/work-b` |
| Model | `mock-model` via a custom `responses` provider (`config.toml`), `approval_policy=never`, `sandbox_mode=danger-full-access` (the container is the isolation boundary, as for Nucleic's own control containers) |
| Tool the model sees | `exec_command` (Codex 0.161.0's shell tool), event type `command_execution` |

Other things found while setting up, useful to anyone reproducing:

* `codex exec` waits on stdin unless it is closed (`Reading additional input from stdin...`); every driver here
  uses `/dev/null`. Nucleic's `CodexExecBackend` already closes stdin for the same reason.
* `CODEX_HOME` under `/tmp` prints `could not create PATH aliases`; harmless but avoid it.
* A shell quirk of this container image: `$!` is empty after `cmd &`, so the script tracks the mock server through
  a pidfile the server writes itself.

## 3. How Nucleic drives Codex today

| | `CodexAppServerBackend` | `CodexExecBackend` |
|---|---|---|
| Process | `codex app-server` (JSON-RPC 2.0 over stdio) | `codex exec --json` / `codex exec resume <id>` |
| Used for | interactive approvals | unattended (`ApprovalPolicy.fixed`) runs |
| Thread/session id | `thread/start` or `thread/resume` response, `thread.id`; `thread.path` is the native rollout path (`nativeTranscriptPath`) | first stdout line `thread.started.thread_id` |
| Resume | `thread/resume {threadId, cwd, sandbox, approvalPolicy, model…}` then `turn/start` | `codex exec -C <cwd> resume <id> --json <prompt>` |
| No-prompt resume today | **skipped**: "re-attach-only resume with no prompt" finishes the run without `turn/start` (`CodexAppServerBackend.swift`, step 5) | prompt always passed |
| Interrupt | `turn/interrupt`, hard-kill escalation | SIGINT then group SIGKILL |

The spike drives both surfaces: `appserver_driver.py` mirrors the app-server handshake
(`initialize` → `initialized` → `thread/start|resume` → `turn/start`), and `measure.py` runs `codex exec --json`.
Both read and write the same rollout files (a thread created by app-server was resumed by `exec`, §5.1).

## 4. Procedure

All of it is `scripts/spikes/codex-midturn-resume.sh` (run in a scratch container; nothing touches the repo or a
real `~/.codex`; every `CODEX_HOME` is under `$SPIKE_ROOT`).

1. **Host A, `source`.** Start the mock server; create sessions with a prompt that forces three sequential tool
   calls (`prompt.txt`: read `a.txt`; write upper-cased copy to `b.txt`; read `b.txt` back; reply `DONE: …`).
   Halt each at a chosen boundary:
   * `dur1` / `dur3`: app-server, **SIGKILL the moment the Nth `function_call_output` is a complete line in the
     rollout** (tail of the file, polled every 0.5 ms). `dur1` = after tool 1 (two calls still to go), `dur3` =
     after all three tools (only the final message missing).
   * `ev1` / `ev2`: app-server, SIGKILL **on the `item/completed` notification** of tool 1 / tool 2.
   * `int1`: durable boundary, but halted with `turn/interrupt` (graceful).
   * `exdur1`, `exev1`: the same two boundaries for `codex exec --json`.
   * `trunc`, `torn`: a *completed* run whose rollout is then cut right after the first `function_call_output`
     (`torn` also leaves half a JSON line).
   * `rel1*`: as `dur1` but with relative paths (`dir=.`) so tool calls reveal their cwd.
   * 40 more paused threads for the latency series. Then pack `CODEX_HOME` (minus credentials) and the working
     tree into a hand-off tarball.
2. **Host B, `dest`.** For every variant: wipe, extract the hand-off fresh, resume, and classify the *first model
   request* the mock sees (its history tail, what Codex appended after the last tool result). Variants: same
   cwd / different cwd / different `CODEX_HOME` path; full state vs rollout files only (no sqlite); sqlite with its
   absolute path rewritten; resume only (no turn); resume with `input: []` / with `"continue"`; `exec resume` with
   no prompt, `""`, `-`, `--last`, and with a prompt.
3. **`equiv`.** Is the first post-resume request the *same model input* an uninterrupted loop sends after its
   first tool result? Compared body-to-body.
4. **`latency`.** 10 cold spawns and 10 resumes per metric; run twice (two independent series, plus pooled).

```
# one container, both "hosts" simulated:        two containers (what produced this report):
SPIKE_RUNS=10 codex-midturn-resume.sh all       A: codex-midturn-resume.sh source && codex-midturn-resume.sh serve
                                                B: codex-midturn-resume.sh dest --fetch http://<A>:8123
                                                B: codex-midturn-resume.sh equiv; codex-midturn-resume.sh latency
```

Evidence files land in `$SPIKE_ROOT/out/`: `halt-*.{json,events}` (host A), `v-<variant>.events` (raw JSON-RPC or
JSONL stream with arrival times), `v-<variant>.json` (classified result), `equiv.json`, `lat-*.json`, `REPORT.md`.

## 5. Results

### 5.1 Verdict per variant (host B, two-container run)

`first request after resume` is what the mock server received; `n_input` is the number of history items.
"appended" is whatever follows the last tool result in that request.

| Variant | Verdict | First request | Evidence / notes |
|---|---|---|---|
| **AS-dur1-same-cwd-full** (main case) | **Continues, no user message** | n_input=5, tail `user, function_call, function_call_output`, appended: nothing | 3 requests total, 2 more tool calls, `DONE: step-count=3`. `turn/start` accepted `input: []`. |
| AS-dur3-same-cwd-full | Continues, no user message | n_input=9, tail = 3rd `function_call_output` | Next output is the final assistant message directly. |
| AS-dur1-resume-only-no-turn | `thread/resume` alone does nothing | no request sent | No auto-start: a client must call `turn/start`. |
| AS-dur1-same-cwd-rollouts-only | Continues, no user message | identical to main | sqlite not needed. |
| AS-dur1-with-text-prompt | Continues, **+ user message** | appended: `user: continue` | Control: what Nucleic does today when it has text. |
| AS-ev1-orphan-call | Continues, no user message | appended: none, but the orphaned call got a synthetic `function_call_output` = `"aborted"` | Rollout had the call, no output (event-boundary halt). |
| AS-ev2-orphan-call-sideeffect | Continues, no user message | same, `"aborted"` for the **write** | `b.txt` already existed when the process died; the model is told the call was aborted. |
| AS-int1-graceful-interrupt | Continues after injected marker | appended: `user: <turn_aborted> The user interrupted the previous turn on purpose. Any running unified exec processes may still be running in the background. If any tools/commands were aborted, they may have partially executed. </turn_aborted>` | Codex writes `turn_aborted` into the rollout and replays it as a user-role message. |
| AS-rel1-different-cwd-full / -rollouts | Continues, no *user* message | appended: `user: <environment_context>… <cwd>/root/f4-spike/other/work-b</cwd>…` | New tool calls **ran in the new cwd** (`CWD=/root/f4-spike/other/work-b`; control: `…/work`). The old `<environment_context>` stays in history, so the model sees both. |
| AS-dur1-different-home-rollouts-only | Continues, no user message | appended: `developer: <skills_instructions>… skill roots…` | Skill roots live under `CODEX_HOME`; a new home re-injects them. |
| AS-dur1-different-home-sqlite-path-rewritten | same as above | same | `UPDATE threads SET rollout_path = REPLACE(…)` is enough. |
| **AS-dur1-different-home-path** (full sqlite, original home absent) | **FAILS** | no request | `thread/resume` → `{"code":-32600,"message":"no rollout found for thread id …"}`. `state_5.sqlite` `threads.rollout_path` is an absolute path under the *source* home. |
| AS-trunc-after-result (sqlite shipped) | Continues, no user message | n_input=5, same as main | sqlite's turn projection still says `completed` (stale), yet the resume input is identical. |
| AS-trunc-after-result-rollouts-only | Continues, no user message | same | last turn reported `interrupted`. |
| AS-torn-last-line (+ rollouts-only) | Continues, no user message | same | A half-written final JSON line is tolerated (no error surfaced). |
| EX-dur1-no-prompt | **Refused** | no request | exit 1: `Reading prompt from stdin...` / `No prompt provided via stdin.` |
| EX-dur1-last (`--last --all`) | **Refused** | no request | same message |
| EX-dur1-prompt-continue | Continues, **+ user message** | appended: `user: continue` | Same history, plus a new turn with a user message. |
| EX-ev1-prompt-continue | Continues, + user message | appended `continue`; orphan got `"aborted"` | |
| EX-asthread-dur1-prompt | Continues, + user message | | An **app-server-created** thread resumed by `codex exec resume`: surfaces interoperate. |
| EX-rel1-different-cwd-prompt | Continues, + user message | n_input=7 | `-C` cwd honoured; env-context appended plus the prompt. |

(`""` and `-` for exec were also refused in exploratory runs against the same threads; the script's matrix keeps
the no-argument and `--last` cases.)

**Verbatim: the main variant** (JSON-RPC lines, thread objects elided; times are ms from process spawn, from one
representative run; the script overwrites `v-*.events` on every run, so timings in a rerun differ):

```
send {"id":1,"method":"initialize","params":{"clientInfo":{"name":"f4-spike","title":null,"version":"0"},"capabilities":null}}
send {"method":"initialized"}
send {"id":2,"method":"thread/resume","params":{"approvalPolicy":"never","sandbox":"danger-full-access","model":"mock-model","threadId":"01a11dc6-5adf-7b42-be22-7ed16e3e3521","cwd":"/root/f4-spike/work"}}
recv {"id":2,"result":{"thread":{"id":"01a11dc6-…","status":{"type":"idle"},"historyMode":"paginated","path":"…/sessions/2026/10/08/rollout-2026-10-08T23-08-21-01a11dc6-….jsonl", …},"model":"mock-model","approvalPolicy":"never", …}}
      (no turn/started, no model request for the next ~1 s: resume alone does not start anything)
send {"id":3,"method":"turn/start","params":{"threadId":"01a11dc6-…","input":[],"model":"mock-model"}}
1329.6 warning
1336.4 turn/started        inProgress          <- a NEW turn id; the old one stays "interrupted"
1477.1 item/started        commandExecution    <- tool call 2, no userMessage item first
1478.6 item/completed      commandExecution
1673.6 item/started        commandExecution    <- tool call 3
1796.2 item/completed      commandExecution
1816.7 item/started        agentMessage
1818.9 item/completed      agentMessage        "DONE: step-count=3"
1828.2 turn/completed      completed
```

Compare the `AS-dur1-with-text-prompt` variant, whose stream additionally opens with
`item/started userMessage` / `item/completed userMessage`. Raw streams for every variant are in `v-*.events`.

**Verbatim: model requests the mock received after resume** (main variant; `types` are the history tail):

```
seq1 n_input=5 tail=[message:user, function_call:exec_command, function_call_output]  appended=[]  -> call step 2
seq2 n_input=7 tail=[function_call_output, function_call:exec_command, function_call_output]       -> call step 3
seq3 n_input=9 tail=[function_call_output, function_call:exec_command, function_call_output]       -> final text
```

**Verbatim: `codex exec --json` halted on `item.completed` (host A, arrival ms)**; nothing durable yet:

```
 109.9 thread.started
 117.6 item.completed  error   item_0      (model-metadata warning)
 144.5 turn.started
 264.3 item.started    command_execution item_1 in_progress
 266.1 item.completed  command_execution item_1 completed    <- SIGKILL here
rollout tail: …response_item:function_call, token_usage_record, event_msg:item_completed   (no function_call_output)
```

and `exec resume` with no prompt:

```
exit_code 1, 0 events, stderr: "Reading prompt from stdin..." / "No prompt provided via stdin."
```

### 5.2 Is the resumed request the same model input as an uninterrupted loop?

`equiv.json`: request 2 of an uninterrupted run vs request 1 after the resume, both with `n_input = 5`.

```
input_equal_modulo_ids                       false   (only item 4: the tool output TEXT, "Chunk ID"/"Wall time" differ)
input_equal_modulo_ids_and_tool_output_text  true
other top-level request keys that differ     client_metadata (turn/installation ids), prompt_cache_key (thread id)
```

The two differ only where two *executions* of the same command naturally differ (the resumed request replays the
output recorded by the original execution on host A). Instructions, tools, environment context, the user prompt,
the call and every other field are identical.

### 5.3 What counts as a step boundary (this is the important adapter finding)

| Halt trigger | Tool result in rollout at halt | Resume behaviour |
|---|---|---|
| stdout `item.completed` (exec) / `item/completed` (app-server) for the tool item | **0 of 20** halts (10 after tool 1, 10 after tool 2) | The call is an orphan; Codex fabricates `function_call_output = "aborted"`. After tool 2 the **side effect had already happened** (`b.txt` present in 10/10) and the model is told the call was aborted: a re-execution hazard for non-idempotent tools. |
| `function_call_output` is a complete rollout line | **20 of 20** | The history ends in the real result; resume is clean. |

So `item.completed` is emitted *before* the result is recorded. A Hydrangea adapter must treat the step as
committed only when the rollout shows the `function_call_output` (it already tracks `nativeTranscriptPath`), and
should hold the "ready to move" signal until then. Not verified: whether Codex `fsync`s the rollout; a SIGKILL
(process death) preserves page-cache writes, but a power loss/kernel panic might not. For sudden *host* death the
shard snapshot, not the live file, is what survives anyway.

## 6. Latency

Definitions. Times are ms from just before `codex` is spawned. "Resume" starts at process spawn, so it includes
process start, `initialize`, `thread/resume` and (for app-server) `turn/start`. App-server "first assistant token"
is the first `item/agentMessage/delta`; `codex exec --json` emits **no deltas**, only the completed message, so its
column is the whole-message time. Host B, 5 vCPU/4 GB aarch64, idle apart from the harness, mock model with ~0 ms
latency and ~1 ms tool time, so **these are Codex-attributable lower bounds**: a real run adds network RTT to the
model and its time-to-first-token on top. 10 samples per series; median and **p90 = nearest rank (9th of 10; 18th
of 20)**. One warm-up cold start is discarded. Two independent series (run 1, run 2) and the pooled 20:

| Metric | run 1 med / p90 | run 2 med / p90 | pooled (n=20) med / p90 | pooled min–max |
|---|---|---|---|---|
| app-server cold: spawn → `initialize` response | 59.0 / 73.1 | 64.3 / 104.8 | 62.9 / 82.5 | 45.8–255.4 |
| app-server cold: spawn → `thread/start` response | 101.3 / 108.6 | 108.8 / 138.6 | 104.4 / 118.1 | 82.0–348.0 |
| **app-server cold: spawn → first assistant token (trivial prompt)** | 148.2 / 167.1 | 161.2 / 204.5 | **155.9 / 198.0** | 133.0–540.9 |
| exec cold: spawn → `thread.started` | 116.5 / 126.9 | 113.9 / 200.7 | 116.1 / 199.3 | 94.6–249.0 |
| exec cold: spawn → assistant message (no deltas) | 175.4 / 188.6 | 202.1 / 242.9 | 179.8 / 234.5 | 138.0–304.0 |
| app-server resume (paused after tool 1): spawn → `initialize` | 68.0 / 81.7 | 59.0 / 63.3 | 62.1 / 73.0 | 50.8–89.0 |
| app-server resume: spawn → `thread/resume` response | 139.3 / 163.5 | 117.5 / 129.9 | 125.2 / 148.0 | 95.8–196.0 |
| **app-server resume (after tool 1): spawn → next tool call started** | 367.6 / 397.2 | 320.2 / 348.9 | **341.0 / 393.7** | 229.2–463.6 |
| app-server resume (after tool 1): spawn → first assistant token (task end) | 563.6 / 757.3 | 642.5 / 849.0 | 598.2 / 811.3 | 379.2–1558.4 |
| **app-server resume (paused after tool 3): spawn → first assistant token** | 179.6 / 230.3 | 273.4 / 577.0 | **188.7 / 554.1** | 144.6–1712.8 |
| exec resume (after tool 1, prompt required): spawn → next tool call started | 359.6 / 613.4 | 492.7 / 1074.1 | 402.1 / 980.8 | 246.4–1110.6 |
| exec resume (after tool 1): spawn → assistant message | 631.8 / 1125.2 | 634.5 / 1327.0 | 634.5 / 1206.9 | 397.0–1334.5 |
| exec resume (after tool 3): spawn → assistant message | 309.8 / 478.9 | 362.9 / 671.9 | 326.2 / 636.9 | 145.8–687.6 |

Reading the table:

* Cold spawn to first token is ~155 ms (median) for app-server; resuming the paused thread to its first output is
  ~190 ms when only the final message remains and ~340 ms to the next tool call. Of that, ~125 ms is process
  start + `initialize` + `thread/resume`; the remaining ~215 ms between `thread/resume` and the first tool item is
  Codex building the turn (`turn/start`, context assembly, tool spawn) with the mock answering in ~2 ms. A
  persistent app-server process per host would remove the ~125 ms and the turn-build cost would remain.
* **"ms handoff" for first output is therefore bounded below at ~0.2–0.35 s of Codex time plus the real model's
  TTFT** (not measured); it is not millisecond-scale, but it is far from a native-loop rewrite.
* The exec-resume series is markedly noisier (min 246 ms to max 1110 ms for the same operation; p90 roughly 2.5×
  the median) and slower than app-server. The cause was **not investigated**; one untested hypothesis is that
  `exec resume <id>` does extra thread discovery over a home holding ~60 threads. Treat exec numbers as indicative
  only. The app-server p90s are tighter but have occasional outliers (1.5–1.7 s) in run 2. The resume series have
  no warm-up discard (each thread can be resumed once), so the first resume in a freshly extracted home carries any
  one-off sqlite/open cost.
* Hand-off size: one paused thread's rollout is **~34 KB** (mostly the developer instructions and environment
  context Codex records per thread). The whole `CODEX_HOME` tarball was 5.5 MB for ~60 threads, dominated by
  `.tmp/` plugin clones (7.8 MB raw) and sqlite WAL files, none of which a resume needs; the rollouts alone were
  2.2 MB raw for 59 files.

## 7. Persisted-position findings (item 6)

What Codex writes for a thread (`$CODEX_HOME`):

* `sessions/YYYY/MM/DD/rollout-<ts>-<thread-uuid>.jsonl`: append-only, one JSON record per line (`session_meta`,
  `event_msg:*`, `response_item:message|function_call|function_call_output`, `turn_context`, `world_state`,
  `token_usage_record`). This is **the** conversation record. For the killed main thread it ends
  `…response_item:function_call, token_usage_record, event_msg:item_completed, response_item:function_call_output`.
* `state_5.sqlite` (`threads`: `rollout_path` **absolute**, `cwd`, `model`, `source`, …) and
  `thread_history_1.sqlite` (`thread_turns` with `status`, `rollout_byte_offset`, …; `thread_items`): indexes and
  a projection of the rollout, rebuildable from it. Other sqlite files (logs, goals, memories, queue) and
  `skills/`, `shell_snapshots/`, `thread-writer-locks/` are not needed to resume.

Which position a resume picks up from:

* Codex rebuilds the model-visible history by replaying the `response_item` records in order and continues
  *after the last one*. No checkpoint pointer is involved: the `event_msg`/`turn_context` records and the sqlite
  projection do not move the position.
* A rollout whose last record is a `function_call_output` (no following assistant message) resumes cleanly and is
  **not treated as complete**: `thread/resume` reports the last turn as `interrupted` (sqlite holds it as
  `inProgress`), and `turn/start{input: []}` continues from exactly that result. The same holds for a rollout cut
  by hand after the first result with the sqlite projection still saying `completed` (stale), and for a rollout
  ending in half a JSON line (the partial record is skipped).
* A rollout ending in a `function_call` with no output gets a synthetic `function_call_output` of `"aborted"` at
  load time (not written back to the file).
* A rollout ending with a graceful interrupt contains `event_msg:turn_aborted` and replays it as a user-role
  `<turn_aborted>` message (§5.1).
* Resume always opens a **new turn** (`turn/started`, new turn id). The interrupted turn is not reopened. At the
  model-request level this is invisible (§5.2); at the protocol level a Hydrangea transcript will show a turn
  boundary at the move.

## 8. What this does not show (and what the owner must provide)

1. **Real model behaviour is unverified.** The mock proceeds to the next scripted call whenever the history has
   N tool outputs. A real model sees the identical input (§5.2) that the original loop would have sent next, so
   continuing is the expected behaviour, but "expected" is an inference. In particular: (a) how it treats a
   synthetic `"aborted"` result (it may retry a write); (b) how it treats the extra `<turn_aborted>` /
   `<environment_context>` messages; (c) whether a model ever stops and asks when the last item is a tool result.
2. **To run it for real** the owner supplies **one** of: `SPIKE_AUTH_JSON=<path to a ChatGPT-plan
   ~/.codex/auth.json>` (what Nucleic's login produces; the script copies it into each host's own
   `CODEX_HOME`; note the refresh token rotates on use, so use a throwaway login or expect the original to need
   re-login) **or** `OPENAI_API_KEY`. Then, in two scratch containers that can reach OpenAI:
   `SPIKE_MODE=real SPIKE_AUTH_JSON=… codex-midturn-resume.sh source` / `serve`, and `dest --fetch` / `latency` on
   the second. Real mode reuses the same drivers; the verdict falls back to event-stream evidence and does **not**
   have the request log, so check the rollout for an added user-role message after the resume point and read the
   raw `v-*.events`.
   `SPIKE_MODEL` pins the model (default: the CLI default). **That path is untested** (no credentials); expect to
   fix small things.
3. Version: 0.161.0 here vs 0.141.0 validated in Nucleic. `thread/resume` / `turn/start{input:[]}` / the sqlite
   `rollout_path` behaviour should be pinned by a regression test on the shipped CLI version.
4. Not exercised: the `PreToolUse` edit gate (`CodexToolGate`), approvals, MCP servers, background processes
   (`<turn_aborted>` itself warns that unified-exec processes may keep running; on another host they are simply
   gone), compaction, very large histories, and `fsync` durability (§5.3).
5. SIGSTOP was not used: freezing a process is not a host move; SIGKILL is the faithful model of host death.
6. The two "hosts" are two containers on one machine with copied files; there is no WAN, clock skew or real disk
   loss. They do have separate filesystems, separate processes and no shared `CODEX_HOME`.

## 9. Recommendation for A4/A5

**Codex: adapter path viable; no native loop needed on the mechanics evidence.** Use the **app-server** protocol
(already what Nucleic uses for interactive Codex), not `codex exec`: `exec resume` cannot continue without a new
user message, whereas app-server accepts `turn/start{input: []}`. The **step-boundary event** is not the
`item/completed` notification alone: it is the `function_call_output` record landing in the rollout JSONL (observed
via the tailed `nativeTranscriptPath`); treat `item/completed` for `commandExecution` / `fileChange` / `mcpToolCall`
as the early hint and the rollout record as the commit. Pause by killing the process at that boundary (not by
`turn/interrupt`, which injects a "user interrupted" message), ship the rollout file(s) (plus, optionally, a
sqlite whose `threads.rollout_path` is rewritten to the new `CODEX_HOME`; shipping the sqlite unrewritten into a
different home path fails with `no rollout found`), then `thread/resume` (with the destination `cwd`) and
`turn/start{input: []}`. Expect Codex to append a `<environment_context>` when the cwd changes and a skills
developer message when `CODEX_HOME` changes, and a new turn id at the move. Fallbacks needed only for the unhappy
paths: a crash between `item/completed` and the durable result (resume sees `"aborted"`; Hydrangea should not
auto-resume a *write* tool in that window, or should re-verify the effect), and a backstop that, if the real-model
run shows the model stalling on an empty continuation, sends a fixed one-line continue prompt (a new user
message, as `exec` would). The remaining risk is the real-model run (§8.1) and the 0.141→0.161 version gap.
