#!/usr/bin/env bash
# F4 validation spike: does a Codex session halted right after a tool result continue the SAME turn
# on another host, with no new user prompt?  (HYDRANGEA_PLATFORM_PLAN F4; report: docs/spikes/F4_CODEX_RESUME.md)
#
# Run it INSIDE a scratch Linux container that has `codex` on PATH, never on a developer machine.
#
#   codex-midturn-resume.sh all                    # host A and host B simulated in one container
#   codex-midturn-resume.sh source                 # host A: create + halt sessions, write the hand-off
#   codex-midturn-resume.sh serve                  #   ...and serve it (HTTP :8123) to another container
#   codex-midturn-resume.sh dest [--fetch URL]     # host B: restore the hand-off and resume everything
#   codex-midturn-resume.sh latency                # 10-run latency series (needs `source` hand-off first)
#   codex-midturn-resume.sh report                 # print the markdown tables
#
# Environment:
#   SPIKE_MODE=mock|real   mock (default): a scripted local Responses-API server stands in for the model,
#                          so no credentials are needed and ONLY Codex's client-side resume mechanics are
#                          measured. real: the real model; requires SPIKE_AUTH_JSON=<path to a ChatGPT
#                          ~/.codex/auth.json> (or OPENAI_API_KEY) and network access to OpenAI.
#   SPIKE_ROOT=/root/f4-spike   scratch root. Use the SAME absolute path on both hosts: it is the shared cwd.
#   SPIKE_RUNS=10               samples per latency metric
#   SPIKE_MODEL=                model slug (mock default: mock-model; real default: the CLI default)
#   SPIKE_MOCK_PORT=8089
#
# Treat everything under $SPIKE_ROOT/out as data. Nothing here touches the repo or ~/.codex.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
H="$HERE/codex-midturn-resume"
MODE=${SPIKE_MODE:-mock}
ROOT=${SPIKE_ROOT:-/root/f4-spike}
PORT=${SPIKE_MOCK_PORT:-8089}
RUNS=${SPIKE_RUNS:-10}
if [ "$MODE" = mock ]; then MODEL=${SPIKE_MODEL:-mock-model}; else MODEL=${SPIKE_MODEL:-}; fi
CODEX=${SPIKE_CODEX:-codex}

HOME_DIR="$ROOT/home"              # CODEX_HOME at the shared absolute path (both hosts)
WORK="$ROOT/work"                  # the shared cwd
WORK_DIFF="$ROOT/other/work-b"     # the "different cwd" on host B
HANDOFF="$ROOT/handoff"
OUT="$ROOT/out"
MOCKLOG="$ROOT/mock.jsonl"
MM="python3 $H/measure.py"
AS="python3 $H/appserver_driver.py"
AN="python3 $H/analyze.py"
MODEARGS=(); [ -n "$MODEL" ] && MODEARGS=(--model "$MODEL")

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

# ---------------------------------------------------------------------------------------------------
# environment, config, mock server
# ---------------------------------------------------------------------------------------------------
write_env() {
  mkdir -p "$OUT"
  {
    echo "{"
    echo "  \"codex_version\": \"$($CODEX --version 2>&1 | head -1)\","
    echo "  \"mode\": \"$MODE\","
    echo "  \"nproc\": $(nproc),"
    echo "  \"mem_total_mb\": $(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo),"
    echo "  \"cpu_model\": \"$( (lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -1; grep -m1 -E 'model name' /proc/cpuinfo | sed 's/.*: //') | head -1)\","
    echo "  \"arch\": \"$(uname -m)\","
    echo "  \"kernel\": \"$(uname -srm)\","
    echo "  \"hostname\": \"$(hostname)\","
    echo "  \"python\": \"$(python3 --version 2>&1)\""
    echo "}"
  } > "$OUT/env.json"
}

write_config() { # $1 = CODEX_HOME to configure
  mkdir -p "$1"
  if [ "$MODE" = mock ]; then
    sed "s/__PORT__/$PORT/" "$H/config.toml" > "$1/config.toml"
  else
    cat > "$1/config.toml" <<'EOF'
approval_policy = "never"
sandbox_mode = "danger-full-access"   # the scratch container is the isolation boundary
check_for_update_on_startup = false
EOF
  fi
}

