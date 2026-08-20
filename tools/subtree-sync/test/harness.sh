#!/usr/bin/env bash
# shellcheck shell=bash
if [[ -x /usr/bin/bash.real && -z "${NUCLEIC_HARNESS_REAL_BASH:-}" ]]; then
  export NUCLEIC_HARNESS_REAL_BASH=1
  exec /usr/bin/bash.real "$0" "$@"
fi
set -euo pipefail

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
readonly TEST_DIR
SYNC_DIR="$(cd -- "$TEST_DIR/.." >/dev/null 2>&1 && pwd)"
readonly SYNC_DIR
readonly RECONCILE="$SYNC_DIR/reconcile.sh"
REAL_GIT="$(command -v git)"
readonly REAL_GIT

ROOT=""
KEEP=0
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

usage() {
  cat <<'EOF'
Usage: harness.sh [--keep]

Creates only throwaway repositories beneath a temporary directory. --keep
retains that directory and prints its path for inspection.
EOF
}

while (($#)); do
  case "$1" in
    --keep) KEEP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
  esac
done

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/nucleic-subtree-harness.XXXXXXXX")
cleanup() {
  if [[ "$KEEP" -eq 1 ]]; then
    printf 'retained harness directory: %s\n' "$ROOT" >&2
  else
    rm -rf -- "$ROOT"
  fi
}
trap cleanup EXIT

export GIT_AUTHOR_NAME="Nucleic harness"
export GIT_AUTHOR_EMAIL="nucleic-harness@invalid"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export REAL_GIT

fail() {
  printf 'ASSERTION FAILED: %s\n' "$*" >&2
  return 1
}

assert_eq() {
  [[ "$1" == "$2" ]] || fail "expected [$2], got [$1]${3:+ ($3)}"
}

assert_contains() {
  local file=$1 pattern=$2
  grep -Fq -- "$pattern" "$file" || fail "$file does not contain: $pattern"
}

assert_ref() {
  local repo=$1 ref=$2 expected=$3 actual
  actual=$($REAL_GIT --git-dir="$repo" rev-parse "$ref")
  assert_eq "$actual" "$expected" "$ref"
}

ref_or_empty() {
  $REAL_GIT --git-dir="$1" rev-parse --verify "$2" 2>/dev/null || true
}

make_helpers() {
  API_STUB="$ROOT/gitea-api-stub"
  GIT_WRAPPER="$ROOT/git-wrapper"
  local system_git_exec
  system_git_exec=$($REAL_GIT --exec-path)

  # Preserve git-subtree's system /bin/sh shebang. reconcile.sh must explicitly
  # select Bash itself; rewriting the test fixture's shebang would mask the
  # runner's dash recursion-limit regression. The one-time probe reproduces
  # dash's 1,000-call failure before handing control to the real git-subtree.
  mkdir -p "$ROOT/git-exec"
  {
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' \
      'subtree_recursion_probe () {' \
      '  test "$1" -eq 0 && return' \
      '  subtree_recursion_probe "$(($1 - 1))"' \
      '}' \
      'if test ! -e "$NUCLEIC_SUBTREE_RECURSION_PROBE"' \
      'then' \
      '  subtree_recursion_probe 1001' \
      '  : >"$NUCLEIC_SUBTREE_RECURSION_PROBE"' \
      'fi'
    sed -n '2,$p' "$system_git_exec/git-subtree"
  } >"$ROOT/git-exec/git-subtree"
  chmod +x "$ROOT/git-exec/git-subtree"
  ln -s "$system_git_exec/git-sh-setup" "$ROOT/git-exec/git-sh-setup"
  ln -s "$system_git_exec/git-sh-i18n" "$ROOT/git-exec/git-sh-i18n"
  export GIT_EXEC_PATH="$ROOT/git-exec"
  BASH_BIN=$(command -v bash)
  [[ -x /usr/bin/bash.real ]] && BASH_BIN=/usr/bin/bash.real
  export BASH_BIN
  export NUCLEIC_SUBTREE_RECURSION_PROBE="$ROOT/subtree-recursion-probed"

  # A curl-compatible subset: record method/URL, persist one open PR, and
  # write the response body to curl's -o path.
  apply_api_stub="$API_STUB"
  cat >"$apply_api_stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
method=GET
output=""
endpoint=""
while (($#)); do
  case "$1" in
    -o) output=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    -w|-H|--data-binary) shift 2 ;;
    -sS) shift ;;
    *) endpoint=$1; shift ;;
  esac
