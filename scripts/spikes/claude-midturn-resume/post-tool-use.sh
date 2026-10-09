#!/usr/bin/env bash
# PostToolUse hook: the step boundary. On the FIRST tool result only, apply F4_HALT_MODE.
#
#   none                  log only
#   postblock-exit2       exit 2 + stderr            (documented "block": feeds stderr to the model)
#   postblock-json        {"decision":"block",...}   (feeds `reason` to the model)
#   postcontinue-false    {"continue":false,...}     (stops the turn: result terminal_reason hook_stopped)
#   postkill              SIGKILL claude immediately
#   postkill-flushed      wait until the tool_result is in the JSONL, then SIGKILL claude
#   poststop              SIGSTOP claude immediately; driver SIGKILLs the group after the snapshot
#   poststop-flushed      wait for the JSONL flush, SIGSTOP claude; driver snapshots and SIGKILLs
#   posthold-flushed      wait for the JSONL flush, then just keep the hook running (claude blocks
#                         on it); driver snapshots and SIGKILLs. No signals sent to claude.
. "$(dirname "$0")/lib.sh"
input=$(cat)
n=$(f4_count post)
printf '%s\t%s\n' "$(f4_now)" "$input" >> "$F4_STATE_DIR/post-tool-use.input.log"
f4_log "PostToolUse #$n tool=$(jq -r .tool_name <<<"$input") mode=$F4_HALT_MODE"
[ "$n" -eq 1 ] || exit 0
tp=$(jq -r .transcript_path <<<"$input")
tuid=$(jq -r .tool_use_id <<<"$input")
# What is already on disk at the moment the hook fires?
[ -f "$tp" ] && cp "$tp" "$F4_STATE_DIR/transcript-at-post1.jsonl"
stop_self() { # SIGSTOP claude, tell the driver
  pid=$(f4_claude_pid) && { f4_log "SIGSTOP claude pid=$pid"; kill -STOP "$pid"; touch "$F4_STATE_DIR/halted"; }
  sleep 120; exit 0
}
case "$F4_HALT_MODE" in
  postblock-exit2)      echo "F4 spike: halt after first tool result" >&2; exit 2 ;;
  postblock-json)       printf '%s\n' '{"decision":"block","reason":"F4 spike: halt after first tool result"}'; exit 0 ;;
  postcontinue-false)   printf '%s\n' '{"continue":false,"stopReason":"F4 spike: halt after first tool result"}'; exit 0 ;;
  postkill)
    pid=$(f4_claude_pid) && { f4_log "SIGKILL claude pid=$pid"; kill -KILL "$pid"; }
    sleep 5; exit 0 ;;
  postkill-flushed)
    w=$(f4_wait_flushed "$tp" 5 "$tuid"); f4_log "flush wait: $w"
    cp "$tp" "$F4_STATE_DIR/transcript-at-halt.jsonl"
    pid=$(f4_claude_pid) && { f4_log "SIGKILL claude pid=$pid"; kill -KILL "$pid"; }
    sleep 5; exit 0 ;;
  poststop) stop_self ;;
  poststop-flushed)
    w=$(f4_wait_flushed "$tp" 5 "$tuid"); f4_log "flush wait: $w"
    cp "$tp" "$F4_STATE_DIR/transcript-at-halt.jsonl"
    stop_self ;;
  posthold-flushed)
    w=$(f4_wait_flushed "$tp" 5 "$tuid"); f4_log "flush wait: $w"
    cp "$tp" "$F4_STATE_DIR/transcript-at-halt.jsonl"
    touch "$F4_STATE_DIR/halted"; sleep 120; exit 0 ;;
  *) exit 0 ;;
esac
