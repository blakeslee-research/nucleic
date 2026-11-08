#!/usr/bin/env bash
# B9 two-Mac session-mirror drill (W3/W4 acceptance): hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md.
#
#   scripts/drills/mirror-drill.sh --owner atlas --mirror octopus --session <id> --tree <abs path> [options]
#
# Drives the drill from outside the app: it edits the owner's worktree over ssh, polls the mirror's
# tree hash for convergence, and reads laneResets=, `large frame: laneFrame` and backup directories
# out of each Mac's unified log and filesystem. Steps that need the app's UI print the exact action
# and wait for Enter (unless --assume-done). Every step prints PASS/FAIL/SKIP with evidence; the
# script exits 1 on the first FAIL. Needs bash, ssh (BatchMode), python3 and git on both Macs.
# Never run it unattended: it edits one file (.mirror-drill-*.txt) in the session worktree.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
HELPER="$HERE/mirror_drill_report.py"
DOMAIN="xyz.blakeslee.nucleic.desktop.canary"
SWITCH_KEY="nucleic.convergence.sessionMirrors"

usage() {
  cat <<'USAGE'
Usage: mirror-drill.sh --owner HOST --mirror HOST --session ID --tree ABS_PATH [options]

  --owner HOST / --mirror HOST   ssh host names ('local' = the machine running this script)
  --session ID                   session id (matched against laneResets= by its 8-char prefix)
  --tree ABS_PATH                the session worktree, the same real path on both Macs
Options
  --owner-backup-dir DIR         <convergence>/mirror-backup on the owner (default: discovered)
  --mirror-backup-dir DIR        the same on the mirror (default: discovered)
  --exempt-marker NAME           also accept a file NAME in the backup dir as the exempt marker
  --require-exempt-marker        FAIL (not just record) when the returning owner's backup is not
                                 exempt-marked; use once T2 has landed the marker
  --lag-limit SEC                convergence lag that fails a step (default 10; plan expects ~2)
  --poll SEC                     tree-hash poll interval (default 2)
  --settle SEC                   wait for footprint lines to land after an action (default 30)
  --max-resets N                 resets allowed during the plain edit steps (default 0)
  --with-offline                 include the 10-minute-offline step (manual network cut)
  --with-archive                 include the archive-removes-mirror step (last; ends the session)
  --skip-move / --skip-standby / --skip-failover
  --assume-done                  do not wait for Enter on manual actions (they are assumed done)
  --report FILE                  write a Markdown summary the tracker entry can paste
  --workdir DIR                  keep captures here (default: a mktemp dir, printed)
USAGE
}

OWNER=""; MIRROR=""; SESSION=""; TREE=""; OBACKUP=""; MBACKUP=""; MARKER=""; REQ_MARKER=0
LAG_LIMIT=10; POLL=2; SETTLE=30; MAX_RESETS=0; WITH_OFFLINE=0; WITH_ARCHIVE=0
SKIP_MOVE=0; SKIP_STANDBY=0; SKIP_FAILOVER=0; ASSUME=0; REPORT=""; WORK=""
while [ $# -gt 0 ]; do
  case "$1" in
    --owner) OWNER="${2:-}"; shift 2;; --mirror) MIRROR="${2:-}"; shift 2;;
    --session) SESSION="${2:-}"; shift 2;; --tree) TREE="${2:-}"; shift 2;;
    --owner-backup-dir) OBACKUP="${2:-}"; shift 2;; --mirror-backup-dir) MBACKUP="${2:-}"; shift 2;;
    --exempt-marker) MARKER="${2:-}"; shift 2;; --require-exempt-marker) REQ_MARKER=1; shift;;
    --lag-limit) LAG_LIMIT="${2:-}"; shift 2;; --poll) POLL="${2:-}"; shift 2;;
    --settle) SETTLE="${2:-}"; shift 2;; --max-resets) MAX_RESETS="${2:-}"; shift 2;;
    --with-offline) WITH_OFFLINE=1; shift;; --with-archive) WITH_ARCHIVE=1; shift;;
    --skip-move) SKIP_MOVE=1; shift;; --skip-standby) SKIP_STANDBY=1; shift;;
    --skip-failover) SKIP_FAILOVER=1; shift;; --assume-done) ASSUME=1; shift;;
    --report) REPORT="${2:-}"; shift 2;; --workdir) WORK="${2:-}"; shift 2;;
    -h|--help) usage; exit 0;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2;;
  esac
