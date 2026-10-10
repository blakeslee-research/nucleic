#!/usr/bin/env bash
# PreToolUse hook. Modes (F4_HALT_MODE):
#   predefer1 / predefer2  return permissionDecision "defer" for the 1st / 2nd tool call. This is
#                          Claude Code's documented -p pause point: the process exits with
#                          stop_reason "tool_deferred" and the pending tool_use stays in the transcript.
#                          On resume (F4_HALT_MODE=none) the same hook fires again and allows it.
#   prekill2               SIGKILL claude just BEFORE the 2nd tool executes.
#   deferall               defer every tool call not yet listed in $F4_ALLOW_FILE (see run-variant.sh step)
#   rewrite              (resume side) allow + updatedInput, replacing the F4_REWRITE_FROM path
#                          prefix with F4_REWRITE_TO in tool_input.file_path.
#   anything else          log only.
. "$(dirname "$0")/lib.sh"
input=$(cat)
n=$(f4_count pre)
f4_log "PreToolUse #$n tool=$(jq -r .tool_name <<<"$input") id=$(jq -r .tool_use_id <<<"$input") mode=$F4_HALT_MODE"
printf '%s\t%s\n' "$(f4_now)" "$input" >> "$F4_STATE_DIR/pre-tool-use.input.log"
tp=$(jq -r .transcript_path <<<"$input")
if [ "$F4_HALT_MODE" = rewrite ] && [ -n "${F4_REWRITE_FROM:-}" ]; then
  # Resume-side: re-point absolute paths recorded on the old host at this host's cwd.
  upd=$(jq -c --arg f "$F4_REWRITE_FROM" --arg t "$F4_REWRITE_TO" \
    '.tool_input | if .file_path then .file_path |= (if startswith($f) then $t + .[($f|length):] else . end) else . end' <<<"$input")
  f4_log "rewrite updatedInput=$upd"
  jq -nc --argjson u "$upd" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"allow",updatedInput:$u}}'
  exit 0
fi
if [ "$F4_HALT_MODE" = deferall ]; then
  # Step-per-resume adapter loop: defer every tool call until the driver has put its id in the
  # allow file (F4_ALLOW_FILE), then let it through on the re-fired hook after --resume.
  id=$(jq -r .tool_use_id <<<"$input")
  if grep -qx "$id" "$F4_ALLOW_FILE" 2>/dev/null; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'
  else
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"defer","permissionDecisionReason":"F4 spike: step boundary"}}'
  fi
  exit 0
fi
case "$F4_HALT_MODE:$n" in
  predefer1:1|predefer2:2)
    [ -f "$tp" ] && cp "$tp" "$F4_STATE_DIR/transcript-at-defer.jsonl"
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"defer","permissionDecisionReason":"F4 spike: pause at step boundary"}}'
    exit 0 ;;
  prekill2:2)
    [ -f "$tp" ] && cp "$tp" "$F4_STATE_DIR/transcript-at-pre2.jsonl"
    pid=$(f4_claude_pid) && { f4_log "SIGKILL claude pid=$pid"; kill -KILL "$pid"; }
    sleep 5 ;;
esac
exit 0
