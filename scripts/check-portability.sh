#!/usr/bin/env bash
# The local portability check (OPT-0.11, owner decision X-5: a script a person runs on their own
# machine; there is no CI workflow). It runs the builds and checks that nobody remembers to run, one
# PASS / FAIL / SKIPPED line per step, and exits non-zero when any step FAILS:
#
#   musl         the static linux/amd64 `nucleicd` (scripts/build-nucleicd-linux.sh)   Linux, Swift 6.3.3
#   ios          the iOS compile of ios/NucleicRemote (xcodebuild, no signing)           macOS, Xcode
#   purity       tools/hydrangea-purity/check.py, compared with the committed baseline  python3
#   surface      tools/hydrangea-purity/check.py --surface                               python3
#   convergence  tools/hydrangea-convergence/check.py (what `make check-convergence` runs)  python3
#   parity       scripts/check-resolved-parity.py (report only: it never fails the run)  python3
#
# Run `scripts/check-portability.sh --list` for the details of each step.
#
# Safety, so that it can be run on a developer's machine:
#  - every step has its own hard time limit, enforced by a watchdog that ends the step's whole
#    process group (TERM, then KILL after 5 s); nothing is left running in the background;
#  - build steps work on a COPY of the working tree (tracked files, plus untracked ones that are not
#    ignored) inside one scratch folder under $TMPDIR (or PORTABILITY_SCRATCH), so the checkout, its
#    .build folders and its Package.resolved files are never written; the scratch folder is removed
#    when the script ends (also on Ctrl-C), unless --keep is given;
#  - the musl step does what scripts/build-nucleicd-linux.sh does: the pinned Static Linux SDK and a
#    static SQLite are installed into the user's ~/.swiftpm/swift-sdks (SwiftPM takes that folder from
#    the account's home, not from $HOME, so it cannot be redirected) and STAY there, so a second run
#    skips the download. That FIRST-TIME download and install happens only with an explicit opt-in
#    (--install-sdk, or PORTABILITY_INSTALL_SDK=1); without it the step is SKIPPED and says what it
#    would download and where it would put it. Nothing is installed with a package manager (a missing
#    curl, unzip, clang, ar or tar is a SKIP, not an apt-get); the iOS step uses the user's Xcode
#    caches, as any xcodebuild run does;
#  - the app's data (Application Support/Nucleic, the control base, any session home) is never read
#    or written: no step opens anything outside the checkout, the scratch folder and the toolchain
#    folders named above (~/.swiftpm, Xcode and SwiftPM caches);
#  - the logs of every step are kept in ONE folder that is printed at the start and at the end.
#
# A run in which no step passed (every step SKIPPED, or none selected) is a FAILURE (exit 1): a check
# that checked nothing must not look green. Exit codes: 0 all selected steps that ran passed and at
# least one ran; 1 a step failed or none ran; 2 a usage error (unknown or empty --only / --skip).
#
# Usage: scripts/check-portability.sh [--list] [--only a,b] [--skip a,b] [--install-sdk] [--keep] [--help]
# Environment: PORTABILITY_INSTALL_SDK=1 (same as --install-sdk), PORTABILITY_SCRATCH (scratch parent, default $TMPDIR or /tmp), PORTABILITY_LOG_DIR
#   (parent of the log folder), PORTABILITY_TIMEOUT_<STEP> (seconds, STEP in upper case, for
#   example PORTABILITY_TIMEOUT_MUSL=14400), PORTABILITY_MIN_GIB_MUSL / PORTABILITY_MIN_GIB_IOS
#   (free disk the build needs).
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd -P)"
STEPS="musl ios purity surface convergence parity"

