#!/usr/bin/env bash
# One spike building block. Subcommands:
#
#   run-variant.sh halt   <name> <halt-mode>
#       Run the 3-step prompt on "host A" with F4_HALT_MODE=<halt-mode>; snapshot the host-A
#       config dir and workdir the moment the process is gone.
#   run-variant.sh resume <name> <src-name> <resume-kind> <where> <transplant>
#       Start "host B" from the snapshot of the halted run <src-name> and resume the paused
#       session with no new user message. Output goes to runs/<name>.
#         resume-kind: empty | noprompt | continue | stdin-sj | newprompt
#         where:       same-cwd | diff-cwd-newhash | diff-cwd-oldhash
#         transplant:  full (whole host-A config dir) | jsonl (only the session transcript)
#   run-variant.sh cold   <name>     cold spawn, trivial prompt (latency)
#   run-variant.sh step   <name>     adapter-style loop: defer every tool call, resume one hop at a
#                                    time on a fresh config dir holding only the transcript
#   run-variant.sh truncate <name> <src-name> <drop-marker|drop-tool-use|drop-result>
#                                    derive a synthetic halted snapshot with a cut transcript
#
# Environment (all optional):
#   F4_ROOT          scratch root                              (default /tmp/f4-run)
#   F4_MODEL         model                                     (default claude-haiku-5-5)
#   ANTHROPIC_BASE_URL        token-proxy endpoint             (default http://127.0.0.1:9098)
#   F4_OAUTH_PLACEHOLDER      client-side token the proxy overwrites
#                             (default placeholder-proxy-injects). Set CLAUDE_CODE_OAUTH_TOKEN
#                             or ANTHROPIC_API_KEY in your own env to use real credentials instead.
#   F4_RESUME_MODE  hook mode on the resumed run (default none; `rewrite` + F4_REWRITE_FROM/TO
#                   re-points recorded absolute paths via PreToolUse updatedInput)
#   F4_RETRY_429    max exponential-backoff retries on a 429 at start of a run (default 5)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${F4_ROOT:-/tmp/f4-run}"
MODEL="${F4_MODEL:-claude-haiku-5-5}"
BASE_URL="${ANTHROPIC_BASE_URL:-http://127.0.0.1:9098}"
PROMPT="$(cat "${F4_PROMPT_FILE:-$HERE/prompt.txt}")"
HOSTA_WORK="$ROOT/hostA/work"          # absolute cwd on "host A"
HOSTB_SAME="$HOSTA_WORK"               # host B, same absolute cwd
HOSTB_DIFF="$ROOT/hostB-elsewhere/work" # host B, different absolute cwd

proj_hash() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }  # claude's projects/<hash> dir name

