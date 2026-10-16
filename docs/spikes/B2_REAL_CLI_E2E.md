# B2 real-CLI end-to-end: owner procedure

> **Status: ready to run; nothing measured yet.** This gates turning the step-boundary flags on
> (HYDRANGEA_PLATFORM_PLAN items A4, A5 and B2: "B2 turns the flags on after a real-CLI Darwin
> e2e"). It needs two Macs with a **dev-channel** build and real Claude and Codex credentials, so an
> agent cannot run it. Companions: [OWNER_DOGFOOD_2026-10-12.md](OWNER_DOGFOOD_2026-10-12.md) §6,
> [F4_TWO_MAC_PROCEDURE.md](F4_TWO_MAC_PROCEDURE.md).

**Mac A** is the source, **Mac B** the destination. Both run the same dev build
(`NUCLEIC_CHANNEL=dev swift build --product nucleic-local`), paired on the mesh, with the project
present on both.

## 0. Turn the flags on (both Macs)

Either route; the flag is read once per launch, so restart the app afterwards.

- Settings > Agents > **Developer** > **Step boundaries (experimental)** (dev channel only; beta,
  canary, rc and stable builds do not show it). It writes `nucleic.runtime.stepBoundaries` = `on`.
- Or `defaults write <bundle id> nucleic.runtime.stepBoundaries -string on`, or launch with
  `NUCLEIC_STEP_BOUNDARIES=on`. Env wins over defaults; off-words (`off 0 false no`) disable. Any
  other value, or none, leaves the compiled default (off).

Record `claude --version` and `codex --version` on both Macs. The mechanism was verified against
Claude Code `2.1.293` only (`ClaudeStepBoundary.verifiedCLIVersion`).

## 1. Claude: step events appear (Mac A)

Open a Claude chat in the project and send:

> Read README.md, then list the top-level directory, then read Package.swift, then write a file
> `b2-probe.txt` containing the first line of each. Do one tool call at a time.

Approve the Write when prompted. Then, on Mac A:

```sh
T="$HOME/Library/Application Support/<Nucleic support dir>/sessions/<session id>/transcript.jsonl"
jq -c 'select(tostring | test("stepStarted|stepCompleted"))' "$T" | cut -c1-200
grep -c '"stepStarted"\|"stepCompleted"' "$T"      # expect 2 per tool call (8 for 4 calls)
```

The events are in `transcript.jsonl` only: ConversationExport renders both kinds as empty, and the
UI ignores them. Expect `stepStarted` N when call N's hook fires, `stepCompleted` N when call N+1
starts, and the last `stepCompleted` at turn end. Confirm the calls still approve as usual.

## 2. Claude: move mid-turn (A to B)

1. Send a fresh prompt that runs long enough: *"Read every file under Sources/NucleicCore/Claude
   one at a time, then summarize."*
2. While it is still running, use the sidebar **Transfer…** menu on that chat and pick Mac B.
3. Expected on A: the turn pauses at the **next tool call** (not mid-token), then the chat leaves.
4. Expected on B: the chat arrives and **the same turn continues with no new prompt**. If a
   permission card was pending on A, the same card reappears on B and is not asked twice. Answer
   it; the call runs once.
5. Verify on B: the same `jq` shows `stepStarted` continuing from the step index A stopped at, and
   the transcript has no new user message after the move (the CLI was resumed with no prompt).

### If it does not continue

- Chat note on B: *"The turn paused at step N could not continue here (…). Send a message to carry
  on."* The parenthesis is the `StepResumeError` text. Kinds: `wrongBackend`, `wrongBoundary`,
  `missingPendingCall`, `sessionMismatch`, `promptNotAllowed`, `forkNotAllowed`, `markerMissing`
  (no live `hook_deferred_tool` marker in the shipped transcript; also what a second resume of the
  same checkpoint hits), `rolloutMissing`, `rolloutMismatch`, `boundaryMissing`. A different note,
  *"…Its source stopped answering, so the turn was not continued here"*, means the move was
  activated by hand (`heldForUser`), not a backend refusal. If B has the flag off the backend
  answers `unsupported`, which produces the same chat note.
- CLI stderr **"No deferred tool marker found in the resumed session"** (exit 1): the pre-flight
  should have caught this as `markerMissing`; the raw CLI error means the marker was consumed or
  the transcript did not ship. Check the transcript under `~/.claude/projects/<hash>/` on B.
- Permission flags: the resumed process gets none of the first run's `--settings` hook beyond what
  the adapter re-adds. If the call is denied on B, compare the `claude` argv on both Macs
  (`ps -o args= -p <pid>`).
- Hook reachability: the PreToolUse hook is an http hook, `POST /claude-pre-tool-use` on the run's
  control server. For a container run, check the container can reach the host control server
  (`curl -s -o /dev/null -w '%{http_code}' <hook url from the --settings argv>` from inside).
  No log line is written per hit; the transcript events are the evidence.
- Flag really on? Toggle on, app restarted, and `NUCLEIC_STEP_BOUNDARIES` not set to an off-word in
  the launch environment (env beats the toggle).

## 3. Codex app-server (same shape)

Use a Codex chat (app-server backend) with a prompt that makes several shell or file tool calls.

1. Step events: same `jq` on `transcript.jsonl`. They need the rollout readable by the host process
   (a host run, or a container whose `CODEX_HOME` is mapped); without it no `stepCompleted`
   appears. The rollout lives at `<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-….jsonl`.
2. Move mid-turn via **Transfer…**. Expected: A pauses after a tool call's output is in the
   rollout; the rollout (cut to the checkpoint's `byteLength`) ships and lands under `sessions/` on
   B (`ls -l` it on both); B does `thread/resume` then `turn/start` with **empty input** and the
   turn continues.
3. Failures: `rolloutMissing` (not at `<CODEX_HOME>/<relativePath>` on B), `rolloutMismatch`
   (shorter or different than the checkpoint), `boundaryMissing` (the call's output is not in the
   first `byteLength` bytes). Same chat note as above.

## 4. Unverified

- The `ask` with `updatedInput` path for a **moved worktree** (the resumed hook answers with
  rewritten absolute paths when B's worktree differs from A's) is **unverified against the real
  CLI**: F4 proved `updatedInput` lands a write in a new cwd, not through `ask`. Make a Write or
  Edit the pending call in one run, with different worktree paths on A and B, and report what the
  card showed and where the file landed.
- The exact JSON key spelling of the step events in `transcript.jsonl` (the `jq` above is
  key-agnostic).

## 5. Results template (paste back)

```
Build: <commit>   A: <host>  B: <host>   claude --version: <>   codex --version: <>
Flags on via: toggle / defaults / env   (both Macs restarted: y/n)

Claude step events    calls: <n>   events counted: <n>   approvals normal: y/n
Claude move           paused at call #: <>  continued without prompt: y/n  carried card reappeared: y/n/none pending
                      calls executed once: y/n   time pause->first output on B: <s>
Claude ask+updatedInput (moved worktree)   ran: y/n   card text: <>   file landed in: <path>
Codex step events     calls: <n>   events counted: <n>   rollout readable: y/n
Codex move            paused: y/n  rollout on B at sessions/…: y/n  continued, empty-input turn/start: y/n
Failures              chat note text: <>   StepResumeError kind: <>   raw CLI error: <>
Verdict               flags can default on: y/n   blockers: <>
```
