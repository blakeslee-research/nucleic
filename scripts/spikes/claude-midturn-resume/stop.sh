#!/usr/bin/env bash
# Stop hook: records that it fired and what the transcript looked like. It never halts anything:
# Stop only fires when the assistant has finished responding, i.e. at the END of a turn.
. "$(dirname "$0")/lib.sh"
input=$(cat)
n=$(f4_count stop)
f4_log "Stop #$n stop_hook_active=$(jq -r .stop_hook_active <<<"$input") mode=$F4_HALT_MODE"
printf '%s\t%s\n' "$(f4_now)" "$input" >> "$F4_STATE_DIR/stop.input.log"
exit 0