done
printf '%s %s\n' "$method" "$endpoint" >>"$API_CALLS"
case "$method" in
  GET)
    if [[ -s "$API_STATE" ]]; then
      printf '[{"number":17}]\n' >"$output"
    else
      printf '[]\n' >"$output"
    fi
    printf '200'
    ;;
  POST)
    printf 'open\n' >"$API_STATE"
    printf '{"number":17}\n' >"$output"
    printf '201'
    ;;
  PATCH)
    printf '{"number":17}\n' >"$output"
    printf '200'
    ;;
  *) exit 64 ;;
esac
STUB
  chmod +x "$API_STUB"

  # Besides tracing pushes, this wrapper provides deterministic crash and
  # cache-lock race barriers without adding test-only hooks to reconcile.sh.
  cat >"$GIT_WRAPPER" <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${GIT_TRACE_FILE:-}" ]]; then
  {
    printf 'git'
    printf ' %q' "$@"
    printf '\n'
  } >>"$GIT_TRACE_FILE"
fi
joined=" $* "
if [[ "${RACE_ROLE:-}" == A && "$joined" == *" push origin "* && "$joined" == *":refs/nucleic-sync/cache/fake/dev "* && ! -e "$RACE_READY" ]]; then
  : >"$RACE_READY"
  while [[ ! -e "$RACE_RELEASE" ]]; do sleep 0.02; done
fi
"$REAL_GIT" "$@"
status=$?
if [[ "$status" -eq 0 && "${CRASH_AFTER_CHILD_PUSH:-0}" == 1 && "$joined" == *" push $CRASH_CHILD_URL "* && "$joined" == *":refs/heads/dev "* && ! -e "$CRASH_MARKER" ]]; then
  : >"$CRASH_MARKER"
  kill -KILL "$PPID"
fi
exit "$status"
WRAPPER
  chmod +x "$GIT_WRAPPER"
}

make_helpers

new_fixture() {
  local name=$1
  FIXTURE="$ROOT/$name"
  SOURCE="$FIXTURE/source.git"
  CHILD="$FIXTURE/child.git"
  SOURCE_WORK="$FIXTURE/source-work"
  MIRROR="$FIXTURE/mirror.git"
  CONFIG="$FIXTURE/projections.toml"
  API_CALLS="$FIXTURE/api.calls"
  API_STATE="$FIXTURE/api.state"
  GIT_TRACE_FILE="$FIXTURE/git.trace"
  mkdir -p "$FIXTURE" "$SOURCE_WORK"
  : >"$API_CALLS"
  : >"$API_STATE"
  : >"$GIT_TRACE_FILE"

  $REAL_GIT init --bare "$SOURCE" >/dev/null
  $REAL_GIT --git-dir="$SOURCE" config core.logAllRefUpdates true
  $REAL_GIT init --bare "$CHILD" >/dev/null
  $REAL_GIT --git-dir="$CHILD" config core.logAllRefUpdates true
  $REAL_GIT -C "$SOURCE_WORK" init >/dev/null
  $REAL_GIT -C "$SOURCE_WORK" checkout -b dev >/dev/null
  mkdir -p "$SOURCE_WORK/component"
  printf 'base\n' >"$SOURCE_WORK/component/data.txt"
  printf 'monorepo\n' >"$SOURCE_WORK/root.txt"
  $REAL_GIT -C "$SOURCE_WORK" add .
  $REAL_GIT -C "$SOURCE_WORK" commit -m 'initial monorepo' >/dev/null
  $REAL_GIT -C "$SOURCE_WORK" remote add origin "$SOURCE"
  $REAL_GIT -C "$SOURCE_WORK" push origin dev:dev dev:main >/dev/null

  cat >"$CONFIG" <<EOF
schema_version = 1
scan_allowlist = ""

[[children]]
name = "fake"
prefix = "component"
enabled = true
branches = ["dev", "main"]
visibility_policy = "private"
build_cmd = "false"
ssh_key_secret = "FAKE_SSH_KEY"
pat_secret = "FAKE_PAT"
scan_policy = "pre-publish"
EOF

  export NUCLEIC_SYNC_PROJECTIONS="$CONFIG"
  export NUCLEIC_SYNC_MIRROR="$MIRROR"
  export NUCLEIC_SOURCE_URL="$SOURCE"
  export NUCLEIC_SYNC_CHILD_URL_FAKE="$CHILD"
  export NUCLEIC_SYNC_SKIP_SCAN=1
  export GITEA_API_STUB="$API_STUB"
  export GITEA_URL="https://gitea.invalid"
  export OWNER="test-owner"
  export REPO="monorepo"
  export FAKE_PAT="test-token"
  export API_CALLS API_STATE GIT_TRACE_FILE
  export GIT_BIN="$GIT_WRAPPER"
  unset CRASH_AFTER_CHILD_PUSH CRASH_CHILD_URL CRASH_MARKER RACE_ROLE RACE_READY RACE_RELEASE
}

