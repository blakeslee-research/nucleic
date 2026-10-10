#!/usr/bin/env bash
# F4 validation spike (Hydrangea platform plan): does a Claude Code CLI session paused at a step
# boundary continue the SAME turn on another host with no new user prompt (`claude --resume`)?
# Findings: docs/spikes/F4_CLAUDE_RESUME.md. Helpers: scripts/spikes/claude-midturn-resume/.
#
# Run it inside a scratch Linux container (it mounts the repo at the same path):
#     scripts/spikes/claude-midturn-resume.sh                  # every phase, 10 latency reps
#     F4_PHASES=env,latency F4_REPS=3 scripts/spikes/claude-midturn-resume.sh
#     F4_DRY=1 scripts/spikes/claude-midturn-resume.sh         # print the plan, run nothing
#
# Phases (comma list in F4_PHASES; default all, in this order):
#   env       CLI version, CPU/memory, credentials check. Stops the whole run, exit 3, if there are
#             no working credentials ("not run: credentials missing").
#   halt      run the 3-tool-call prompt and halt it at the first step boundary with each mechanism
#   resume    resume the halted sessions with NO new user message (4 spellings x 3 hosts x 2 transplants)
#   position  what transcript position a resume picks up from (truncations, orphans, stale marker)
#   step      adapter-style loop: one tool call per `--resume` hop, a fresh config dir every hop
#   parallel  the single-tool-call limit of `defer`
#   streamjson  the same defer + resume driven the way ClaudeCodeBackend drives the CLI
#             (`-p --input-format stream-json`, stdin closed and stdin held open)
#   latency   cold spawn / resume / fresh-host resume, F4_REPS runs each, median + p90
#   report    summary tables -> $F4_ROOT/summary.md and compact evidence -> $F4_RESULTS_DIR
#
# Environment:
#   F4_ROOT         scratch dir                     (default /tmp/f4-run)
#   F4_REPS         latency repetitions             (default 10)
#   F4_MODEL        model                           (default claude-haiku-5-5)
#   F4_RESULTS_DIR  evidence output                 (default <this dir>/claude-midturn-resume/results)
#   Credentials: either a token proxy (ANTHROPIC_BASE_URL, default http://127.0.0.1:9098, which
#   overwrites the Authorization header; the CLI is given a placeholder token) or your own
#   CLAUDE_CODE_OAUTH_TOKEN / ANTHROPIC_API_KEY, which is passed to the CLI instead.
#   A 429 from the proxy/upstream is retried with exponential backoff (F4_RETRY_429, default 5);
#   per-run retry counts are in <run>/<phase>.retries and summed in the report.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
H="$HERE/claude-midturn-resume"
export F4_ROOT="${F4_ROOT:-/tmp/f4-run}"
REPS="${F4_REPS:-10}"
RESULTS="${F4_RESULTS_DIR:-$H/results}"
PHASES="${F4_PHASES:-env,halt,resume,position,step,parallel,streamjson,latency,report}"
RV="$H/run-variant.sh"
DRY="${F4_DRY:-}"

run() { if [ -n "$DRY" ]; then printf '+ %s\n' "$*"; else "$@"; fi; }
want() { case ",$PHASES," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
hdr() { printf '\n=== %s ===\n' "$*"; }

command -v claude >/dev/null || { echo "claude CLI not installed" >&2; exit 2; }
for t in jq python3; do command -v "$t" >/dev/null || { echo "$t missing" >&2; exit 2; }; done
mkdir -p "$F4_ROOT"

# ---------------------------------------------------------------- env
if want env; then
  hdr env
  {
    echo "date:        $(date -u +%FT%TZ)"
    echo "claude:      $(claude --version 2>&1)"
    echo "kernel:      $(uname -sr)"
    echo "cpus:        $(nproc)"
    echo "memory:      $(awk '/MemTotal/{printf "%.0f MiB", $2/1024}' /proc/meminfo)"
    echo "model:       ${F4_MODEL:-claude-haiku-5-5}"
    echo "base url:    ${ANTHROPIC_BASE_URL:-http://127.0.0.1:9098}"
    echo "auth:        $( [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && echo CLAUDE_CODE_OAUTH_TOKEN; [ -n "${ANTHROPIC_API_KEY:-}" ] && echo ANTHROPIC_API_KEY; [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}${ANTHROPIC_API_KEY:-}" ] && echo 'placeholder token (proxy injects)')"
  } | tee "$F4_ROOT/env.txt"
  if [ -z "$DRY" ]; then
    "$RV" cold preflight >/dev/null 2>&1
    pf="$F4_ROOT/runs/preflight/cold.events.jsonl"
    if ! jq -e '.line|fromjson?|select(.type=="result" and .is_error==false)' "$pf" >/dev/null 2>&1; then
      echo "NOT RUN: credentials missing or unusable. Preflight result:" >&2
      jq -r '.line|fromjson?|select(.type=="result")|.result' "$pf" 2>/dev/null >&2
      echo "Provide CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY (or a reachable ANTHROPIC_BASE_URL token proxy)." >&2
      exit 3
    fi
    echo "preflight: ok"
  fi