# Known, pre-existing purity debt (opt-0.11 report): the ONLY unclassified hits the purity step
# tolerates. They predate the baseline and are not in it. One line each:
#   <path> stem=<stem> kind=<kind> declaration=<declaration> token='<token>' ## <reason>
# (the line and column check.py prints are not part of the key, so an edit that moves a hit does not
# matter; the same key may be listed once per occurrence). Any unclassified hit that is not listed
# FAILS the step, whatever the count; a listed hit that no longer occurs prints a note asking to remove
# its line (not a failure). Source: `check.py --mode warn` on the commit that added the step.
known_unclassified() {
  cat <<'KNOWN'
hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift stem=autoship kind=identifier declaration=activityFinished token='autoshipShipped' ## NoteEvent member `autoshipShipped` (a product-feature name in the protocol) in activityFinished (line 638, 1 of 3); pre-existing, neither baselined nor renamed
hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift stem=autoship kind=identifier declaration=activityFinished token='autoshipShipped' ## NoteEvent member `autoshipShipped` (a product-feature name in the protocol) in activityFinished (line 641, 2 of 3)
hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift stem=autoship kind=identifier declaration=activityFinished token='autoshipShipped' ## NoteEvent member `autoshipShipped` (a product-feature name in the protocol) in activityFinished (line 641, 3 of 3)
hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift stem=autoship kind=identifier declaration=settled token='autoshipShipped' ## NoteEvent member `autoshipShipped` (a product-feature name in the protocol) in settled (line 657, 1 of 4)
hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift stem=autoship kind=identifier declaration=settled token='autoshipShipped' ## NoteEvent member `autoshipShipped` (a product-feature name in the protocol) in settled (line 657, 2 of 4)
hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift stem=autoship kind=identifier declaration=settled token='autoshipShipped' ## NoteEvent member `autoshipShipped` (a product-feature name in the protocol) in settled (line 662, 3 of 4)
hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift stem=autoship kind=identifier declaration=settled token='autoshipShipped' ## NoteEvent member `autoshipShipped` (a product-feature name in the protocol) in settled (line 662, 4 of 4)
hydrangea/Sources/HydrangeaProtocol/Drills/HydrangeaDrillScenario.swift stem=autoship kind=identifier declaration=autoship token='autoship' ## case `autoship` of the drill scenario Kind enum (line 111); pre-existing drill vocabulary, neither baselined nor renamed
KNOWN
}

default_limit() {
  case "$1" in
    musl) echo 7200 ;;
    ios) echo 2400 ;;
    purity|surface|convergence) echo 300 ;;
    parity) echo 120 ;;
  esac
}

describe_step() {
  case "$1" in
    musl) echo "static musl nucleicd (scripts/build-nucleicd-linux.sh) | runs on: Linux with Swift $(swift_version_pin) | needs: swift, clang, curl, unzip, tar, ar, ~25 GiB free disk; FIRST RUN ONLY with --install-sdk (or PORTABILITY_INSTALL_SDK=1): downloads the ~300 MB Static Linux SDK and the SQLite amalgamation (~3 MB) and installs them into ~/.swiftpm/swift-sdks, where they stay; without the opt-in and without the SDK the step is SKIPPED" ;;
    ios) echo "iOS compile of ios/NucleicRemote (xcodebuild, CODE_SIGNING_ALLOWED=NO) | runs on: macOS | needs: Xcode (xcodebuild), network for the first package fetch, ~10 GiB free disk" ;;
    purity) echo "purity gate, default (warn) mode, plus: no UNCLASSIFIED hit outside the $(known_unclassified | wc -l | tr -d ' ') listed known ones (compared as a set, not a count) and no stale baseline row | runs on: anywhere | needs: python3" ;;
    surface) echo "purity --surface (SPI and public-surface growth gate) | runs on: anywhere | needs: python3" ;;
    convergence) echo "twin-file convergence (make check-convergence) | runs on: anywhere | needs: python3" ;;
    parity) echo "Package.resolved parity report (report only; never fails) | runs on: anywhere | needs: python3" ;;
  esac
}

swift_version_pin() {
  sed -n 's/^SWIFT_VERSION="\(.*\)"$/\1/p' "$ROOT/scripts/build-nucleicd-linux.sh" 2>/dev/null | head -1
}

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