install_auth() { # $1 = CODEX_HOME. Real mode only: this host's own copy of the owner-supplied login.
  [ "$MODE" = real ] || return 0
  if [ -n "${SPIKE_AUTH_JSON:-}" ]; then
    cp "$SPIKE_AUTH_JSON" "$1/auth.json" && chmod 600 "$1/auth.json"
  elif [ -n "${OPENAI_API_KEY:-}" ]; then
    printenv OPENAI_API_KEY | CODEX_HOME="$1" $CODEX login --with-api-key > /dev/null 2>&1
  fi
  CODEX_HOME="$1" $CODEX login status > /dev/null 2>&1 || { log "no working Codex login in $1"; exit 2; }
}

MOCK_PIDFILE="$ROOT/mock.pid"
start_mock() {
  [ "$MODE" = mock ] || return 0
  mkdir -p "$ROOT"
  if curl -s "http://127.0.0.1:$PORT/v1/models" > /dev/null 2>&1; then
    log "port $PORT already answers (stale mock?). Set SPIKE_MOCK_PORT or stop it."; exit 1
  fi
  : > "$MOCKLOG"; rm -f "$MOCK_PIDFILE"
  setsid python3 "$H/mock_responses_server.py" --port "$PORT" --log "$MOCKLOG" --pidfile "$MOCK_PIDFILE" \
    ${SPIKE_MOCK_FULL:+--full} > "$ROOT/mock.out" 2>&1 < /dev/null &
  for _ in $(seq 1 50); do curl -s "http://127.0.0.1:$PORT/v1/models" > /dev/null 2>&1 && return 0; sleep 0.1; done
  log "mock server did not come up"; exit 1
}
stop_mock() {
  [ -f "$MOCK_PIDFILE" ] && kill "$(cat "$MOCK_PIDFILE")" 2>/dev/null
  rm -f "$MOCK_PIDFILE"; return 0
}
trap stop_mock EXIT

mock_lines() { [ "$MODE" = mock ] && wc -l < "$MOCKLOG" || echo 0; }

preflight() {
  command -v "$CODEX" > /dev/null || { log "codex not on PATH"; exit 2; }
  if [ "$MODE" = real ]; then
    [ -n "${SPIKE_AUTH_JSON:-}" ] || [ -n "${OPENAI_API_KEY:-}" ] || {
      log "real mode needs SPIKE_AUTH_JSON (a ChatGPT auth.json) or OPENAI_API_KEY"; exit 2; }
  fi
}

new_work() { # $1 = dir
  rm -rf "$1"; mkdir -p "$1"; printf 'hello spike\n' > "$1/a.txt"
}

prompt_for() { # $1 = dir to embed ('.' = relative mode) -> path of prompt file
  local f="$ROOT/prompt-$(echo "$1" | tr '/.' '__').txt"
  sed "s#__DIR__#$1#g" "$H/prompt.txt" > "$f"; echo "$f"
}

# ---------------------------------------------------------------------------------------------------
# host A: create the sessions and halt them at a step boundary
# ---------------------------------------------------------------------------------------------------
jf() { jq -r "$1" 2>/dev/null; }

pause_as() { # name halt_on halt_how after_tool promptfile cwd
  new_work "$6"
  CODEX_HOME=$HOME_DIR timeout 90 $AS pause --codex-home "$HOME_DIR" --cwd "$6" "${MODEARGS[@]}" \
    --prompt-file "$5" --halt-on "$2" --halt-how "$3" --after-tool "$4" > "$OUT/halt-$1.json" 2> "$OUT/halt-$1.err"
  jf .thread_id < "$OUT/halt-$1.json"
}
pause_exec() { # name halt_on after_tool promptfile cwd
  new_work "$5"
  timeout 90 $MM pause --codex-home "$HOME_DIR" --cwd "$5" "${MODEARGS[@]}" --prompt-file "$4" \
    --halt-on "$2" --after-tool "$3" --events "$OUT/halt-$1.events" > "$OUT/halt-$1.json" 2> "$OUT/halt-$1.err"
  jf .thread_id < "$OUT/halt-$1.json"
}