# Clean-room environment for the CLI: nothing from the parent session leaks in.
claude_env() { # claude_env <cfgdir> <state-dir> <halt-mode>
  local auth=()
  if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then auth=(CLAUDE_CODE_OAUTH_TOKEN="$CLAUDE_CODE_OAUTH_TOKEN")
  elif [ -n "${ANTHROPIC_API_KEY:-}" ]; then auth=(ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY")
  else auth=(CLAUDE_CODE_OAUTH_TOKEN="${F4_OAUTH_PLACEHOLDER:-placeholder-proxy-injects}"); fi
  printf '%s\0' env -i PATH="$PATH" HOME="$ROOT/home" ANTHROPIC_BASE_URL="$BASE_URL" "${auth[@]}" \
    CLAUDE_CONFIG_DIR="$1" F4_STATE_DIR="$2" F4_HALT_MODE="$3" F4_HOOK_DIR="$HERE" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 F4_ALLOW_FILE="${F4_ALLOW_FILE:-}" F4_REWRITE_FROM="${F4_REWRITE_FROM:-}" F4_REWRITE_TO="${F4_REWRITE_TO:-}"
}

# run_claude <cfg> <state> <halt-mode> <cwd> <events-prefix> <stdin|""> <halt-file|""> -- claude args...
# Retries with exponential backoff when the run dies on an upstream 429 before any assistant output.
run_claude() {
  local cfg="$1" state="$2" mode="$3" cwd="$4" out="$5" stdin="$6" hf="$7"; shift 8
  local -a envv=(); while IFS= read -r -d '' x; do envv+=("$x"); done < <(claude_env "$cfg" "$state" "$mode")
  local try=0 max="${F4_RETRY_429:-5}" delay=2
  while :; do
    local -a extra=(); [ -n "$stdin" ] && extra+=(--stdin "$stdin"); [ -n "$hf" ] && extra+=(--halt-file "$hf")
    [ -n "${F4_STDIN_KEEPOPEN:-}" ] && extra+=(--stdin-keepopen)   # stream-json stdin that never closes
    extra+=(--timeout "${F4_TIMEOUT:-180}")
    "${envv[@]}" python3 "$HERE/measure.py" --events "$out.events.jsonl" --timing "$out.timing.json" \
      --cwd "$cwd" "${extra[@]}" -- claude "$@"
    if grep -q '"api_error_status":429\|rate_limit_error\|"status":429' "$out.events.jsonl" "$out.events.jsonl.stderr" 2>/dev/null \
       && ! grep -q '"type":"tool_use"' "$out.events.jsonl" 2>/dev/null && [ "$try" -lt "$max" ]; then
      try=$((try+1)); echo "$try" > "$out.retries"; sleep "$delay"; delay=$((delay*2)); continue
    fi
    break
  done
  [ -f "$out.retries" ] || echo 0 > "$out.retries"
}

COMMON=(--model "$MODEL" --output-format stream-json --verbose --include-partial-messages
        --permission-mode bypassPermissions --tools Read,Write --settings "$HERE/settings.json")

new_workdir() { rm -rf "$1"; mkdir -p "$1"; printf 'hydrangea resume spike alpha\n' > "$1/a.txt"; printf 'gamma\n' > "$1/c.txt"; }

cmd_halt() {
  local name="$1" mode="$2" run="$ROOT/runs/$1"
  rm -rf "$run"; mkdir -p "$run/state" "$ROOT/home"
  local cfg="$run/cfgA"; mkdir -p "$cfg"
  new_workdir "$HOSTA_WORK"
  local hf=""
  case "$mode" in poststop|poststop-flushed|posthold-flushed) hf="$run/state/halted" ;; esac
  if [ -n "${F4_INPUT_SJ:-}" ]; then
    # Drive it the way ClaudeCodeBackend does: `-p --input-format stream-json`, prompt as a user
    # message on stdin. F4_INPUT_SJ=closed -> stdin hits EOF after the message; =open -> stays open.
    jq -nc --arg p "$PROMPT" '{type:"user",message:{role:"user",content:$p}}' > "$run/stdin.jsonl"
    [ "$F4_INPUT_SJ" = open ] && export F4_STDIN_KEEPOPEN=1
    run_claude "$cfg" "$run/state" "$mode" "$HOSTA_WORK" "$run/halt" "$run/stdin.jsonl" "$hf" -- \
      -p --input-format stream-json "${COMMON[@]}"
    unset F4_STDIN_KEEPOPEN
  else
    run_claude "$cfg" "$run/state" "$mode" "$HOSTA_WORK" "$run/halt" "" "$hf" -- \
      -p "$PROMPT" "${COMMON[@]}"
  fi
  # events.jsonl wraps raw lines; unwrap for the session id
  sid=$(jq -r '.line | fromjson? | select(.type=="system" and .subtype=="init") | .session_id' "$run/halt.events.jsonl" | head -1)
  echo "$sid" > "$run/session_id"
  cp -a "$cfg" "$run/cfgA-final"; cp -a "$HOSTA_WORK" "$run/work-at-halt"
  echo "halt[$name/$mode] session=$sid rc=$(jq -r .returncode "$run/halt.timing.json")"
}

