#!/usr/bin/env bash
#
# `swift test` under a deadline, with liveness output and a post-mortem — the entry point
# `make test` uses. Takes the swift test flags as "$@".
#
# Why this exists
# ---------------
# On 2026-08-03 an agent ran, on the shared host:
#
#     swift test --build-path .build-host 2>&1 | grep -vE "^objc\[" | grep -E "Test run|✘|…" | tail -30
#
# and it produced nothing for **nine hours and eleven minutes**. A test had wedged in an
# unbounded `await Task.yield()` spin (fixed in AppStore.awaitOpenSessionSettled), but the
# stall lasted nine hours rather than nine seconds because of three properties of the
# invocation itself, none of which had anything to do with the bug:
#
#   1. `swift test` has no timeout. A wedged test blocks the run forever, and a `.serialized`
#      suite blocks every test behind it.
#   2. `| grep … | tail` discards all progress output, and `tail` emits nothing until EOF. A
#      run that is working and a run that is wedged look *byte-for-byte identical* — both are
#      a blank screen. There is no elapsed-time signal to judge by.
#   3. Nothing reports WHERE it wedged. Diagnosing it needed `ps` to find the process was
#      still alive at 127% CPU, then `sample` against the live PID to recover the stack.
#
# So this wrapper supplies exactly those three missing things: a deadline, a heartbeat that
# survives being piped through `grep`, and an automatic `sample` + hung-test report when the
# deadline trips. A wedge now costs minutes and names its culprit.
#
# It also kills the process TREE. `swiftpm-testing-helper` (the process that actually runs the
# tests) is a *child* of `swift-package`; killing the parent orphans it, and the 2026-08-03
# helper went on burning a core after its run was abandoned. Descendants are reaped explicitly.
#
# Knobs
#   NUCLEIC_TEST_TIMEOUT   seconds before the run is declared wedged (default 5400).
#                          This is the "something is broken" bound, not a tuning knob, and it
#                          has to clear the suite's *honest* wall clock or it reports a wedge on
#                          every healthy run. Measured 2026-09-02, one target at a time: every
#                          target except NucleicCoreTests finishes in under a minute
#                          (Protocol 8s, RemoteProjection 4s, MDM 16s, Hydrangea 44s, App 6s),
#                          while NucleicCoreTests alone ran past 2100s without finishing —
#                          ~2800 tests, and the bundle is throughput-bound on the main actor
#                          rather than hung. The old 1200s default predated that growth and
#                          fired on clean trees. 0 disables the deadline entirely.
#   NUCLEIC_TEST_HEARTBEAT seconds of silence before printing an "elapsed" line (default 60).
#
# Exit status: the test run's own, or 124 on timeout (matching timeout(1)).

set -uo pipefail

# Raise the soft descriptor limit for the test process. A combined root `swift test` is ONE
# long-lived process, and it legitimately holds thousands of descriptors (per-project knowledge
# SQLite files, three handles per transcript); a host_exec shell's 4864 soft limit was hit on
# 2026-10-21 and 123 later tests failed as EMFILE collateral (DarwinTestEMFILECascade). Prefer a
# generous fixed value, fall back to the hard limit, and never fail the run over it.
ulimit -n 65536 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true

timeout_s="${NUCLEIC_TEST_TIMEOUT:-5400}"
heartbeat_s="${NUCLEIC_TEST_HEARTBEAT:-60}"
report_dir="${TMPDIR:-/tmp}"
# An explicit XXXXXX template, not `mktemp -t <prefix>`: the bare-prefix form is BSD-only, and
# GNU mktemp rejects it ("too few X's in template"). This script has to run under macOS's bash
# 3.2 and under a Linux agent image, so it sticks to what both accept.
log="$(mktemp "$report_dir/nucleic-test-log.XXXXXXXX")"
status_file="$(mktemp "$report_dir/nucleic-test-rc.XXXXXXXX")"

# Every PID below `$1`, deepest first, so children are signalled before the parent that would
# otherwise re-orphan them. `pgrep -P` exists on both macOS and Linux.
descendants() {
    local parent="$1" child
    for child in $(pgrep -P "$parent" 2>/dev/null); do
        descendants "$child"
        printf '%s\n' "$child"
    done
}

# The tests started but never finished — the wedge, by elimination. swift-testing prints
# "Test foo() started." and later "Test foo() passed/failed/skipped"; a name with the first and
# no second is still running at the deadline. Usually exactly one, and it is the culprit.
#
# Both spellings of a test name have to be matched. swift-testing identifies a plain `@Test` by
# its function name (`Test foo() started.`) but a `@Test("…")` by its DISPLAY NAME, quoted and
# containing spaces (`Test "Both scheduler timers live in the node" started.`). This function
# used to match only the first form, which made it silently useless in exactly the case it
# exists for: on 2026-09-02 a display-named test wedged the bundle and the report named nothing
# at all — the same blank screen this whole wrapper was written to abolish. `Suite "…"` lines
# are excluded by the literal `Test ` prefix; a quoted name is kept with its quotes so the two
# namespaces can never collide.
unfinished_tests() {
    local started finished
    started="$(sed -nE 's/.*Test (("[^"]*")|([A-Za-z0-9_]+\(\))) started\..*/\1/p' \
        "$log" 2>/dev/null | sort -u)"
    finished="$(sed -nE 's/.*Test (("[^"]*")|([A-Za-z0-9_]+\(\))) (passed|failed|skipped).*/\1/p' \
        "$log" 2>/dev/null | sort -u)"
    comm -23 <(printf '%s\n' "$started") <(printf '%s\n' "$finished") | grep -v '^$'
}