# ---------------------------------------------------------------------------------------------
# arguments
# ---------------------------------------------------------------------------------------------
ONLY=""
SKIP=""
ONLY_GIVEN=0
SKIP_GIVEN=0
KEEP=0
LIST=0
INSTALL_SDK=0
case "${PORTABILITY_INSTALL_SDK:-}" in 1|yes|true) INSTALL_SDK=1 ;; esac
while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST=1 ;;
    --only) shift; [ $# -gt 0 ] || { echo "error: --only needs a comma-separated step list" >&2; exit 2; }; ONLY="$1"; ONLY_GIVEN=1 ;;
    --only=*) ONLY="${1#--only=}"; ONLY_GIVEN=1 ;;
    --skip) shift; [ $# -gt 0 ] || { echo "error: --skip needs a comma-separated step list" >&2; exit 2; }; SKIP="$1"; SKIP_GIVEN=1 ;;
    --skip=*) SKIP="${1#--skip=}"; SKIP_GIVEN=1 ;;
    --install-sdk) INSTALL_SDK=1 ;;
    --keep) KEEP=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument '$1' (see --help)" >&2; exit 2 ;;
  esac
  shift
done

valid_step() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
# Split the lists WITHOUT filename globbing (a name such as 'i*' must stay a name, not match a folder
# of the current directory), and refuse unknown names and empty selections: a selection that selects
# nothing is a usage error (exit 2), never a silent zero-step run.
set -f
for which in only skip; do
  if [ "$which" = only ]; then list="$ONLY"; given="$ONLY_GIVEN"; else list="$SKIP"; given="$SKIP_GIVEN"; fi
  [ "$given" = 1 ] || continue
  named=0
  old_ifs=$IFS; IFS=,
  for name in $list; do
    [ -n "$name" ] || continue
    valid_step "$name" || { IFS=$old_ifs; echo "error: unknown step '$name' in --$which (steps: $STEPS)" >&2; exit 2; }
    named=$((named + 1))
  done
  IFS=$old_ifs
  [ "$named" -gt 0 ] || { echo "error: --$which names no step (steps: $STEPS)" >&2; exit 2; }
done
set +f

in_list() { # in_list <step> <comma list>
  case ",$2," in *",$1,"*) return 0 ;; esac
  return 1
}

in_list_or_all() { # a step is selected when --only is absent or names it, and --skip does not name it
  if [ "$ONLY_GIVEN" = 1 ] && ! in_list "$1" "$ONLY"; then return 1; fi
  return 0
}
SELECTED=0
for step in $STEPS; do in_list_or_all "$step" && ! in_list "$step" "$SKIP" && SELECTED=$((SELECTED + 1)); done
if [ "$LIST" != 1 ] && [ "$SELECTED" -eq 0 ]; then
  echo "error: --only and --skip together leave no step to run (steps: $STEPS)" >&2
  exit 2
fi

if [ "$LIST" = 1 ]; then
  for step in $STEPS; do
    printf '%-12s limit %5ss  %s\n' "$step" "$(default_limit "$step")" "$(describe_step "$step")"
  done
  exit 0
fi