stage_source() {
  preflight; write_env
  rm -rf "$HOME_DIR" "$HANDOFF" "$OUT"/halt-* "$OUT"/v-* "$OUT"/lat-*; mkdir -p "$HOME_DIR" "$HANDOFF" "$OUT"
  write_config "$HOME_DIR"; install_auth "$HOME_DIR"; start_mock
  local P_ABS P_REL; P_ABS=$(prompt_for "$WORK"); P_REL=$(prompt_for ".")
  local -A T
  log "host A: pausing sessions (SIGKILL = host death; interrupt = graceful)"
  T[dur1]=$(pause_as dur1 durable kill 1 "$P_ABS" "$WORK")
  T[dur3]=$(pause_as dur3 durable kill 3 "$P_ABS" "$WORK")
  T[ev1]=$(pause_as ev1 event kill 1 "$P_ABS" "$WORK")
  T[ev2]=$(pause_as ev2 event kill 2 "$P_ABS" "$WORK")
  T[int1]=$(pause_as int1 durable interrupt 1 "$P_ABS" "$WORK")
  T[exdur1]=$(pause_exec exdur1 durable 1 "$P_ABS" "$WORK")
  T[exev1]=$(pause_exec exev1 event 1 "$P_ABS" "$WORK")
  T[exdur1b]=$(pause_exec exdur1b durable 1 "$P_ABS" "$WORK")
  T[exdur1c]=$(pause_exec exdur1c durable 1 "$P_ABS" "$WORK")
  T[rel1]=$(pause_as rel1 durable kill 1 "$P_REL" "$WORK")
  T[rel1b]=$(pause_as rel1b durable kill 1 "$P_REL" "$WORK")
  T[rel1c]=$(pause_as rel1c durable kill 1 "$P_REL" "$WORK")
  T[rel1d]=$(pause_as rel1d durable kill 1 "$P_REL" "$WORK")
  # extra copies of the main case so each destination variant resumes a thread nobody touched
  for n in v2 v3 v5 v6; do T[dur1_$n]=$(pause_as dur1_$n durable kill 1 "$P_ABS" "$WORK"); done

  # post-hoc truncation: a COMPLETED task cut right after the first tool result (+ one with a torn line)
  new_work "$WORK"
  CODEX_HOME=$HOME_DIR timeout 90 $AS fresh --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" \
    --prompt-file "$P_ABS" > "$OUT/halt-trunc-src.json" 2>/dev/null
  T[trunc]=$(jf .thread_id < "$OUT/halt-trunc-src.json")
  CODEX_HOME=$HOME_DIR timeout 90 $AS fresh --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" \
    --prompt-file "$P_ABS" > "$OUT/halt-torn-src.json" 2>/dev/null
  T[torn]=$(jf .thread_id < "$OUT/halt-torn-src.json")
  for k in trunc torn; do
    local rp; rp=$(find "$HOME_DIR/sessions" -name "*${T[$k]}*.jsonl" | head -1)
    $AN truncate --rollout "$rp" --after-record '"function_call_output"' --nth 1 $([ $k = torn ] && echo --torn) \
      > "$OUT/halt-$k.json"
  done

  # latency populations: LA1 (app-server, paused after tool 1), LA3 (after tool 3), LE1/LE3 (exec surface)
  log "host A: creating $RUNS paused threads per latency group"
  local ids=""
  for g in LA1:as:1 LA3:as:3 LE1:ex:1 LE3:ex:3; do
    IFS=: read -r name surface after <<< "$g"
    for i in $(seq 1 "$RUNS"); do
      if [ $surface = as ]; then t=$(pause_as "${name}_$i" durable kill $after "$P_ABS" "$WORK"); else
        t=$(pause_exec "${name}_$i" durable $after "$P_ABS" "$WORK"); fi
      ids="$ids $name $i $t"
    done
  done
  new_work "$WORK"   # the shared working tree as it stands after the last pause is not what we ship; reset it
  # manifest of thread ids
  {
    echo "{"; for k in "${!T[@]}"; do echo "  \"$k\": \"${T[$k]}\","; done
    echo "  \"latency\": \"$(echo $ids | sed 's/ /,/g')\""; echo "}"
  } > "$HANDOFF/manifest.json"
  # hand-off = everything a second host gets: CODEX_HOME (without credentials) + the working tree
  tar -C "$ROOT" --exclude='home/auth.json' -czf "$HANDOFF/home.tgz" home
  tar -C "$ROOT" -czf "$HANDOFF/work.tgz" work
  cp "$OUT/env.json" "$HANDOFF/env-source.json"
  [ "$MODE" = mock ] && cp "$MOCKLOG" "$HANDOFF/mock-source.jsonl"
  log "host A: hand-off written to $HANDOFF ($(du -sh "$HANDOFF/home.tgz" | cut -f1) CODEX_HOME)"
  stop_mock
}