run_sync() {
  local log=$1 branch=${2:-dev}
  shift 2 || true
  : >"$GIT_TRACE_FILE"
  : >"$API_CALLS"
  "$RECONCILE" --child fake --source-ref "$branch" "$@" >"$log" 2>&1
}

# Every declared branch, the way a scheduled run invokes reconciliation.
run_all_sync() {
  local log=$1
  shift
  : >"$GIT_TRACE_FILE"
  : >"$API_CALLS"
  "$RECONCILE" --child fake "$@" >"$log" 2>&1
}

sync_expect_failure() {
  local log=$1 branch=${2:-dev} status
  shift 2 || true
  : >"$GIT_TRACE_FILE"
  : >"$API_CALLS"
  set +e
  "$RECONCILE" --child fake --source-ref "$branch" "$@" >"$log" 2>&1
  status=$?
  set -e
  [[ "$status" -ne 0 ]] || fail "reconcile unexpectedly succeeded; log=$log"
}

sync_refs() {
  $REAL_GIT --git-dir="$SOURCE" for-each-ref --format='%(refname) %(objectname)' refs/nucleic-sync | sort
}

assert_complete_noop() {
  local label=$1 before after heartbeat_before heartbeat_after
  before=$(sync_refs | grep -v '^refs/nucleic-sync/heartbeat ' || true)
  heartbeat_before=$($REAL_GIT --git-dir="$SOURCE" rev-parse --verify -q refs/nucleic-sync/heartbeat || true)
  run_sync "$FIXTURE/$label.log" dev
  after=$(sync_refs | grep -v '^refs/nucleic-sync/heartbeat ' || true)
  heartbeat_after=$($REAL_GIT --git-dir="$SOURCE" rev-parse --verify -q refs/nucleic-sync/heartbeat || true)
  assert_eq "$after" "$before" "$label sync refs changed"
  if grep -E '(^| )push( |$)' "$GIT_TRACE_FILE" | grep -qv 'refs/nucleic-sync/heartbeat'; then
    fail "$label attempted a Git push"
  fi
  [[ ! -s "$API_CALLS" ]] || fail "$label made a PR API call"
  [[ -n "$heartbeat_after" ]] || fail "$label heartbeat ref missing after run"
  [[ "$heartbeat_after" != "$heartbeat_before" ]] || fail "$label heartbeat did not advance"
  assert_contains "$FIXTURE/$label.log" 'heartbeat='
}