done
[ -n "$OWNER" ] && [ -n "$MIRROR" ] && [ -n "$SESSION" ] && [ -n "$TREE" ] || { usage >&2; exit 2; }
case "$TREE" in /*) ;; *) echo "--tree must be an absolute path" >&2; exit 2;; esac
[ -f "$HELPER" ] || { echo "missing $HELPER" >&2; exit 2; }
[ -n "$WORK" ] || WORK="$(mktemp -d "${TMPDIR:-/tmp}/mirror-drill.XXXXXX")"
mkdir -p "$WORK"; RESULTS="$WORK/results.jsonl"; : > "$RESULTS"
echo "drill captures: $WORK"
RUN_ID="$(date +%Y%m%d%H%M%S)-$$"

# ---- plumbing ----------------------------------------------------------------------------------
q() { printf '%q ' "$@"; }
# on HOST COMMAND-STRING: run a shell command on HOST.
on() {
  if [ "$1" = local ]; then bash -c "$2"; else
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$1" "$2"; fi
}
# hp HOST ARGS...: run the helper on HOST (streamed over ssh, so nothing is installed there).
hp() {
  local host="$1"; shift
  if [ "$host" = local ]; then python3 -I "$HELPER" "$@"; else
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "python3 -I - $(q "$@")" < "$HELPER"; fi
}
now_ms() { python3 -I -c 'import time;print(int(time.time()*1000))'; }
clock() { on "$1" "date '+%Y-%m-%d %H:%M:%S'"; }
kv() { sed -n "s/^$1=//p" | head -1; }
tree_of() { hp "$1" tree --root "$TREE" | tail -1; }
hash_of() { echo "${1#TREE }" | cut -d' ' -f1; }

EV=()
ev() { EV+=("$*"); }
emit() { # emit STATUS NAME
  local args=() e
  for e in ${EV[@]+"${EV[@]}"}; do args+=(--evidence "$e"); done
  python3 -I "$HELPER" step --results "$RESULTS" --name "$2" --status "$1" ${args[@]+"${args[@]}"}
  EV=()
}
pass() { emit PASS "$1"; }
skip() { emit SKIP "$1"; }
fail() { emit FAIL "$1"; exit 1; }
finish() {
  local rc=$?
  if [ -n "$REPORT" ]; then
    python3 -I "$HELPER" report --results "$RESULTS" --out "$REPORT" \
      --meta "owner(start)=$OWNER" --meta "mirror(start)=$MIRROR" --meta "session=$SESSION" \
      --meta "tree=$TREE" --meta "run=$RUN_ID" --meta "captures=$WORK" --meta "exit=$rc"
    echo "report: $REPORT"
  fi
  [ $rc -eq 0 ] && echo "DRILL PASS" || echo "DRILL FAIL (exit $rc)"
}
trap finish EXIT
manual() { # manual TEXT...
  echo; echo ">>> MANUAL ACTION: $*"
  if [ "$ASSUME" -eq 1 ]; then echo ">>> (--assume-done: assuming it is done)"; else
    printf '>>> press Enter when done: '; read -r _; fi
}
swap_roles() { local t="$OWNER"; OWNER="$MIRROR"; MIRROR="$t"; t="$OBACKUP"; OBACKUP="$MBACKUP"; MBACKUP="$t"; }

# discover <convergence>/mirror-backup on HOST (first hit) unless given.
find_backup_dir() {
  on "$1" 'find "$HOME/Library/Application Support" "$HOME/.nucleic" -maxdepth 7 -type d -name mirror-backup -prune 2>/dev/null | head -1'
}
logs() { # logs HOST SINCE OUTFILE: the com.nucleic lines the drill reads
  on "$1" "/usr/bin/log show --predicate 'subsystem == \"com.nucleic\"' --style compact --start $(printf '%q' "$2") 2>/dev/null | grep -E 'process footprint:|large frame:|nodeStart laps:|[Aa]dopt|worktree add|mirror|LANE' || true" > "$3"
}
resets_field() { hp local resets --file "$1" --session "$SESSION" --field "$2"; }

# wait_converged: poll until OWNER and MIRROR tree hashes match. Sets LAG_MS, OT, MT.
wait_converged() { # wait_converged TIMEOUT_SEC
  local start deadline; start="$(now_ms)"; deadline=$((start + $1 * 1000))
  while :; do
    OT="$(tree_of "$OWNER")"; MT="$(tree_of "$MIRROR")"
    LAG_MS=$(( $(now_ms) - start ))
    [ "$(hash_of "$OT")" = "$(hash_of "$MT")" ] && return 0
    [ "$(now_ms)" -ge "$deadline" ] && return 1
    sleep "$POLL"
  done
}
write_file() { on "$1" "printf '%s\n' $(printf '%q' "$2") > $(printf '%q' "$TREE/$3")"; }
DRILL_FILE=".mirror-drill-$RUN_ID.txt"
RET_FILE=".mirror-drill-returning-$RUN_ID.txt"

# ---- step 0: preflight --------------------------------------------------------------------------
for h in "$OWNER" "$MIRROR"; do
  on "$h" 'echo ok' >/dev/null 2>&1 || { ev "cannot reach $h by ssh (BatchMode)"; fail "0 preflight"; }
  on "$h" 'command -v python3 >/dev/null && command -v git >/dev/null' || { ev "$h lacks python3 or git"; fail "0 preflight"; }
  on "$h" "test -d $(printf '%q' "$TREE")" || { ev "$h has no $TREE"; fail "0 preflight"; }
  sw="$(on "$h" "defaults read $DOMAIN $SWITCH_KEY 2>&1" | tr -d '[:space:]')"
  ev "$h $SWITCH_KEY = $sw"
  case "$sw" in 1|true|YES|yes) ;; *) ev "switch is not on at $h; defaults write $DOMAIN $SWITCH_KEY -bool true, relaunch"; fail "0 preflight";; esac
done
[ -n "$OBACKUP" ] || OBACKUP="$(find_backup_dir "$OWNER")"
[ -n "$MBACKUP" ] || MBACKUP="$(find_backup_dir "$MIRROR")"
ev "owner mirror-backup dir: ${OBACKUP:-not found}"; ev "mirror mirror-backup dir: ${MBACKUP:-not found}"
pass "0 preflight (ssh, python3, git, switch on both, tree present)"

# ---- step 1: baseline ---------------------------------------------------------------------------
BASE_O_TS="$(clock "$OWNER")"; BASE_M_TS="$(clock "$MIRROR")"
for side in owner mirror; do
  if [ $side = owner ]; then h="$OWNER"; else h="$MIRROR"; fi
  on "$h" "/usr/bin/log show --predicate 'subsystem == \"com.nucleic\"' --style compact --last 10m 2>/dev/null | grep -E 'process footprint:|large frame:|nodeStart laps:|mirror' || true" > "$WORK/baseline-$side.log"
  ev "$side ($h) baseline log: $(wc -l < "$WORK/baseline-$side.log" | tr -d ' ') lines, resets: $(resets_field "$WORK/baseline-$side.log" samples) samples sent=$(resets_field "$WORK/baseline-$side.log" sent) footprintBytes=$(resets_field "$WORK/baseline-$side.log" footprint)"
  ev "$side nodeStart: $(hp local laps --file "$WORK/baseline-$side.log")"
done
OT="$(tree_of "$OWNER")"; MT="$(tree_of "$MIRROR")"
ev "owner  $OT"; ev "mirror $MT"
hp "$OWNER" tree --root "$TREE" --list > "$WORK/baseline-owner.tree"; hp "$MIRROR" tree --root "$TREE" --list > "$WORK/baseline-mirror.tree"
if [ "$(hash_of "$OT")" != "$(hash_of "$MT")" ]; then
  ev "trees differ at baseline; diff of listings:"; while IFS= read -r l; do ev "  $l"; done < <(diff "$WORK/baseline-owner.tree" "$WORK/baseline-mirror.tree" | head -20)
  fail "1 baseline: both trees hash equal"
fi
wl="$(on "$MIRROR" "git -C $(printf '%q' "$TREE") worktree list --porcelain 2>&1")"
ev "mirror worktree list: $(echo "$wl" | grep -c '^locked') locked entries"
# the mirror's own worktree is one entry of the common checkout's list: find the block for TREE.
if echo "$wl" | awk -v t="$TREE" 'BEGIN{RS="";FS="\n"} $1=="worktree " t && /\nlocked/ {f=1} END{exit !f}'; then
  ev "worktree list shows $TREE locked"
else ev "worktree list does not show $TREE locked"; fail "1 baseline: mirror tree is locked"; fi
SO="$(on "$OWNER" "git -C $(printf '%q' "$TREE") status --porcelain" | sort | shasum -a 256 | cut -c1-16)"
SM="$(on "$MIRROR" "git -C $(printf '%q' "$TREE") status --porcelain" | sort | shasum -a 256 | cut -c1-16)"
ev "git status --porcelain digest: owner=$SO mirror=$SM"
[ "$SO" = "$SM" ] || fail "1 baseline: git status parity"
pass "1 baseline (trees equal, tree locked, git status parity)"

# ---- step 2: edit propagation -------------------------------------------------------------------
P2_O_TS="$(clock "$OWNER")"
write_file "$OWNER" "drill $RUN_ID edit 1" "$DRILL_FILE"
if wait_converged $((LAG_LIMIT * 6)); then ev "edit 1 converged in ${LAG_MS} ms (poll ${POLL}s, plan expects ~2 s)"; else ev "no convergence in $((LAG_LIMIT * 6)) s"; fail "2 propagation: new file reaches the mirror"; fi
[ "$LAG_MS" -le $((LAG_LIMIT * 1000)) ] || { ev "lag ${LAG_MS} ms over --lag-limit ${LAG_LIMIT}s"; fail "2 propagation: lag within limit"; }
write_file "$OWNER" "drill $RUN_ID edit 2 (second edit of a dirty file)" "$DRILL_FILE"
if wait_converged $((LAG_LIMIT * 6)); then ev "edit 2 converged in ${LAG_MS} ms"; else fail "2 propagation: second edit"; fi
[ "$LAG_MS" -le $((LAG_LIMIT * 1000)) ] || { ev "lag ${LAG_MS} ms over limit"; fail "2 propagation: lag within limit"; }
ev "owner  $OT"; ev "mirror $MT"
pass "2 propagation (create + second edit; both trees equal)"

# ---- step 3: local edit on the mirror is backed up, then overwritten ------------------------------
[ -n "$MBACKUP" ] || { ev "no mirror-backup dir found on $MIRROR; pass --mirror-backup-dir"; fail "3 backup then overwrite"; }
NEEDLE="LOCAL-EDIT-$RUN_ID"
write_file "$MIRROR" "$NEEDLE" "$DRILL_FILE"
write_file "$OWNER" "drill $RUN_ID edit 3 (owner wins)" "$DRILL_FILE"
if wait_converged $((LAG_LIMIT * 6)); then ev "converged in ${LAG_MS} ms after the competing edits"; else fail "3 backup then overwrite: convergence"; fi
got="$(on "$MIRROR" "cat $(printf '%q' "$TREE/$DRILL_FILE")")"
[ "$got" = "drill $RUN_ID edit 3 (owner wins)" ] || { ev "mirror file is '$got', not the owner's"; fail "3 backup then overwrite: owner wins"; }
b="$(hp "$MIRROR" backup --dir "$MBACKUP" --session "$SESSION" --needle "$NEEDLE" --marker-name "$MARKER")"
ev "backup: dir=$(echo "$b" | kv dir) bytes=$(echo "$b" | kv bytes) files=$(echo "$b" | kv files) holds-local-edit=$(echo "$b" | kv needle)"
[ "$(echo "$b" | kv needle)" = yes ] || fail "3 backup then overwrite: local version preserved"
pass "3 backup then overwrite (local edit preserved under mirror-backup, owner's version won)"

# ---- step 4: resets during the plain edit steps -----------------------------------------------------
logs "$OWNER" "$P2_O_TS" "$WORK/p2-owner.log"; logs "$MIRROR" "$BASE_M_TS" "$WORK/p2-mirror.log"
sleep "$SETTLE"; logs "$OWNER" "$P2_O_TS" "$WORK/p2-owner.log"; logs "$MIRROR" "$BASE_M_TS" "$WORK/p2-mirror.log"
sb="$(resets_field "$WORK/baseline-owner.log" sent)"; sa="$(resets_field "$WORK/p2-owner.log" sent)"
rb="$(resets_field "$WORK/baseline-mirror.log" reattach)"; ra="$(resets_field "$WORK/p2-mirror.log" reattach)"
ev "owner laneResets sent: $sb -> $sa ($(resets_field "$WORK/p2-owner.log" samples) samples in window)"
ev "mirror reattach: $rb -> $ra; large laneFrame (>1 MiB) in window: owner $(hp local frames --file "$WORK/p2-owner.log" --field count)"
[ $((sa - sb)) -le "$MAX_RESETS" ] || fail "4 resets: at most $MAX_RESETS during edits"
pass "4 resets (no reset loop while editing)"

# ---- step 5: ten minutes offline (opt-in, manual) --------------------------------------------------------
if [ "$WITH_OFFLINE" -eq 1 ]; then
  OFF_TS="$(clock "$OWNER")"; sb="$(resets_field "$WORK/p2-owner.log" sent)"
  manual "On $MIRROR take the network down (Wi-Fi/Ethernet off) for 10 minutes. The script edits at $OWNER during that time; bring the network back after ~10 min."
  write_file "$OWNER" "drill $RUN_ID offline edit" "$DRILL_FILE"
  ev "edited $DRILL_FILE at $OWNER (offline window)"
  if wait_converged $((LAG_LIMIT * 12)); then ev "converged ${LAG_MS} ms after the manual step"; else fail "5 offline: convergence"; fi
  sleep "$SETTLE"; logs "$OWNER" "$OFF_TS" "$WORK/p5-owner.log"
  sa="$(resets_field "$WORK/p5-owner.log" sent)"; ev "owner resets sent (cumulative): $sb -> $sa"
  [ $((sa - sb)) -eq 1 ] || fail "5 offline: exactly one reset"
  pass "5 ten minutes offline ends in one reset"
else skip "5 offline (--with-offline not given)"; fi

# ---- step 6: move the chat to the other Mac, adopted in place (manual) -----------------------------------
if [ "$SKIP_MOVE" -eq 0 ]; then
  PRE_MOVE="$(hash_of "$(tree_of "$OWNER")")"; MV_TS="$(clock "$MIRROR")"
  manual "In the app move the session's chat from $OWNER to $MIRROR (the mirror Mac) so it continues there."
  sleep "$SETTLE"; logs "$MIRROR" "$MV_TS" "$WORK/p6-newowner.log"
  POST="$(hash_of "$(tree_of "$MIRROR")")"
  ev "tree hash before=$PRE_MOVE after(on $MIRROR)=$POST"
  [ "$PRE_MOVE" = "$POST" ] || fail "6 move: tree untouched by adoption"
  adds="$(grep -c 'worktree add' "$WORK/p6-newowner.log" || true)"
  ev "worktree add lines at $MIRROR in window: $adds"; [ "$adds" -eq 0 ] || fail "6 move: adopted in place (no worktree add)"
  n="$(on "$MIRROR" "git -C $(printf '%q' "$TREE") worktree list --porcelain" | grep -c "^worktree $TREE\$")"
  ev "worktree list entries for the tree: $n"; [ "$n" -eq 1 ] || fail "6 move: tree listed once"
  grep -i 'adopt' "$WORK/p6-newowner.log" | head -3 | while IFS= read -r l; do echo "adoption log: $l"; done > "$WORK/adopt.txt"
  while IFS= read -r l; do ev "$l"; done < "$WORK/adopt.txt"
  swap_roles
  ev "roles now: owner=$OWNER mirror=$MIRROR"
  pass "6 move to the other Mac adopted in place"
else skip "6 move (--skip-move)"; fi

# ---- step 7 (W4): mirror -> standby via the Standby Mac pin moves no tree bytes ------------------------------
if [ "$SKIP_STANDBY" -eq 0 ]; then
  ST_TS="$(clock "$OWNER")"; T0="$(tree_of "$MIRROR")"; sb="$(resets_field "$WORK/p2-owner.log" sent)"
  manual "On $MIRROR pin 'Standby Mac' for the session (the mirror becomes its standby). Make no edits until the script continues."
  sleep "$SETTLE"; logs "$OWNER" "$ST_TS" "$WORK/p7-owner.log"
  T1="$(tree_of "$MIRROR")"
  ev "mirror tree before: $T0"; ev "mirror tree after:  $T1"
  [ "$(hash_of "$T0")" = "$(hash_of "$T1")" ] || fail "7 standby pin: tree hash unchanged"
  big="$(hp local frames --file "$WORK/p7-owner.log" --field count)"; mx="$(hp local frames --file "$WORK/p7-owner.log" --field max)"
  ev "owner 'large frame: laneFrame' over 1 MiB in window: $big (max $mx bytes)"
  [ "$big" -eq 0 ] || fail "7 standby pin: owner sent no laneFrame over 1 MiB"
  ev "owner laneResets sent in window: $(resets_field "$WORK/p7-owner.log" sent) (a listing-only reset is expected: 1 per switch)"
  pass "7 standby pin moved no tree bytes (tree hash unchanged, no laneFrame over 1 MiB)"
else skip "7 standby pin (--skip-standby)"; fi

# ---- step 8 (W4): kill the owner, standby promotes, old owner returns as a mirror ----------------------------
if [ "$SKIP_FAILOVER" -eq 0 ]; then
  [ -n "$OBACKUP" ] || { ev "no mirror-backup dir on $OWNER (the returning owner); pass --owner-backup-dir"; fail "8 failover"; }
  manual "Kill the app on $OWNER mid-session (quit or kill -9 the Canary). Do not relaunch yet."
  RLOCAL="RETURNING-OWNER-UNCOMMITTED-$RUN_ID"
  write_file "$OWNER" "$RLOCAL" "$RET_FILE"
  ev "wrote uncommitted work at the dead owner $OWNER: $RET_FILE"
  manual "Wait until $MIRROR (the standby) promotes and the session continues there (chat shows it running)."
  write_file "$MIRROR" "new owner version $RUN_ID" "$RET_FILE"
  ev "wrote the new owner's version of $RET_FILE at $MIRROR"
  RT_TS="$(clock "$MIRROR")"
  manual "Relaunch the Canary on $OWNER; it returns as a MIRROR of its own former session."
  swap_roles
  ev "roles now: owner=$OWNER mirror=$MIRROR"
  if wait_converged $((LAG_LIMIT * 12)); then ev "old owner converged ${LAG_MS} ms after relaunch"; else ev "owner $OT"; ev "mirror $MT"; fail "8 failover: returning owner converges"; fi
  got="$(on "$MIRROR" "cat $(printf '%q' "$TREE/$RET_FILE")")"
  [ "$got" = "new owner version $RUN_ID" ] || { ev "returning owner file is '$got'"; fail "8 failover: new owner's version won"; }
  b="$(hp "$MIRROR" backup --dir "$MBACKUP" --session "$SESSION" --needle "$RLOCAL" --marker-name "$MARKER")"
  ev "backup directory: $(echo "$b" | kv dir)"
  ev "backup bytes=$(echo "$b" | kv bytes) files=$(echo "$b" | kv files) holds-uncommitted-work=$(echo "$b" | kv needle) exempt-marked=$(echo "$b" | kv exempt)"
  [ "$(echo "$b" | kv needle)" = yes ] || fail "8 failover: backup of the old owner's uncommitted work exists"
  if [ "$(echo "$b" | kv exempt)" = yes ]; then ev "backup is exempt-marked"
  elif [ "$REQ_MARKER" -eq 1 ]; then ev "backup is NOT exempt-marked (--require-exempt-marker)"; fail "8 failover: backup exempt-marked"
  else ev "exempt marker not verified (T2 marker not landed or not found); recorded dir and bytes only"; fi
  if on "$MIRROR" "git -C $(printf '%q' "$TREE") worktree list --porcelain" | awk -v t="$TREE" 'BEGIN{RS="";FS="\n"} $1=="worktree " t && /\nlocked/ {f=1} END{exit !f}'; then ev "returning owner's tree is locked"; else ev "returning owner's tree is not locked"; fail "8 failover: returning owner is a locked mirror"; fi
  pass "8 failover (standby promoted, old owner returned as a mirror, uncommitted work backed up)"
else skip "8 failover (--skip-failover)"; fi

# ---- step 9: archive removes the mirror (opt-in, last) -----------------------------------------------------------
if [ "$WITH_ARCHIVE" -eq 1 ]; then
  manual "Archive the session on $OWNER. This ends the session."
  deadline=$(( $(date +%s) + 120 ))
  while on "$MIRROR" "test -e $(printf '%q' "$TREE")" && [ "$(date +%s)" -lt "$deadline" ]; do sleep "$POLL"; done
  if on "$MIRROR" "test -e $(printf '%q' "$TREE")"; then ev "mirror tree still exists after 120 s"; fail "9 archive removes the mirror"; fi
  n="$(on "$MIRROR" "git -C $(printf '%q' "$TREE") worktree list --porcelain 2>/dev/null" | grep -c "^worktree $TREE\$")"
  ev "mirror path gone; worktree list entries for it: $n"; [ "$n" -eq 0 ] || fail "9 archive removes the mirror"
  pass "9 archive removes the mirror"
else skip "9 archive (--with-archive not given)"; fi

# ---- tail: footprint evidence for the tracker -----------------------------------------------------------------------
for h in "$OWNER" "$MIRROR"; do
  on "$h" "/usr/bin/log show --predicate 'subsystem == \"com.nucleic\"' --style compact --last 10m 2>/dev/null | grep -E 'process footprint:' | tail -1" | cut -c1-400 | while IFS= read -r l; do echo "last footprint line at $h: $l"; done
done
exit 0