# ---------------------------------------------------------------------------------------------------
# host B: restore the hand-off elsewhere and resume with NO new user message
# ---------------------------------------------------------------------------------------------------
tid() { jq -r --arg k "$1" '.[$k]' "$HANDOFF/manifest.json"; }

restore() { # $1 = home dir, $2 = work dir, $3 = full|rollouts
  rm -rf "$1" "$2"; mkdir -p "$1" "$2"
  if [ "$3" = rollouts ]; then
    tar -xzf "$HANDOFF/home.tgz" -C "$1" --strip-components=1 --wildcards 'home/sessions/*' 'home/config.toml'
  else
    tar -xzf "$HANDOFF/home.tgz" -C "$1" --strip-components=1
    # rewritten: full state, but threads.rollout_path re-pointed from the source home to this one
    [ "$3" = rewritten ] && $AN rewrite-sqlite --db "$1/state_5.sqlite" --old "$HOME_DIR" --new "$1" > /dev/null
  fi
  tar -xzf "$HANDOFF/work.tgz" -C "$2" --strip-components=1
  install_auth "$1"
}

# resume_as LABEL THREAD HOME CWD STATE CONTINUE [expect-note]
resume_as() {
  local label=$1 t=$2 home=$3 cwd=$4 state=$5 cont=$6
  restore "$home" "$cwd" "$state"
  local start; start=$(mock_lines)
  timeout 120 $AS resume --codex-home "$home" --cwd "$cwd" "${MODEARGS[@]}" --thread "$t" --continue "$cont" \
    --events "$OUT/v-$label.events" > "$OUT/v-$label.drv.json" 2> "$OUT/v-$label.err"
  $AN verdict --label "$label" --driver "$OUT/v-$label.drv.json" --log "$MOCKLOG" --start "$start" > "$OUT/v-$label.json"
  log "$label -> $(jf .verdict < "$OUT/v-$label.json")"
}
# resume_exec LABEL THREAD HOME CWD STATE [prompt-or-NONE|--last] ; stdin is always /dev/null
resume_exec() {
  local label=$1 t=$2 home=$3 cwd=$4 state=$5 prompt=${6:-NONE}
  restore "$home" "$cwd" "$state"
  local start; start=$(mock_lines)
  local args=(--thread "$t")
  [ "$prompt" = "--last" ] && args=(--last --all)
  { [ "$prompt" != NONE ] && [ "$prompt" != "--last" ]; } && args+=(--prompt "$prompt")
  timeout 120 $MM resume --codex-home "$home" --cwd "$cwd" "${MODEARGS[@]}" "${args[@]}" \
    --events "$OUT/v-$label.events" > "$OUT/v-$label.drv.json" 2> "$OUT/v-$label.err"
  $AN verdict --label "$label" --driver "$OUT/v-$label.drv.json" --log "$MOCKLOG" --start "$start" > "$OUT/v-$label.json"
  log "$label -> $(jf .verdict < "$OUT/v-$label.json")"
}