# ---------------------------------------------------------------------------------------------
# scratch, logs, cleanup
# ---------------------------------------------------------------------------------------------
parent="${PORTABILITY_SCRATCH:-${TMPDIR:-/tmp}}"
while [ "${parent%/}" != "$parent" ] && [ "$parent" != / ]; do parent="${parent%/}"; done
[ -d "$parent" ] || { echo "error: scratch parent '$parent' is not a folder" >&2; exit 2; }
parent="$(cd "$parent" && pwd -P)"
[ "$parent" != / ] || { echo "error: the scratch parent must not be the filesystem root '/' (set PORTABILITY_SCRATCH or TMPDIR to a folder of your own)" >&2; exit 2; }
case "$parent/" in
  "$ROOT"/*) echo "error: the scratch folder must be outside the checkout ($parent is inside $ROOT)" >&2; exit 2 ;;
esac
SCRATCH="$(mktemp -d "$parent/nucleic-portability.XXXXXX")" || { echo "error: cannot create the scratch folder" >&2; exit 2; }
case "$(basename "$SCRATCH")" in nucleic-portability.*) ;; *) echo "error: unexpected scratch name" >&2; exit 2 ;; esac

log_parent="${PORTABILITY_LOG_DIR:-${TMPDIR:-/tmp}/nucleic-portability-logs}"
LOGS="$log_parent/$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$LOGS" || { echo "error: cannot create the log folder $LOGS" >&2; rm -rf "$SCRATCH"; exit 2; }

CHILD_PID=""
WATCHDOG_PID=""
cleanup() {
  trap '' INT TERM
  # The step's whole process GROUP, also when its leader has already exited but a grandchild lives on.
  if [ -n "$CHILD_PID" ] && { kill -0 -- "-$CHILD_PID" 2>/dev/null || kill -0 "$CHILD_PID" 2>/dev/null; }; then
    kill -TERM -- "-$CHILD_PID" 2>/dev/null || kill -TERM "$CHILD_PID" 2>/dev/null
    sleep 1
    kill -KILL -- "-$CHILD_PID" 2>/dev/null || true
  fi
  [ -z "$WATCHDOG_PID" ] || kill "$WATCHDOG_PID" 2>/dev/null
  if [ "$KEEP" = 1 ]; then
    echo "scratch kept: $SCRATCH"
  else
    chmod -R u+w "$SCRATCH" 2>/dev/null
    rm -rf "$SCRATCH"
  fi
}
trap cleanup EXIT
trap 'echo; echo "interrupted"; exit 130' INT TERM

echo "portability check: repo $ROOT"
echo "  scratch (removed afterwards): $SCRATCH"
echo "  logs: $LOGS"

# ---------------------------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------------------------
now() { date +%s; }

free_gib() { # free_gib <dir>: whole GiB available on the volume of <dir>
  df -Pk "$1" 2>/dev/null | awk 'NR==2 { printf "%d", $4 / 1048576 }'
}

python_problem() { # prints the reason and returns 0 when python3 cannot be used
  if ! command -v python3 >/dev/null 2>&1; then echo "python3 is not installed"; return 0; fi
  out="$(python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 3)' 2>&1)"
  rc=$?
  if [ $rc -eq 3 ]; then echo "python3 is older than 3.9"; return 0; fi
  if [ $rc -ne 0 ]; then echo "python3 cannot run here ($(printf '%s' "$out" | head -1 | cut -c1-120))"; return 0; fi
  return 1
}

# run_limited <seconds> <logfile> <command...>: run in its own process group with a watchdog that
# ends the whole group after <seconds>. Sets RC (124 on a timeout). The watchdog polls once a second
# and leaves as soon as the command is gone, so no sleeper outlives the call.
run_limited() {
  local limit="$1" log="$2"
  shift 2
  RC=0
  local flag="$SCRATCH/.timeout.$$.$RANDOM"
  set -m
  "$@" >>"$log" 2>&1 </dev/null &
  CHILD_PID=$!
  set +m
  (
    waited=0
    while kill -0 "$CHILD_PID" 2>/dev/null; do
      if [ "$waited" -ge "$limit" ]; then
        : >"$flag"
        kill -TERM -- "-$CHILD_PID" 2>/dev/null || kill -TERM "$CHILD_PID" 2>/dev/null
        sleep 5
        kill -KILL -- "-$CHILD_PID" 2>/dev/null || kill -KILL "$CHILD_PID" 2>/dev/null
        break
      fi
      sleep 1
      waited=$((waited + 1))
    done
  ) &
  WATCHDOG_PID=$!
  wait "$CHILD_PID" 2>/dev/null
  RC=$?
  wait "$WATCHDOG_PID" 2>/dev/null
  WATCHDOG_PID=""
  # A grandchild that outlived the step's leader is still in the step's group: end it too.
  if kill -0 -- "-$CHILD_PID" 2>/dev/null; then
    kill -TERM -- "-$CHILD_PID" 2>/dev/null
    sleep 1
    kill -KILL -- "-$CHILD_PID" 2>/dev/null
  fi
  CHILD_PID=""
  if [ -e "$flag" ]; then rm -f "$flag"; RC=124; fi
}

pipe_ok() { # pipe_ok <status...>: every stage of the pipeline that just ran exited 0 (bash 3.2: no pipefail needed)
  local status
  for status in "$@"; do [ "$status" -eq 0 ] || return 1; done
  return 0
}

# prepare_tree: a copy of the working tree (tracked + untracked-not-ignored files that still exist)
# at $SCRATCH/tree, made once. Echoes nothing; returns non-zero on failure.
prepare_tree() {
  [ -d "$SCRATCH/tree" ] && return 0
  mkdir -p "$SCRATCH/tree" || return 1
  if ! ( cd "$ROOT" && git ls-files -z --cached --others --exclude-standard ) >"$SCRATCH/files0" 2>/dev/null; then
    # Not a git checkout (an exported tree) or git is unusable: copy everything but build products.
    echo "note: git ls-files is unavailable here; copying the folder without .git and .build"
    ( cd "$ROOT" && tar -cf - --exclude=.git --exclude=.build . ) | ( cd "$SCRATCH/tree" && tar -xf - )
    pipe_ok "${PIPESTATUS[@]}" || return 1
    rm -f "$SCRATCH/files0"
    return 0
  fi
  : >"$SCRATCH/files0.present"
  while IFS= read -r -d '' path; do
    if [ -e "$ROOT/$path" ] || [ -L "$ROOT/$path" ]; then printf '%s\0' "$path" >>"$SCRATCH/files0.present"; fi
  done <"$SCRATCH/files0"
  ( cd "$ROOT" && tar -cf - --null -T "$SCRATCH/files0.present" ) | ( cd "$SCRATCH/tree" && tar -xf - )
  pipe_ok "${PIPESTATUS[@]}" || return 1
  rm -f "$SCRATCH/files0" "$SCRATCH/files0.present"
}

NPASS=0
NFAIL=0
NSKIP=0
SUMMARY=""
record() { # record <step> <PASS|FAIL|SKIPPED> <seconds> <note>
  local step="$1" status="$2" secs="$3" note="$4"
  printf '%-8s %-12s %5ss  %s\n' "$status" "$step" "$secs" "$note"
  SUMMARY="$SUMMARY$(printf '%-8s %-12s %s' "$status" "$step" "$note")
"
  case "$status" in PASS) NPASS=$((NPASS + 1)) ;; FAIL) NFAIL=$((NFAIL + 1)) ;; *) NSKIP=$((NSKIP + 1)) ;; esac
}
skip() { record "$1" SKIPPED 0 "$2"; }
tail_log() { echo "    --- last lines of $1 ---"; tail -n 15 "$1" | sed 's/^/    /'; }

limit_for() { # limit_for <step>: the override or the default
  local var="PORTABILITY_TIMEOUT_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  eval "local v=\${$var:-}"
  case "$v" in ''|*[!0-9]*) default_limit "$1" ;; *) echo "$v" ;; esac
}

# ---------------------------------------------------------------------------------------------
# the steps. Each one decides SKIPPED (with the reason) before it starts anything.
# ---------------------------------------------------------------------------------------------
step_musl() {
  local log="$LOGS/musl.log" limit start pin need free toolchain
  pin="$(swift_version_pin)"
  [ "$(uname -s)" = Linux ] || { skip musl "needs a Linux host: scripts/build-nucleicd-linux.sh installs the Static Linux SDK of the open-source Swift $pin toolchain (its header says to run it inside swift:6.3-bookworm); on $(uname -s) use a Linux container"; return; }
  command -v swift >/dev/null 2>&1 || { skip musl "swift is not installed (need Swift $pin)"; return; }
  toolchain="$(swift --version 2>/dev/null | head -1)"
  case "$toolchain" in *"$pin"*) ;; *) skip musl "needs Swift $pin (the Static Linux SDK is toolchain-locked); have: $toolchain"; return ;; esac
  local missing=""
  for tool in curl unzip clang tar ar; do command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"; done
  [ -z "$missing" ] || { skip musl "missing tools:$missing (the build script would install some of them with apt-get, which this check never does)"; return; }
  need="${PORTABILITY_MIN_GIB_MUSL:-25}"
  free="$(free_gib "$SCRATCH")"
  [ "${free:-0}" -ge "$need" ] || { skip musl "needs $need GiB free in the scratch folder's volume, has ${free:-0} (point PORTABILITY_SCRATCH at a bigger volume)"; return; }
  # First-time download and install: only with an explicit opt-in. The SDK is installed when SwiftPM
  # lists no static-linux bundle of the pinned version; the SQLite library is built into its sysroot
  # when the sysroot has no libsqlite3.a. Both stay in ~/.swiftpm/swift-sdks afterwards.
  if [ "$INSTALL_SDK" != 1 ]; then
    local bundle sysroot settings sdk_missing=0 sqlite_missing=0
    bundle="$(sed -n 's/^SDK_BUNDLE_VERSION="\(.*\)"$/\1/p' "$ROOT/scripts/build-nucleicd-linux.sh" 2>/dev/null | head -1)"
    swift sdk list 2>/dev/null | grep -q "static-linux-${bundle:-0.1.0}" || sdk_missing=1
    if [ "$sdk_missing" = 0 ]; then
      settings="$(find "$HOME/.swiftpm/swift-sdks" -name SDKSettings.json -path '*x86_64*' 2>/dev/null | head -1)"
      sysroot="$(dirname "${settings:-/nonexistent/x}")"
      [ -f "$sysroot/usr/lib/libsqlite3.a" ] || sqlite_missing=1
    fi
    if [ "$sdk_missing" = 1 ] || [ "$sqlite_missing" = 1 ]; then
      local what=""
      [ "$sdk_missing" = 0 ] || what="the Swift Static Linux SDK ${bundle:-0.1.0} for Swift $pin (about 300 MB, from download.swift.org, checksum-verified) would be installed into $HOME/.swiftpm/swift-sdks, and "
      skip musl "first run needs a download and install that was not asked for: ${what}the SQLite amalgamation (about 3 MB, from sqlite.org, not checksum-verified) would be downloaded and compiled into the SDK's sysroot under $HOME/.swiftpm/swift-sdks; both stay there for later runs. To allow it, run again with --install-sdk (or PORTABILITY_INSTALL_SDK=1, e.g. make check-portability ARGS=--install-sdk)"
      return
    fi
  fi
  limit="$(limit_for musl)"
  start="$(now)"
  prepare_tree >>"$log" 2>&1 || { record musl FAIL "$(($(now) - start))" "cannot copy the working tree; log: $log"; return; }
  mkdir -p "$SCRATCH/musl/tmp" "$SCRATCH/musl/build"
  # The real HOME stays: the build script finds the SDK sysroot under ~/.swiftpm, where SwiftPM installs it.
  run_limited "$limit" "$log" env -i PATH="$PATH" HOME="$HOME" TMPDIR="$SCRATCH/musl/tmp" \
    NUCLEICD_SCRATCH="$SCRATCH/musl/build" bash -c 'cd "$1" && exec bash scripts/build-nucleicd-linux.sh' _ "$SCRATCH/tree"
  local secs=$(($(now) - start))
  if [ "$RC" -eq 124 ]; then record musl FAIL "$secs" "time limit ${limit}s reached; log: $log"; return; fi
  if [ "$RC" -ne 0 ]; then record musl FAIL "$secs" "exit $RC; log: $log"; tail_log "$log"; return; fi
  local binary="$SCRATCH/musl/build/x86_64-swift-linux-musl/release/nucleicd"
  [ -x "$binary" ] || { record musl FAIL "$secs" "the build ended without $binary; log: $log"; return; }
  if command -v readelf >/dev/null 2>&1 && readelf -l "$binary" 2>/dev/null | grep -q 'INTERP'; then
    record musl FAIL "$secs" "the binary is dynamically linked (has an interpreter); log: $log"; return
  fi
  record musl PASS "$secs" "static nucleicd built ($(wc -c <"$binary" | tr -d ' ') bytes, removed with the scratch folder); log: $log"
}

step_ios() {
  local log="$LOGS/ios.log" limit start need free
  [ "$(uname -s)" = Darwin ] || { skip ios "needs macOS with Xcode (xcodebuild); this is $(uname -s)"; return; }
  local dev="${DEVELOPER_DIR:-}"
  [ -n "$dev" ] || { [ -d /Applications/Xcode.app/Contents/Developer ] && dev=/Applications/Xcode.app/Contents/Developer; }
  if [ -n "$dev" ]; then export DEVELOPER_DIR="$dev"; fi
  command -v xcodebuild >/dev/null 2>&1 || { skip ios "xcodebuild is not available (install Xcode)"; return; }
  xcodebuild -version >/dev/null 2>&1 || { skip ios "xcodebuild cannot run (is the Xcode license accepted? try: sudo xcodebuild -license)"; return; }
  need="${PORTABILITY_MIN_GIB_IOS:-10}"
  free="$(free_gib "$SCRATCH")"
  [ "${free:-0}" -ge "$need" ] || { skip ios "needs $need GiB free in the scratch folder's volume, has ${free:-0}"; return; }
  limit="$(limit_for ios)"
  start="$(now)"
  prepare_tree >>"$log" 2>&1 || { record ios FAIL "$(($(now) - start))" "cannot copy the working tree; log: $log"; return; }
  mkdir -p "$SCRATCH/ios/tmp"
  # A clean environment (no stale GIT_* or proxy settings from the calling shell); the real HOME stays
  # so that Xcode and SwiftPM use their usual caches.
  run_limited "$limit" "$log" env -i PATH="$PATH" HOME="$HOME" TMPDIR="$SCRATCH/ios/tmp" ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} \
    xcodebuild -project "$SCRATCH/tree/ios/NucleicRemote/NucleicRemote.xcodeproj" -scheme NucleicRemote \
    -destination 'generic/platform=iOS' -derivedDataPath "$SCRATCH/ios/dd" CODE_SIGNING_ALLOWED=NO build
  local secs=$(($(now) - start))
  if [ "$RC" -eq 124 ]; then record ios FAIL "$secs" "time limit ${limit}s reached; log: $log"; return; fi
  if [ "$RC" -ne 0 ] || ! grep -q 'BUILD SUCCEEDED' "$log"; then record ios FAIL "$secs" "exit $RC, no BUILD SUCCEEDED; log: $log"; tail_log "$log"; return; fi
  record ios PASS "$secs" "BUILD SUCCEEDED (generic/platform=iOS, unsigned); log: $log"
}

python_step() { # python_step <id>: returns 1 (after recording SKIPPED) when python3 cannot be used
  local id="$1"
  local why
  if why="$(python_problem)"; then skip "$id" "$why"; return 1; fi
  return 0
}

step_purity() {
  local log="$LOGS/purity.log" start limit
  python_step purity || return
  limit="$(limit_for purity)"; start="$(now)"
  run_limited "$limit" "$log" env PYTHONDONTWRITEBYTECODE=1 python3 -B "$ROOT/tools/hydrangea-purity/check.py" --mode warn
  local secs=$(($(now) - start))
  if [ "$RC" -eq 124 ]; then record purity FAIL "$secs" "time limit ${limit}s reached; log: $log"; return; fi
  if [ "$RC" -ne 0 ]; then record purity FAIL "$secs" "check.py exit $RC; log: $log"; tail_log "$log"; return; fi
  local line unclassified stale hits_n
  line="$(grep '^SUMMARY ' "$log" | tail -1)"
  [ -n "$line" ] || { record purity FAIL "$secs" "no SUMMARY line in the output (the tool's output changed?); log: $log"; return; }
  unclassified="$(printf '%s' "$line" | sed -n 's/.* UNCLASSIFIED=\([0-9][0-9]*\)\( .*\)\{0,1\}$/\1/p')"
  stale="$(printf '%s' "$line" | sed -n 's/.* stale=\([0-9][0-9]*\)\( .*\)\{0,1\}$/\1/p')"
  if [ -z "$unclassified" ] || [ -z "$stale" ]; then
    record purity FAIL "$secs" "cannot read UNCLASSIFIED= and stale= from the summary line ($line); the tool's output changed? log: $log"
    return
  fi
  # The unclassified hits as a SET: one key per hit (path, stem, kind, declaration, token; the line
  # and column are dropped), compared with the explicit list of known ones, whatever the count.
  local hits="$SCRATCH/purity.hits" known="$SCRATCH/purity.known" newhits="$SCRATCH/purity.new" gone="$SCRATCH/purity.gone"
  grep ' UNCLASSIFIED stem=' "$log" \
    | sed -e 's/^\(.*\):[0-9][0-9]*:[0-9][0-9]*: UNCLASSIFIED /\1 /' -e 's/ [^ ]* not present in baseline.*$//' \
    | LC_ALL=C sort >"$hits"
  known_unclassified | sed 's/ ## .*$//' | LC_ALL=C sort >"$known"
  hits_n="$(wc -l <"$hits" | tr -d ' ')"
  if [ "$hits_n" != "$unclassified" ]; then
    record purity FAIL "$secs" "the summary says UNCLASSIFIED=$unclassified but $hits_n hit lines could be read (the tool's output changed?); log: $log"
    return
  fi
  LC_ALL=C comm -23 "$hits" "$known" >"$newhits"
  LC_ALL=C comm -13 "$hits" "$known" >"$gone"
  if [ -s "$newhits" ]; then
    record purity FAIL "$secs" "NEW unclassified hit(s) outside the known list (add a reviewed baseline row, or remove the hit); log: $log"
    echo "    (hits not in the known list of $(wc -l <"$known" | tr -d ' '); line and column omitted)"
    head -20 "$newhits" | cut -c1-220 | sed 's/^/    /'
    return
  fi
  if [ "$stale" != 0 ]; then record purity FAIL "$secs" "stale baseline rows: $stale (delete the rows of hits that are gone); log: $log"; return; fi
  local note="no new hit ($line)"
  if [ -s "$gone" ]; then
    note="$note; NOTE: $(wc -l <"$gone" | tr -d ' ') known hit(s) no longer occur: remove them from known_unclassified in scripts/check-portability.sh"
    sed 's/^/    NOTE no longer occurs: /' "$gone" | cut -c1-220
  fi
  record purity PASS "$secs" "$note"
}

step_surface() {
  local log="$LOGS/surface.log" start limit
  python_step surface || return
  limit="$(limit_for surface)"; start="$(now)"
  run_limited "$limit" "$log" env PYTHONDONTWRITEBYTECODE=1 python3 -B "$ROOT/tools/hydrangea-purity/check.py" --surface
  local secs=$(($(now) - start))
  if [ "$RC" -eq 124 ]; then record surface FAIL "$secs" "time limit ${limit}s reached; log: $log"; return; fi
  if [ "$RC" -ne 0 ]; then record surface FAIL "$secs" "exit $RC; log: $log"; tail_log "$log"; return; fi
  record surface PASS "$secs" "$(grep -m1 '^PASS surface' "$log" || echo "check.py --surface exit 0"); log: $log"
}

step_convergence() {
  local log="$LOGS/convergence.log" start limit
  python_step convergence || return
  limit="$(limit_for convergence)"; start="$(now)"
  run_limited "$limit" "$log" env PYTHONDONTWRITEBYTECODE=1 python3 -B "$ROOT/tools/hydrangea-convergence/check.py"
  local secs=$(($(now) - start))
  if [ "$RC" -eq 124 ]; then record convergence FAIL "$secs" "time limit ${limit}s reached; log: $log"; return; fi
  if [ "$RC" -ne 0 ]; then record convergence FAIL "$secs" "exit $RC; log: $log"; tail_log "$log"; return; fi
  record convergence PASS "$secs" "$(grep '^SUMMARY' "$log" | tail -1); log: $log"
}

step_parity() {
  local log="$LOGS/parity.log" start limit
  python_step parity || return
  limit="$(limit_for parity)"; start="$(now)"
  run_limited "$limit" "$log" env PYTHONDONTWRITEBYTECODE=1 python3 -B "$ROOT/scripts/check-resolved-parity.py"
  local secs=$(($(now) - start))
  if [ "$RC" -eq 124 ]; then record parity FAIL "$secs" "time limit ${limit}s reached; log: $log"; return; fi
  if [ "$RC" -ne 0 ]; then record parity FAIL "$secs" "the report could not be made (exit $RC); log: $log"; tail_log "$log"; return; fi
  record parity PASS "$secs" "report only: $(grep '^PARITY' "$log" | tail -1); list: $log"
}

# ---------------------------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------------------------
cd "$ROOT" || exit 2
for step in $STEPS; do
  in_list_or_all "$step" || continue
  if in_list "$step" "$SKIP"; then skip "$step" "skipped with --skip"; continue; fi
  "step_$step"
done

echo
echo "SUMMARY: $NPASS passed, $NFAIL failed, $NSKIP skipped"
printf '%s' "$SUMMARY" | sed 's/^/  /'
echo "logs: $LOGS"
[ "$KEEP" = 1 ] || echo "scratch folder removed"
[ "$NFAIL" -eq 0 ] || exit 1
if [ "$NPASS" -eq 0 ]; then
  echo "FAIL: no step ran ($NPASS passed, $NSKIP skipped): a check that checked nothing is not a pass" >&2
  exit 1
fi
exit 0