# Build host B's config dir and cwd from the snapshot of <src>.
cmd_resume() {
  local name="$1" src="$2" kind="$3" where="$4" transplant="$5"
  local srun="$ROOT/runs/$src" run="$ROOT/runs/$name"
  rm -rf "$run"; mkdir -p "$run/state" "$ROOT/home"
  local sid; sid=$(cat "$srun/session_id")
  local cfgB="$run/cfgB"; rm -rf "$cfgB"; mkdir -p "$cfgB"
  local cwd hashA hashB; hashA=$(proj_hash "$HOSTA_WORK")
  case "$where" in same-cwd) cwd="$HOSTB_SAME" ;; *) cwd="$HOSTB_DIFF" ;; esac
  rm -rf "$cwd"; mkdir -p "$(dirname "$cwd")"; cp -a "$srun/work-at-halt" "$cwd"
  hashB=$(proj_hash "$cwd")
  local dest="$hashB"; [ "$where" = diff-cwd-oldhash ] && dest="$hashA"
  if [ "$transplant" = full ]; then
    cp -a "$srun/cfgA-final/." "$cfgB/"
    if [ "$dest" != "$hashA" ]; then mkdir -p "$cfgB/projects/$dest"; cp -a "$cfgB/projects/$hashA/$sid.jsonl" "$cfgB/projects/$dest/"; fi
  else
    mkdir -p "$cfgB/projects/$dest"; cp -a "$srun/cfgA-final/projects/$hashA/$sid.jsonl" "$cfgB/projects/$dest/"
  fi
  local out="$run/resume"
  case "$kind" in
    empty)     run_claude "$cfgB" "$run/state" "${F4_RESUME_MODE:-none}" "$cwd" "$out" "" "" -- -p --resume "$sid" '' "${COMMON[@]}" ;;
    noprompt)  run_claude "$cfgB" "$run/state" "${F4_RESUME_MODE:-none}" "$cwd" "$out" "" "" -- -p --resume "$sid" "${COMMON[@]}" ;;
    continue)  run_claude "$cfgB" "$run/state" "${F4_RESUME_MODE:-none}" "$cwd" "$out" "" "" -- -p --continue "${COMMON[@]}" ;;
    stdin-sj)  run_claude "$cfgB" "$run/state" "${F4_RESUME_MODE:-none}" "$cwd" "$out" "" "" -- -p --resume "$sid" --input-format stream-json "${COMMON[@]}" ;;
    stdin-sj-open) # stream-json stdin held open with no message, like a long-lived backend process
               F4_STDIN_KEEPOPEN=1 run_claude "$cfgB" "$run/state" "${F4_RESUME_MODE:-none}" "$cwd" "$out" /dev/null "" -- -p --resume "$sid" --input-format stream-json "${COMMON[@]}" ;;
    newprompt) run_claude "$cfgB" "$run/state" "${F4_RESUME_MODE:-none}" "$cwd" "$out" "" "" -- -p --resume "$sid" 'Continue.' "${COMMON[@]}" ;;
    *) echo "unknown resume kind $kind" >&2; return 2 ;;
  esac
  mkdir -p "$run/work-after-resume"; cp -a "$cwd/." "$run/work-after-resume/"
  echo "resume[$name<-$src/$kind/$where/$transplant] rc=$(jq -r .returncode "$out.timing.json") retries=$(cat "$out.retries")"
}

cmd_cold() {
  local name="$1" run="$ROOT/runs/$1"; mkdir -p "$run/state" "$ROOT/home" "$ROOT/cold-cfg" "$ROOT/cold-work"
  run_claude "$ROOT/cold-cfg" "$run/state" none "$ROOT/cold-work" "$run/cold" "" "" -- \
    -p 'Reply with the single word: ok' "${COMMON[@]}"
  echo "cold[$name] rc=$(jq -r .returncode "$run/cold.timing.json") retries=$(cat "$run/cold.retries")"
}