stage_dest() {
  preflight; write_env
  rm -f "$OUT"/v-*; mkdir -p "$OUT"
  [ -f "$HANDOFF/manifest.json" ] || { log "no hand-off at $HANDOFF"; exit 2; }
  start_mock
  local ALT="$ROOT/home-alt"
  log "host B: resuming with NO user message (app-server: thread/resume + turn/start{input:[]})"
  # --- same cwd, full CODEX_HOME state ------------------------------------------------------------
  resume_as AS-dur1-same-cwd-full          "$(tid dur1)" "$HOME_DIR" "$WORK" full empty-input
  resume_as AS-dur3-same-cwd-full          "$(tid dur3)" "$HOME_DIR" "$WORK" full empty-input
  resume_as AS-dur1-resume-only-no-turn    "$(tid dur1_v6)" "$HOME_DIR" "$WORK" full none
  resume_as AS-ev1-orphan-call             "$(tid ev1)"  "$HOME_DIR" "$WORK" full empty-input
  resume_as AS-ev2-orphan-call-sideeffect  "$(tid ev2)"  "$HOME_DIR" "$WORK" full empty-input
  resume_as AS-int1-graceful-interrupt     "$(tid int1)" "$HOME_DIR" "$WORK" full empty-input
  resume_as AS-trunc-after-result          "$(tid trunc)" "$HOME_DIR" "$WORK" full empty-input
  resume_as AS-torn-last-line              "$(tid torn)" "$HOME_DIR" "$WORK" full empty-input
  resume_as AS-dur1-with-text-prompt       "$(tid dur1_v5)" "$HOME_DIR" "$WORK" full "text:continue"
  # --- same cwd, rollout files only (no sqlite state) ---------------------------------------------
  resume_as AS-dur1-same-cwd-rollouts-only "$(tid dur1_v2)" "$HOME_DIR" "$WORK" rollouts empty-input
  # --- different CODEX_HOME path ------------------------------------------------------------------
  # The sqlite state stores an absolute rollout path under the ORIGINAL home. On a real second host that
  # path simply does not exist; in a one-container simulation we must delete it to get the same effect.
  rm -rf "$HOME_DIR"
  resume_as AS-dur1-different-home-path    "$(tid dur1_v3)" "$ALT" "$WORK" full empty-input
  resume_as AS-dur1-different-home-rollouts-only "$(tid dur1)" "$ALT" "$WORK" rollouts empty-input
  resume_as AS-dur1-different-home-sqlite-path-rewritten "$(tid dur1)" "$ALT" "$WORK" rewritten empty-input
  # --- truncated rollouts without the sqlite turn-status projection
  resume_as AS-trunc-after-result-rollouts-only "$(tid trunc)" "$HOME_DIR" "$WORK" rollouts empty-input
  resume_as AS-torn-last-line-rollouts-only     "$(tid torn)" "$HOME_DIR" "$WORK" rollouts empty-input
  # --- different cwd ------------------------------------------------------------------------------
  resume_as AS-rel1-different-cwd-full     "$(tid rel1)"  "$HOME_DIR" "$WORK_DIFF" full empty-input
  resume_as AS-rel1-different-cwd-rollouts "$(tid rel1b)" "$HOME_DIR" "$WORK_DIFF" rollouts empty-input
  resume_as AS-rel1-same-cwd-control       "$(tid rel1c)" "$HOME_DIR" "$WORK" full empty-input
  # --- codex exec resume --------------------------------------------------------------------------
  resume_exec EX-dur1-no-prompt            "$(tid exdur1)"  "$HOME_DIR" "$WORK" full NONE
  resume_exec EX-dur1-last                 "$(tid exdur1b)" "$HOME_DIR" "$WORK" full --last
  resume_exec EX-dur1-prompt-continue      "$(tid exdur1c)" "$HOME_DIR" "$WORK" full "continue"
  resume_exec EX-ev1-prompt-continue       "$(tid exev1)"   "$HOME_DIR" "$WORK" full "continue"
  resume_exec EX-asthread-dur1-prompt      "$(tid dur1)"    "$HOME_DIR" "$WORK" full "continue"
  resume_exec EX-rel1-different-cwd-prompt "$(tid rel1d)"   "$HOME_DIR" "$WORK_DIFF" full "continue"
  stop_mock
}