# The run's exit status goes through a file rather than `wait "$pid"`. `wait` with an explicit
# PID is not universally implemented (hash, the agent-image shell this repo ships, rejects it),
# and the polling loop below already needs the child backgrounded — so the status is recorded
# where any shell can read it.
# The test process must never use the real data root (the installed app's own folder on a developer's
# Mac): give the run a throwaway one, unless the caller already chose a root, which is then left alone.
# Short on purpose, and NOT under `$TMPDIR`: `<root>/run/<name>.sock` has to fit the AF_UNIX
# `sun_path` cap (104 bytes with the NUL, so at most 103 characters). macOS's `$TMPDIR`
# (`/var/folders/xx/<28 chars>/T/`) alone is 49 characters, which leaves too little for the longest
# name the app derives below `run/` (`nucleic-control-opencode-canary-proxy.sock`, 42 characters).
# `/private/tmp/ndr.XXXXXX` is 23 characters, so the longest socket path is 23 + 5 + 42 = 70. On
# macOS the canonical `/private/tmp` spelling is used, so no path comparison meets the `/tmp` link;
# elsewhere (Linux) plain `/tmp`.
if [ -z "${NUCLEIC_DATA_DIR:-}" ]; then
    data_dir_parent=/tmp
    if [ -d /private/tmp ] && [ ! -L /private/tmp ]; then data_dir_parent=/private/tmp; fi
    NUCLEIC_DATA_DIR="$(mktemp -d "$data_dir_parent/ndr.XXXXXX")"
    export NUCLEIC_DATA_DIR
    trap 'rm -rf "$NUCLEIC_DATA_DIR"' EXIT
fi

{
    swift test "$@" >"$log" 2>&1
    printf '%s' "$?" >"$status_file"
} &
test_pid=$!
# Drop it from the job table so the shell doesn't print its own "Killed" notice over the
# timeout report below. `kill -0`/`kill -9` address the PID directly and are unaffected.
disown "$test_pid" 2>/dev/null || true

started_at="$(date +%s)"
last_line=0
last_output_at="$started_at"

# One foreground loop, no background children: it streams the log, so the run is visibly alive
# even through a `grep` filter, and it owns the deadline. Deliberately not a `sleep <timeout> &`
# watchdog — a long background sleep inherits this process's stdout and holds the pipe open long
# after the tests finish, which reads to the caller as yet another stall.
while kill -0 "$test_pid" 2>/dev/null; do
    now="$(date +%s)"
    total_lines="$(wc -l <"$log" 2>/dev/null || echo 0)"
    if [ "$total_lines" -gt "$last_line" ]; then
        sed -n "$((last_line + 1)),${total_lines}p" "$log"
        last_line="$total_lines"
        last_output_at="$now"
    elif [ $((now - last_output_at)) -ge "$heartbeat_s" ]; then
        # The line that makes a wedge visible. It deliberately contains the literal "Test run":
        # the house filter for these runs is `| grep -E "Test run|✘|…"`, which would drop any
        # other phrasing and leave the caller staring at the same blank screen as before. The
        # deadline is the real guarantee — this is so an operator watching live can tell the
        # difference between slow and stuck without waiting for it.
        printf 'nucleic: Test run still going — %ds elapsed, no output for %ds\n' \
            "$((now - started_at))" "$((now - last_output_at))" >&2
        last_output_at="$now"
    fi

    if [ "$timeout_s" -gt 0 ] && [ $((now - started_at)) -ge "$timeout_s" ]; then
        printf '\nnucleic: TIMEOUT — swift test exceeded %ds. Diagnosing, then killing.\n' \
            "$timeout_s" >&2

        # Post-mortem BEFORE the kill: a live wedged process still has its stacks. On macOS
        # `sample` against the test helper is what identifies the spin; this is the step that
        # took manual work last time.
        if command -v sample >/dev/null 2>&1; then
            for pid in $(descendants "$test_pid"); do
                case "$(ps -p "$pid" -o comm= 2>/dev/null)" in
                    *swiftpm-testing-helper* | *xctest*)
                        stacks="$report_dir/nucleic-test-hang-$pid.txt"
                        sample "$pid" 3 -mayDie -file "$stacks" >/dev/null 2>&1 &&
                            printf 'nucleic: stacks written to %s\n' "$stacks" >&2
                        ;;
                esac
            done
        fi

        hung="$(unfinished_tests)"
        if [ -n "$hung" ]; then
            printf 'nucleic: started but never finished (the wedge is in here):\n' >&2
            # Piped, not `printf '  %s\n' $hung`: an unquoted expansion word-splits, which would
            # print a display name like "Both scheduler timers live in the node" as six separate
            # bogus entries. One line per name, indented, whichever form the name takes.
            printf '%s\n' "$hung" | sed 's/^/  /' >&2
        fi

        # Deepest-first, so the helper cannot outlive the run the way it did last time.
        for pid in $(descendants "$test_pid"); do kill -9 "$pid" 2>/dev/null; done
        kill -9 "$test_pid" 2>/dev/null
        sed -n "$((last_line + 1)),\$p" "$log"
        printf 'nucleic: full log kept at %s\n' "$log" >&2
        rm -f "$status_file"
        exit 124
    fi

    sleep 1
done

# Whatever landed between the final poll and exit.
total_lines="$(wc -l <"$log" 2>/dev/null || echo 0)"
[ "$total_lines" -gt "$last_line" ] && sed -n "$((last_line + 1)),${total_lines}p" "$log"

status="$(cat "$status_file" 2>/dev/null)"
case "$status" in
    '' | *[!0-9]*) status=1 ;;  # killed or unreadable — never report success by accident
esac

rm -f "$log" "$status_file"
exit "$status"