fi

# ---------------------------------------------------------------- halt
HALTS="none postblock-exit2 postblock-json postcontinue-false postkill poststop postkill-flushed poststop-flushed posthold-flushed prekill2 predefer2"
if want halt; then
  hdr "halt: first step boundary, one session per mechanism"
  for m in $HALTS; do run "$RV" halt "h-$m" "$m"; done
fi

# ---------------------------------------------------------------- resume
if want resume; then
  hdr "resume: no new user message"
  # The deferred session (PreToolUse `defer` on the 2nd tool call), four ways to say "no prompt".
  for k in empty noprompt continue stdin-sj; do run "$RV" resume "r-D2-$k" h-predefer2 "$k" same-cwd full; done
  # ... and on a different "host": transcript only, other cwd, project-hash dir new/old.
  run "$RV" resume r-D2-same-jsonl    h-predefer2 empty same-cwd         jsonl
  run "$RV" resume r-D2-diffnew-full  h-predefer2 empty diff-cwd-newhash full
  run "$RV" resume r-D2-diffold-full  h-predefer2 empty diff-cwd-oldhash full
  run "$RV" resume r-D2-diffnew-jsonl h-predefer2 empty diff-cwd-newhash jsonl
  # The path the deferred Write recorded is absolute (host A); the re-fired hook can rewrite it.
  run rm -f "$F4_ROOT/hostA/work/b.txt"
  F4_RESUME_MODE=rewrite F4_REWRITE_FROM="$F4_ROOT/hostA/work" F4_REWRITE_TO="$F4_ROOT/hostB-elsewhere/work" \
    run "$RV" resume r-D2-diffnew-rewrite h-predefer2 empty diff-cwd-newhash full
  run "$RV" resume r-D2-diffold-continue h-predefer2 continue diff-cwd-oldhash full
  # The cleanest non-defer boundary (`continue:false` after the tool result): every spelling.
  for k in empty noprompt continue stdin-sj newprompt; do run "$RV" resume "r-S1-$k" h-postcontinue-false "$k" same-cwd full; done
  # Every other halted state, no prompt.
  for m in postblock-exit2 postblock-json postkill poststop postkill-flushed poststop-flushed posthold-flushed prekill2; do
    run "$RV" resume "q-h-$m-empty" "h-$m" empty same-cwd full
  done
fi

# ---------------------------------------------------------------- position
if want position; then
  hdr "position: what a resume picks up from"
  run "$RV" truncate p-dropmarker  h-predefer2 drop-marker      # tool_use persisted, marker lost
  run "$RV" truncate p-droptooluse h-predefer2 drop-tool-use    # ends right after a tool_result
  run "$RV" truncate p-dropresult  h-predefer2 drop-result      # ends at the pending tool_use
  for s in p-dropmarker p-droptooluse p-dropresult; do run "$RV" resume "q-$s-empty" "$s" empty same-cwd full; done
  # Stale marker: resume the already-resumed (finished) deferred session again.
  if [ -z "$DRY" ]; then
    d="$F4_ROOT/runs/h-resumed-done"; rm -rf "$d"; mkdir -p "$d"
    cp -a "$F4_ROOT/runs/r-D2-empty/cfgB" "$d/cfgA-final"
    cp -a "$F4_ROOT/runs/r-D2-empty/work-after-resume" "$d/work-at-halt"
    cp "$F4_ROOT/runs/h-predefer2/session_id" "$d/"
  fi
  run "$RV" resume q-h-resumed-done-empty h-resumed-done empty same-cwd full
  # With a prompt ("Continue."): where does the model pick up?
  for s in p-dropmarker p-droptooluse p-dropresult h-posthold-flushed h-postkill h-prekill2 h-postblock-json; do
    run "$RV" resume "qn-$s" "$s" newprompt same-cwd full
  done