mono_change() {
  local branch=$1 path=$2 text=$3
  $REAL_GIT -C "$SOURCE_WORK" fetch origin "$branch" >/dev/null
  $REAL_GIT -C "$SOURCE_WORK" checkout -B "$branch" "origin/$branch" >/dev/null
  printf '%s\n' "$text" >>"$SOURCE_WORK/$path"
  $REAL_GIT -C "$SOURCE_WORK" add "$path"
  $REAL_GIT -C "$SOURCE_WORK" commit -m "monorepo $text" >/dev/null
  $REAL_GIT -C "$SOURCE_WORK" push origin "$branch" >/dev/null
}

child_change() {
  local branch=$1 text=$2 work="$FIXTURE/child-work-$RANDOM"
  $REAL_GIT clone "$CHILD" "$work" >/dev/null
  $REAL_GIT -C "$work" checkout "$branch" >/dev/null
  printf '%s\n' "$text" >>"$work/data.txt"
  $REAL_GIT -C "$work" add data.txt
  $REAL_GIT -C "$work" commit -m "child $text" >/dev/null
  $REAL_GIT -C "$work" push origin "$branch" >/dev/null
  $REAL_GIT -C "$work" rev-parse HEAD
}

close_pr_stub() {
  : >"$API_STATE"
}

merge_inbound() {
  local mode=$1
  $REAL_GIT -C "$SOURCE_WORK" fetch origin dev refs/heads/sync/inbound/fake >/dev/null
  $REAL_GIT -C "$SOURCE_WORK" checkout -B dev origin/dev >/dev/null
  if [[ "$mode" == merge ]]; then
    $REAL_GIT -C "$SOURCE_WORK" merge --no-ff FETCH_HEAD -m 'merge inbound with merge commit' >/dev/null
  else
    $REAL_GIT -C "$SOURCE_WORK" merge --squash FETCH_HEAD >/dev/null
    $REAL_GIT -C "$SOURCE_WORK" commit -m 'squashed inbound' >/dev/null
  fi
  $REAL_GIT -C "$SOURCE_WORK" push origin dev >/dev/null
  close_pr_stub
}

establish_inbound() {
  run_sync "$FIXTURE/first.log" dev
  child_change dev inbound-one >/dev/null
  CHILD_BEFORE_INBOUND=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)
  run_sync "$FIXTURE/inbound.log" dev
  INBOUND_SHA=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/heads/sync/inbound/fake)
}

scenario_1() {
  new_fixture s01-first-publication
  run_sync "$FIXTURE/first.log" dev
  local child_tip published
  child_tip=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)
  published=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/nucleic-sync/published/fake/dev)
  assert_eq "$child_tip" "$published" 'first publication state'
  assert_contains "$FIXTURE/first.log" 'decision=a first-publication'
  [[ ! -s "$API_CALLS" ]] || fail 'first publication opened a PR'
  assert_complete_noop first-noop-1
  assert_complete_noop first-noop-2
}

scenario_2() {
  new_fixture s02-monorepo-only
  run_sync "$FIXTURE/first.log" dev
  local old new published
  old=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)
  mono_change dev component/data.txt mono-only
  run_sync "$FIXTURE/export.log" dev
  new=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)
  published=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/nucleic-sync/published/fake/dev)
  [[ "$new" != "$old" ]] || fail 'child did not advance'
  $REAL_GIT --git-dir="$CHILD" merge-base --is-ancestor "$old" "$new"
  assert_eq "$new" "$published" 'published ref after export'
  assert_contains "$FIXTURE/export.log" 'decision=c monorepo-only-change'
  assert_complete_noop mono-noop-1
  assert_complete_noop mono-noop-2
}