# step <name>: adapter-style loop. Every tool call is deferred; the driver approves exactly the
# deferred call (allow file), then resumes with no prompt on a FRESH config dir that holds only the
# session transcript ("another host" every hop). One tool call executes per hop.
cmd_step() {
  local name="$1" run="$ROOT/runs/$1" hop=0 max=8
  rm -rf "$run"; mkdir -p "$run/state" "$ROOT/home"
  export F4_ALLOW_FILE="$run/allow.txt"; : > "$F4_ALLOW_FILE"
  new_workdir "$HOSTA_WORK"
  local hashA; hashA=$(proj_hash "$HOSTA_WORK") cfg="$run/cfg0" sid="" prev=""
  mkdir -p "$cfg"
  run_claude "$cfg" "$run/state" deferall "$HOSTA_WORK" "$run/hop0" "" "" -- -p "$PROMPT" "${COMMON[@]}"
  while :; do
    local ev="$run/hop$hop.events.jsonl" tm="$run/hop$hop.timing.json"
    local res; res=$(jq -c '.line|fromjson?|select(.type=="result")' "$ev" | tail -1)
    [ -n "$sid" ] || sid=$(jq -r '.line|fromjson?|select(.type=="system" and .subtype=="init")|.session_id' "$ev" | head -1)
    echo "hop $hop: rc=$(jq -r .returncode "$tm") reason=$(jq -r '.terminal_reason' <<<"$res" 2>/dev/null)" \
         "deferred=$(jq -r '.deferred_tool_use.name // "-"' <<<"$res" 2>/dev/null)" \
         "first_block=$(jq -r '.first_block_start // "-"' "$tm") exit=$(jq -r .exit "$tm") session=$sid"
    [ "$(jq -r '.terminal_reason' <<<"$res" 2>/dev/null)" = tool_deferred ] || break
    jq -r '.deferred_tool_use.id' <<<"$res" >> "$F4_ALLOW_FILE"
    hop=$((hop+1)); [ "$hop" -le "$max" ] || { echo "too many hops"; break; }
    prev="$cfg"; cfg="$run/cfg$hop"; mkdir -p "$cfg/projects/$hashA"
    cp -a "$prev/projects/$hashA/$sid.jsonl" "$cfg/projects/$hashA/"
    run_claude "$cfg" "$run/state" deferall "$HOSTA_WORK" "$run/hop$hop" "" "" -- -p --resume "$sid" "${COMMON[@]}"
  done
  echo "$sid" > "$run/session_id"; cp -a "$cfg" "$run/cfgB"
  echo "final b.txt: $(cat "$HOSTA_WORK/b.txt" 2>&1)"
}

# truncate <name> <src> <how>: derive a synthetic "halted" snapshot from <src>'s transcript.
#   drop-marker    remove the trailing deferred-tool marker + last-prompt + cost-state lines
#                  (transcript ends at an assistant tool_use whose PreToolUse already ran)
#   drop-tool-use  cut right after the last tool_result (no assistant message follows it)
#   drop-result    cut right after the last assistant tool_use (tool_use persisted, no tool_result)
cmd_truncate() {
  local name="$1" src="$2" how="$3" srun="$ROOT/runs/$2" run="$ROOT/runs/$1"
  rm -rf "$run"; mkdir -p "$run"; cp -a "$srun/cfgA-final" "$srun/work-at-halt" "$srun/session_id" "$run/"
  local f; f=$(ls "$run"/cfgA-final/projects/*/*.jsonl)
  python3 -I - "$f" "$how" <<'PY'
import json, sys
path, how = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
def kind(l):
    o = json.loads(l); m = o.get("message") or {}; c = m.get("content")
    blocks = [b.get("type") for b in c] if isinstance(c, list) else []
    return o.get("type"), blocks, (o.get("attachment") or {}).get("type")
keep = len(lines)
if how == "drop-marker":
    while keep and kind(lines[keep-1])[2] != "hook_success":
        keep -= 1
elif how == "drop-tool-use":
    last_tr = max(i for i, l in enumerate(lines) if kind(l)[0] == "user" and "tool_result" in kind(l)[1])
    keep = last_tr + 1
elif how == "drop-result":
    last_tu = max(i for i, l in enumerate(lines) if kind(l)[0] == "assistant" and "tool_use" in kind(l)[1])
    keep = last_tu + 1
else:
    raise SystemExit("unknown truncation " + how)
open(path, "w").write("\n".join(lines[:keep]) + "\n")
print(f"truncate[{how}]: kept {keep}/{len(lines)} lines; last kept = {kind(lines[keep-1])}")
PY
}

sub="${1:-}"; shift || true
case "$sub" in halt) cmd_halt "$@" ;; resume) cmd_resume "$@" ;; cold) cmd_cold "$@" ;; truncate) cmd_truncate "$@" ;; step) cmd_step "$@" ;;
  *) sed -n '2,20p' "$0"; exit 2 ;; esac