fi

# ---------------------------------------------------------------- step
if want step; then
  hdr "step: one tool call per --resume hop, fresh config dir every hop"
  run "$RV" step s-loop
fi

# ---------------------------------------------------------------- parallel
if want parallel; then
  hdr "parallel: two tool calls in one assistant message under defer"
  F4_PROMPT_FILE="$H/prompt-parallel.txt" run "$RV" halt h-parallel deferall
  if [ -z "$DRY" ]; then
    id=$(jq -r '.line|fromjson?|select(.type=="result")|.deferred_tool_use.id' "$F4_ROOT/runs/h-parallel/halt.events.jsonl" | head -1)
    echo "$id" > "$F4_ROOT/allow-par.txt"
  fi
  F4_ALLOW_FILE="$F4_ROOT/allow-par.txt" F4_PROMPT_FILE="$H/prompt-parallel.txt" F4_RESUME_MODE=deferall \
    run "$RV" resume r-parallel h-parallel empty same-cwd full
fi

# ---------------------------------------------------------------- streamjson
if want streamjson; then
  hdr "streamjson: defer + resume driven like ClaudeCodeBackend (-p --input-format stream-json)"
  # With stdin held open the CLI emits the tool_deferred `result` but does not exit: the 45 s
  # timeout in measure.py is what ends that run (rc -9 is expected for the *-open runs).
  export F4_TIMEOUT=45
  F4_INPUT_SJ=closed run "$RV" halt h-sj-closed predefer2
  F4_INPUT_SJ=open   run "$RV" halt h-sj-open   predefer2
  run "$RV" resume r-sj-closed-closed h-sj-closed stdin-sj      same-cwd jsonl
  run "$RV" resume r-sj-open-open     h-sj-open   stdin-sj-open same-cwd jsonl
  unset F4_TIMEOUT
fi

# ---------------------------------------------------------------- latency
if want latency; then
  hdr "latency: $REPS reps each"
  run "$RV" cold warmup                       # creates + warms the cold-start config dir; not counted
  for i in $(seq -w 1 "$REPS"); do run "$RV" cold "lat-cold-$i"; done
  # Resume the deferred session (full host-A config copied: warm host).
  for i in $(seq -w 1 "$REPS"); do run "$RV" resume "lat-resume-$i" h-predefer2 empty same-cwd full; done
  # Fresh host: empty config dir + transcript only (first-run init is part of the number).
  for i in $(seq -w 1 "$REPS"); do run "$RV" resume "lat-fresh-$i" h-predefer2 empty same-cwd jsonl; done
fi

# ---------------------------------------------------------------- report
if want report; then
  hdr report
  if [ -z "$DRY" ]; then
    {
      echo "# F4 Claude spike: raw summary"; echo
      echo '```'; cat "$F4_ROOT/env.txt" 2>/dev/null; echo '```'; echo
      echo "## Runs"; echo
      python3 -I "$H/analyze.py" summary "$F4_ROOT"; echo
      echo "## Latency (seconds since spawn)"; echo
      for p in lat-cold lat-resume lat-fresh; do python3 -I "$H/analyze.py" latency "$F4_ROOT" "$p"; echo; done
      echo "429 retries across all runs: $(cat "$F4_ROOT"/runs/*/*.retries 2>/dev/null | awk '{s+=$1} END{print s+0}')"
    } | tee "$F4_ROOT/summary.md"
    python3 -I "$H/analyze.py" collect "$F4_ROOT" "$RESULTS"
    cp "$F4_ROOT/summary.md" "$F4_ROOT/env.txt" "$RESULTS/" 2>/dev/null
    echo "evidence: $RESULTS ($(du -sk "$RESULTS" | cut -f1) KiB)"
  else
    echo "+ analyze.py summary/latency/collect -> $RESULTS"
  fi
fi