scenario_3() {
  new_fixture s03-child-only
  establish_inbound
  assert_ref "$CHILD" refs/heads/dev "$CHILD_BEFORE_INBOUND"
  local parents posts patches
  parents=$($REAL_GIT --git-dir="$SOURCE" rev-list --parents -n 1 "$INBOUND_SHA" | awk '{print NF}')
  assert_eq "$parents" 3 'inbound must be a two-parent merge commit'
  for trailer in Nucleic-Child Nucleic-Prefix Nucleic-Child-Head Nucleic-Source-Head; do
    $REAL_GIT --git-dir="$SOURCE" show -s --format=%B "$INBOUND_SHA" | grep -q "^$trailer: " || fail "missing $trailer trailer"
  done
  posts=$(grep -c '^POST ' "$API_CALLS" || true)
  assert_eq "$posts" 1 'initial inbound PR creation'
  run_sync "$FIXTURE/inbound-again.log" dev
  posts=$(grep -c '^POST ' "$API_CALLS" || true)
  patches=$(grep -c '^PATCH ' "$API_CALLS" || true)
  assert_eq "$posts" 0 'duplicate inbound PR creation'
  assert_eq "$patches" 1 'existing inbound PR update'
  assert_ref "$CHILD" refs/heads/dev "$CHILD_BEFORE_INBOUND"
}

scenario_4() {
  new_fixture s04-merge-commit
  establish_inbound
  merge_inbound merge
  run_sync "$FIXTURE/converge.log" dev
  local child_tip published
  child_tip=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)
  published=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/nucleic-sync/published/fake/dev)
  assert_eq "$child_tip" "$published" 'merge-commit convergence'
  grep -Eq 'decision=(b|d) ' "$FIXTURE/converge.log" || fail 'expected converged or represented-upstream decision'
  assert_complete_noop merged-noop-1
  assert_complete_noop merged-noop-2
}

scenario_5() {
  new_fixture s05-squash
  establish_inbound
  merge_inbound squash
  sync_expect_failure "$FIXTURE/squash.log" dev
  assert_contains "$FIXTURE/squash.log" 'SQUASHED_INBOUND_DETECTED'
  ! grep -Fq 'DECISION_F_FAIL_STOP' "$FIXTURE/squash.log" || fail 'squash used generic divergence diagnostic'
}

scenario_6() {
  new_fixture s06-concurrent-changes
  run_sync "$FIXTURE/first.log" dev
  mono_change dev component/mono.txt mono-concurrent
  local child_tip
  child_tip=$(child_change dev child-concurrent)
  run_sync "$FIXTURE/inbound.log" dev
  assert_ref "$CHILD" refs/heads/dev "$child_tip"
  assert_contains "$FIXTURE/inbound.log" 'decision=e new-child-work-inbound'
  merge_inbound merge
  run_sync "$FIXTURE/converge.log" dev
  assert_ref "$SOURCE" refs/nucleic-sync/published/fake/dev "$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)"
}

scenario_7() {
  new_fixture s07-crash-recovery
  export CRASH_AFTER_CHILD_PUSH=1 CRASH_CHILD_URL="$CHILD" CRASH_MARKER="$FIXTURE/crashed"
  local status
  set +e
  run_sync "$FIXTURE/crash.log" dev
  status=$?
  set -e
  [[ "$status" -ne 0 && -e "$CRASH_MARKER" ]] || fail 'crash hook did not kill after the child push'
  local child_tip
  child_tip=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)
  [[ -z "$(ref_or_empty "$SOURCE" refs/nucleic-sync/published/fake/dev)" ]] || fail 'published ref moved before simulated crash'
  unset CRASH_AFTER_CHILD_PUSH CRASH_CHILD_URL CRASH_MARKER
  run_sync "$FIXTURE/heal.log" dev
  assert_ref "$SOURCE" refs/nucleic-sync/published/fake/dev "$child_tip"
  assert_contains "$FIXTURE/heal.log" 'decision=b converged-or-crash-recovery'
  ! grep -Fq "push $CHILD" "$GIT_TRACE_FILE" || fail 'recovery duplicated the child push'
}

