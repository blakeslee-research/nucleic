# Shared helpers for the F4 hooks. Sourced, not executed.
# Env contract (set by run-variant.sh, inherited by claude and so by every hook):
#   F4_STATE_DIR  per-run directory the hooks log into
#   F4_HALT_MODE  none | postblock-exit2 | postblock-json | postcontinue-false |
#                 postkill | poststop | prekill2
f4_now() { date +%s.%N; }
f4_count() { # f4_count <name>  -> increments and prints the new value
  local f="$F4_STATE_DIR/count.$1" n
  n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$f"; echo "$n"
}
# Walk up the process tree from this hook to the claude CLI process.
f4_claude_pid() {
  local p=$$ comm
  while [ "$p" -gt 1 ]; do
    comm=$(cat "/proc/$p/comm" 2>/dev/null)
    case "$comm" in claude|claude-code) echo "$p"; return 0;; esac
    p=$(awk '{print $4}' "/proc/$p/stat" 2>/dev/null) || return 1
    [ -n "$p" ] || return 1
  done
  return 1
}
f4_log() { printf '%s\t%s\n' "$(f4_now)" "$*" >> "$F4_STATE_DIR/hooks.log"; }
# Wait (up to $2 s) until the transcript $1 contains a tool_result for tool_use_id $3.
# Prints the seconds waited, or "timeout:<s>". Used by the *-flushed halt modes to measure how far
# the on-disk transcript lags behind the hook.
f4_wait_flushed() {
  local tp="$1" max="$2" id="$3" t0 now
  t0=$(date +%s.%N)
  while :; do
    if grep -q "\"tool_use_id\":\"$id\"" "$tp" 2>/dev/null; then
      now=$(date +%s.%N); awk -v a="$t0" -v b="$now" 'BEGIN{printf "%.3f", b-a}'; return 0
    fi
    now=$(date +%s.%N)
    if awk -v a="$t0" -v b="$now" -v m="$max" 'BEGIN{exit !(b-a>m)}'; then echo "timeout:$max"; return 1; fi
    sleep 0.005
  done
}