# ---------------------------------------------------------------------------------------------------
# latency (resume side runs on the restored hand-off; cold-spawn side is local)
# ---------------------------------------------------------------------------------------------------
stage_latency() {
  preflight; write_env
  rm -f "$OUT"/lat-*; mkdir -p "$OUT"
  [ -f "$HANDOFF/manifest.json" ] || { log "no hand-off at $HANDOFF"; exit 2; }
  start_mock
  local ping="Reply with the single word: pong."
  echo "$ping" > "$ROOT/ping.txt"
  log "latency: cold spawn (1 warm-up run discarded, then $RUNS)"
  local C="$ROOT/home-cold"; rm -rf "$C"; write_config "$C"; install_auth "$C"; new_work "$WORK"
  for i in $(seq 0 "$RUNS"); do
    timeout 90 $AS fresh --codex-home "$C" --cwd "$WORK" "${MODEARGS[@]}" --prompt-file "$ROOT/ping.txt" \
      > "$ROOT/lat.tmp" 2>/dev/null; [ "$i" -gt 0 ] && cp "$ROOT/lat.tmp" "$OUT/lat-appserver_cold-$i.json"
    timeout 90 $MM fresh --codex-home "$C" --cwd "$WORK" "${MODEARGS[@]}" --prompt-file "$ROOT/ping.txt" \
      > "$ROOT/lat.tmp" 2>/dev/null; [ "$i" -gt 0 ] && cp "$ROOT/lat.tmp" "$OUT/lat-exec_cold-$i.json"
  done
  log "latency: resume of paused threads (fresh hand-off extraction, one thread per run)"
  restore "$HOME_DIR" "$WORK" full
  local lat; lat=$(jq -r .latency "$HANDOFF/manifest.json")
  IFS=, read -ra F <<< "$lat"
  local k=0
  while [ $k -lt ${#F[@]} ]; do
    local name=${F[$k]} i=${F[$((k+1))]} t=${F[$((k+2))]}; k=$((k+3))
    case $name in
      LA1) timeout 90 $AS resume --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" --thread "$t" \
             --continue empty-input --idle-wait 0 > "$OUT/lat-appserver_resume_p1-$i.json" 2>/dev/null ;;
      LA3) timeout 90 $AS resume --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" --thread "$t" \
             --continue empty-input --idle-wait 0 > "$OUT/lat-appserver_resume_p3-$i.json" 2>/dev/null ;;
      LE1) timeout 90 $MM resume --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" --thread "$t" \
             --prompt continue > "$OUT/lat-exec_resume_p1-$i.json" 2>/dev/null ;;
      LE3) timeout 90 $MM resume --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" --thread "$t" \
             --prompt continue > "$OUT/lat-exec_resume_p3-$i.json" 2>/dev/null ;;
    esac
  done
  stop_mock
}

# Is the first model request after a no-prompt resume the SAME model input an uninterrupted loop sends
# after its first tool result?  (mock mode only: needs the full request bodies)
stage_equiv() {
  [ "$MODE" = mock ] || { log "equiv: mock mode only"; return 0; }
  preflight; mkdir -p "$OUT"
  [ -f "$HANDOFF/manifest.json" ] || { log "no hand-off at $HANDOFF"; exit 2; }
  SPIKE_MOCK_FULL=1 start_mock
  restore "$HOME_DIR" "$WORK" full
  local P_ABS; P_ABS=$(prompt_for "$WORK")
  # uninterrupted run: requests 1..4; request 2 follows the first tool result
  timeout 90 $AS fresh --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" --prompt-file "$P_ABS" > /dev/null 2>&1
  new_work "$WORK"
  # resumed run: request 5 is the first one after resuming the paused thread with input:[]
  timeout 90 $AS resume --codex-home "$HOME_DIR" --cwd "$WORK" "${MODEARGS[@]}" --thread "$(tid dur1)" \
    --continue empty-input --idle-wait 0 > /dev/null 2>&1
  $AN diff-requests --log "$MOCKLOG" --a-seq 2 --b-seq 5 | tee "$OUT/equiv.json"
  stop_mock
}

stage_report() {
  { echo "## Environment"; echo '```'; cat "$OUT/env.json"; echo '```'; echo
    echo "## Latency (ms, mode=$MODE)"; $AN table --results "$OUT"; echo
    echo "## Verdicts"; $AN verdicts --results "$OUT"; } | tee "$OUT/REPORT.md"
}

fetch_handoff() { # $1 = base URL of the source host's `serve`
  rm -rf "$HANDOFF"; mkdir -p "$HANDOFF"
  for f in manifest.json home.tgz work.tgz env-source.json; do curl -fsS "$1/$f" -o "$HANDOFF/$f" || exit 2; done
}

cmd=${1:-all}; shift || true
case $cmd in
  source)  stage_source ;;
  serve)   cd "$HANDOFF" && log "serving $HANDOFF on :8123" && exec python3 -m http.server 8123 ;;
  dest)    [ "${1:-}" = "--fetch" ] && fetch_handoff "$2"; stage_dest ;;
  latency) [ "${1:-}" = "--fetch" ] && fetch_handoff "$2"; stage_latency ;;
  equiv)   [ "${1:-}" = "--fetch" ] && fetch_handoff "$2"; stage_equiv ;;
  report)  stage_report ;;
  all)     stage_source; stage_dest; stage_equiv; stage_latency; stage_report ;;
  *)       sed -n '2,22p' "$0"; exit 64 ;;
esac