scenario_8() {
  new_fixture s08-overlap
  run_sync "$FIXTURE/first.log" dev
  mono_change dev component/data.txt race-old
  export RACE_READY="$FIXTURE/race.ready" RACE_RELEASE="$FIXTURE/race.release"
  : >"$FIXTURE/a.trace"
  : >"$FIXTURE/a.api"
  (
    RACE_ROLE=A GIT_TRACE_FILE="$FIXTURE/a.trace" API_CALLS="$FIXTURE/a.api" \
      "$RECONCILE" --child fake --source-ref dev >"$FIXTURE/a.log" 2>&1
  ) &
  local a_pid=$! a_status
  for _ in {1..500}; do
    [[ -e "$RACE_READY" ]] && break
    sleep 0.02
  done
  [[ -e "$RACE_READY" ]] || fail 'runner A did not reach cache barrier'
  mono_change dev component/data.txt race-new
  export RACE_ROLE=B
  run_sync "$FIXTURE/b.log" dev
  : >"$RACE_RELEASE"
  set +e
  wait "$a_pid"
  a_status=$?
  set -e
  assert_eq "$a_status" 0 'cache-lock loser did not retry safely'
  assert_contains "$FIXTURE/a.log" 'cache-lock=contended'
  assert_ref "$SOURCE" refs/nucleic-sync/published/fake/dev "$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)"
  if grep -E -- '--force([^[:alnum:]-]|$)' "$FIXTURE/a.trace" "$GIT_TRACE_FILE"; then
    fail 'overlapping export used a force push'
  fi
  local old_child new_child
  old_child=$($REAL_GIT --git-dir="$CHILD" reflog show --format=%H refs/heads/dev | tail -n 1)
  new_child=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/dev)
  $REAL_GIT --git-dir="$CHILD" merge-base --is-ancestor "$old_child" "$new_child"
  unset RACE_ROLE RACE_READY RACE_RELEASE
}

scenario_9() {
  new_fixture s09-force-push
  run_sync "$FIXTURE/first.log" dev
  local published
  published=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/nucleic-sync/published/fake/dev)
  local rogue="$FIXTURE/rogue"
  $REAL_GIT init "$rogue" >/dev/null
  printf 'rogue\n' >"$rogue/data.txt"
  $REAL_GIT -C "$rogue" add data.txt
  $REAL_GIT -C "$rogue" commit -m rogue >/dev/null
  $REAL_GIT -C "$rogue" push --force "$CHILD" HEAD:dev >/dev/null
  local before after
  before=$(sync_refs)
  sync_expect_failure "$FIXTURE/force.log" dev
  after=$(sync_refs)
  assert_eq "$after" "$before" 'force-push fail-stop refs'
  assert_contains "$FIXTURE/force.log" 'FORCE_PUSHED_CHILD_DEV'
  ! grep -Fq 'DECISION_F_FAIL_STOP' "$FIXTURE/force.log" || fail 'force push used generic divergence diagnostic'
  assert_ref "$SOURCE" refs/nucleic-sync/published/fake/dev "$published"
}

scenario_10() {
  new_fixture s10-deleted-cache
  run_sync "$FIXTURE/first.log" dev
  local published
  published=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/nucleic-sync/published/fake/dev)
  $REAL_GIT --git-dir="$SOURCE" update-ref -d refs/nucleic-sync/cache/fake/dev
  sync_expect_failure "$FIXTURE/deleted-cache.log" dev
  assert_contains "$FIXTURE/deleted-cache.log" 'DELETED_CACHE_REF'
  assert_contains "$FIXTURE/deleted-cache.log" 'never reinitialize it'
  [[ -z "$(ref_or_empty "$SOURCE" refs/nucleic-sync/cache/fake/dev)" ]] || fail 'cache ref was silently recreated'
  assert_ref "$SOURCE" refs/nucleic-sync/published/fake/dev "$published"
}

scenario_11() {
  new_fixture s11-main
  run_sync "$FIXTURE/main-first.log" main
  local old new
  old=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/main)
  mono_change main component/data.txt main-export
  run_sync "$FIXTURE/main-export.log" main
  new=$($REAL_GIT --git-dir="$CHILD" rev-parse refs/heads/main)
  $REAL_GIT --git-dir="$CHILD" merge-base --is-ancestor "$old" "$new"
  local child_only
  child_only=$(child_change main forbidden-main)
  sync_expect_failure "$FIXTURE/main-child-only.log" main
  assert_contains "$FIXTURE/main-child-only.log" 'CHILD_ONLY_MAIN_COMMIT'
  assert_ref "$CHILD" refs/heads/main "$child_only"
}

scenario_12() {
  # A never-reconciled branch the monorepo does not carry is skipped quietly.
  new_fixture s12-absent-branch
  $REAL_GIT --git-dir="$SOURCE" update-ref -d refs/heads/main
  run_all_sync "$FIXTURE/absent-main.log"
  assert_contains "$FIXTURE/absent-main.log" 'source-branch=absent child=fake branch=main'
  if grep -Fq 'WARNING' "$FIXTURE/absent-main.log"; then
    fail 'a branch with no sync state warned instead of skipping quietly'
  fi
  assert_contains "$FIXTURE/absent-main.log" 'decision=a first-publication child=fake branch=dev'
  [[ -z "$(ref_or_empty "$CHILD" refs/heads/main)" ]] || fail 'skipped branch published to the child'
  [[ -z "$(ref_or_empty "$SOURCE" refs/nucleic-sync/published/fake/main)" ]] ||
    fail 'skipped branch created published state'

  # A branch that vanishes after reconciliation warns and retains its state.
  new_fixture s12-vanished-branch
  run_sync "$FIXTURE/main-first.log" main
  local published cache
  published=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/nucleic-sync/published/fake/main)
  cache=$($REAL_GIT --git-dir="$SOURCE" rev-parse refs/nucleic-sync/cache/fake/main)
  $REAL_GIT --git-dir="$SOURCE" update-ref -d refs/heads/main
  run_all_sync "$FIXTURE/vanished-main.log"
  assert_contains "$FIXTURE/vanished-main.log" 'WARNING: source-branch=absent child=fake branch=main'
  assert_ref "$SOURCE" refs/nucleic-sync/published/fake/main "$published"
  assert_ref "$SOURCE" refs/nucleic-sync/cache/fake/main "$cache"

  # An explicitly requested branch still fail-stops rather than no-opping.
  sync_expect_failure "$FIXTURE/requested-main.log" main
  assert_contains "$FIXTURE/requested-main.log" 'MISSING_REQUESTED_SOURCE_BRANCH'
}

run_case() {
  local number=$1 description=$2 function=$3 case_log status
  case_log="$ROOT/case-$number.log"
  set +e
  ( set -euo pipefail; "$function" ) >"$case_log" 2>&1
  status=$?
  set -e
  if [[ "$status" -eq 0 ]]; then
    printf 'ok %s - %s\n' "$number" "$description"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    printf 'not ok %s - %s\n' "$number" "$description"
    sed 's/^/  /' "$case_log"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

printf '1..13\n'
run_case 1 'first publication and two complete no-ops' scenario_1
run_case 2 'monorepo-only fast-forward and two complete no-ops' scenario_2
run_case 3 'child-only inbound merge branch and idempotent PR' scenario_3
run_case 4 'merge-commit inbound convergence and two no-ops' scenario_4
run_case 5 'squashed inbound has a distinct fail-stop' scenario_5
run_case 6 'concurrent source and child work converges through inbound' scenario_6
run_case 7 'post-child-push crash heals published state' scenario_7
run_case 8 'overlapping runs contend without force-pushing' scenario_8
run_case 9 'force-pushed child dev has a distinct fail-stop' scenario_9
run_case 10 'deleted cache refuses silent re-baselining' scenario_10
run_case 11 'main exports only and rejects child-only commits' scenario_11
run_case 12 'an absent source branch is skipped, not a fail-stop' scenario_12
printf 'ok 13 - tag propagation # SKIP reconcile.sh exposes no scriptable tag mode\n'
SKIP_COUNT=$((SKIP_COUNT + 1))

printf '\nsummary: %d passed, %d failed, %d skipped\n' "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
