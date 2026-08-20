#!/usr/bin/env bash
# shellcheck shell=bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
readonly SCRIPT_DIR
readonly PROJECTIONS_FILE="${NUCLEIC_SYNC_PROJECTIONS:-$SCRIPT_DIR/projections.toml}"
readonly GIT_BIN="${GIT_BIN:-git}"
readonly BASH_BIN="${BASH_BIN:-$BASH}"
readonly PYTHON_BIN="${PYTHON_BIN:-python3}"
readonly GITLEAKS_BIN="${GITLEAKS_BIN:-gitleaks}"
readonly TRUFFLEHOG_BIN="${TRUFFLEHOG_BIN:-trufflehog}"

CHILD_SELECTOR=""
SOURCE_REF_SELECTOR=""
PRE_PUBLISH_CHILD=""
DRY_RUN=0
KEEP_SCRATCH=0
SCRATCH_ROOT=""
RUN_REF_ROOT=""
MIRROR=""
FETCH_COUNTER=0
CHILD_GIT_SSH_COMMAND=""
HEARTBEAT_SSH_COMMAND=""
GITEA_HTTP_STATUS=""
GITEA_RESPONSE_FILE=""
OPEN_PR_NUMBER=""
FETCHED_SHA=""
SPLIT_SHA=""
CACHE_COMMIT=""
SCAN_ALLOWLIST=""
MUTATED=0

declare -a PROJECTION_ROWS=()
declare -a SELECTED_ROWS=()
declare -A COMPLETED_SCANS=()

log() {
  printf '[subtree-sync] %s\n' "$*"
}

die() {
  printf '[subtree-sync] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: reconcile.sh [--child NAME] [--source-ref REF] [--dry-run]
                    [--pre-publish NAME]

  --child NAME          Reconcile only NAME (disabled projections still skip).
  --source-ref REF      Limit work to dev or main (refs/heads/* is accepted).
                        Without it, a branch the monorepo lacks is skipped; with
                        it, that branch is a fail-stop.
  --dry-run             Fetch and decide, but do not mutate remote refs or PRs.
  --pre-publish NAME    Reconcile NAME and force its full-history secret scan.
EOF
}

while (($#)); do
  case "$1" in
    --child)
      (($# >= 2)) || die "--child requires a value"
      CHILD_SELECTOR=$2
      shift 2
      ;;
    --source-ref)
      (($# >= 2)) || die "--source-ref requires a value"
      SOURCE_REF_SELECTOR=$2
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --pre-publish)
      (($# >= 2)) || die "--pre-publish requires a child name"
      PRE_PUBLISH_CHILD=$2
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [[ -n "$PRE_PUBLISH_CHILD" ]]; then
  if [[ -n "$CHILD_SELECTOR" && "$CHILD_SELECTOR" != "$PRE_PUBLISH_CHILD" ]]; then
    die "--child and --pre-publish must name the same child"
  fi
  CHILD_SELECTOR=$PRE_PUBLISH_CHILD
fi

case "$SOURCE_REF_SELECTOR" in
  "") ;;
  dev|refs/heads/dev|refs/remotes/origin/dev) SOURCE_REF_SELECTOR=dev ;;
  main|refs/heads/main|refs/remotes/origin/main) SOURCE_REF_SELECTOR=main ;;
  *) die "--source-ref must identify dev or main, got: $SOURCE_REF_SELECTOR" ;;
esac

[[ -r "$PROJECTIONS_FILE" ]] || die "projection map is not readable: $PROJECTIONS_FILE"

projection_dump="$($PYTHON_BIN - "$PROJECTIONS_FILE" <<'PY'
import sys
import tomllib
import re

path = sys.argv[1]
with open(path, "rb") as handle:
    config = tomllib.load(handle)

if config.get("schema_version") != 1:
    raise SystemExit("unsupported projections.toml schema_version")

allowlist = config.get("scan_allowlist", "")
if not isinstance(allowlist, str):
    raise SystemExit("scan_allowlist must be a string")
print("ALLOWLIST\t" + allowlist)

required = {
    "name", "prefix", "enabled", "branches", "visibility_policy",
    "build_cmd", "ssh_key_secret", "pat_secret", "scan_policy",
}
seen = set()
for child in config.get("children", []):
    missing = sorted(required - child.keys())
    if missing:
        raise SystemExit(f"{child.get('name', '<unnamed>')}: missing {', '.join(missing)}")
    name = child["name"]
    if name in seen:
        raise SystemExit(f"duplicate child: {name}")
    seen.add(name)
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", name):
        raise SystemExit(f"{name}: child name is not ref-safe")
    prefix = child["prefix"]
    if prefix.startswith("/") or prefix.endswith("/") or any(part in {"", ".", ".."} for part in prefix.split("/")):
        raise SystemExit(f"{name}: prefix must be a normalized repo-relative path")
    for key in ("ssh_key_secret", "pat_secret"):
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*", child[key]):
            raise SystemExit(f"{name}: {key} is not a valid environment secret name")
    if child["branches"] != ["dev", "main"]:
        raise SystemExit(f"{name}: branches must be exactly ['dev', 'main']")
    if child["visibility_policy"] not in {"public-candidate", "private"}:
        raise SystemExit(f"{name}: invalid visibility_policy")
    expected_scan = "every-outbound" if child["visibility_policy"] == "public-candidate" else "pre-publish"
    if child["scan_policy"] != expected_scan:
        raise SystemExit(f"{name}: scan_policy must be {expected_scan}")
    values = [
        name,
        child["prefix"],
        "true" if child["enabled"] else "false",
        ",".join(child["branches"]),
        child["visibility_policy"],
        child["ssh_key_secret"],
        child["pat_secret"],
        child["scan_policy"],
    ]
    if any("\t" in str(value) or "\n" in str(value) for value in values):
        raise SystemExit(f"{name}: tabs and newlines are not allowed in sync fields")
    print("CHILD\t" + "\t".join(values))
PY
)"

while IFS=$'\t' read -r kind field1 field2 field3 field4 field5 field6 field7 field8; do
  case "$kind" in
    ALLOWLIST)
      SCAN_ALLOWLIST=$field1
      ;;
    CHILD)
      PROJECTION_ROWS+=("$field1"$'\t'"$field2"$'\t'"$field3"$'\t'"$field4"$'\t'"$field5"$'\t'"$field6"$'\t'"$field7"$'\t'"$field8")
      ;;
  esac
done <<< "$projection_dump"

found_selector=0
for row in "${PROJECTION_ROWS[@]}"; do
  IFS=$'\t' read -r child _prefix enabled _branches _visibility _ssh _pat _scan <<< "$row"
  if [[ -n "$CHILD_SELECTOR" && "$child" != "$CHILD_SELECTOR" ]]; then
    continue
  fi
  found_selector=1
  if [[ "$enabled" != true ]]; then
    log "projection=$child outcome=disabled (no-op)"
    continue
  fi
  SELECTED_ROWS+=("$row")
done

if [[ -n "$CHILD_SELECTOR" && "$found_selector" -eq 0 ]]; then
  die "unknown child: $CHILD_SELECTOR"
fi

# The merged configuration is intentionally inert: do not even touch the mirror
# or heartbeat if every selected projection is disabled.
if ((${#SELECTED_ROWS[@]} == 0)); then
  log "no enabled projections selected; successful no-op"
  exit 0
fi

MIRROR=${NUCLEIC_SYNC_MIRROR:?NUCLEIC_SYNC_MIRROR must name the persistent bare mirror}
readonly MIRROR
source_url=${NUCLEIC_SOURCE_URL:-}
if [[ -z "$source_url" && -f "$MIRROR/config" ]]; then
  source_url=$($GIT_BIN --git-dir="$MIRROR" remote get-url origin 2>/dev/null || true)
fi
[[ -n "$source_url" ]] || die "NUCLEIC_SOURCE_URL is required when the mirror has no origin"

GIT_EXEC_PATH_DIR=$($GIT_BIN --exec-path)
readonly GIT_EXEC_PATH_DIR
if [[ -x "$GIT_EXEC_PATH_DIR/git-subtree" ]]; then
  GIT_SUBTREE_BIN="$GIT_EXEC_PATH_DIR/git-subtree"
else
  GIT_SUBTREE_BIN=$(command -v git-subtree 2>/dev/null || true)
fi
readonly GIT_SUBTREE_BIN
if [[ -z "$GIT_SUBTREE_BIN" || ! -x "$GIT_SUBTREE_BIN" ]]; then
  die "git-subtree is required (install Git's contrib command on the sync runner)"
fi

SCRATCH_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/nucleic-subtree-sync.XXXXXXXX")
RUN_REF_ROOT="refs/nucleic-sync/run/$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"

cleanup() {
  local status=$?
  if [[ -n "$MIRROR" && -d "$MIRROR" ]]; then
    while IFS= read -r temporary_ref; do
      [[ -n "$temporary_ref" ]] || continue
      $GIT_BIN --git-dir="$MIRROR" update-ref -d "$temporary_ref" >/dev/null 2>&1 || true
    done < <($GIT_BIN --git-dir="$MIRROR" for-each-ref --format='%(refname)' "$RUN_REF_ROOT/" 2>/dev/null || true)
    if [[ "$KEEP_SCRATCH" -eq 0 ]]; then
      $GIT_BIN --git-dir="$MIRROR" worktree prune >/dev/null 2>&1 || true
    fi
  fi
  if [[ "$KEEP_SCRATCH" -eq 1 ]]; then
    printf '[subtree-sync] conflict worktree retained at %s\n' "$SCRATCH_ROOT" >&2
  elif [[ -n "$SCRATCH_ROOT" && -d "$SCRATCH_ROOT" ]]; then
    rm -rf -- "$SCRATCH_ROOT"
  fi
  return "$status"
}
trap cleanup EXIT

is_ssh_url() {
  [[ "$1" == ssh://* || "$1" == git@*:* || "$1" == *@*:* ]]
}

configure_transport() {
  local ssh_secret_name=$1
  local remote_url=$2
  local label=$3
  local ssh_key known_hosts key_file known_file ssh_bin host_key_alias_option

  CHILD_GIT_SSH_COMMAND=""
  if ! is_ssh_url "$remote_url"; then
    return
  fi

  ssh_key=${!ssh_secret_name-}
  [[ -n "$ssh_key" ]] || die "$label requires secret $ssh_secret_name"
  key_file="$SCRATCH_ROOT/ssh-$label.key"
  known_file="$SCRATCH_ROOT/ssh-$label.known_hosts"
  install -m 0600 /dev/null "$key_file"
  printf '%s\n' "$ssh_key" > "$key_file"

  known_hosts=${GITEA_SSH_KNOWN_HOSTS:-}
  if [[ -n "$known_hosts" ]]; then
    install -m 0600 /dev/null "$known_file"
    printf '%s\n' "$known_hosts" > "$known_file"
  elif [[ -n "${GITEA_SSH_KNOWN_HOSTS_FILE:-}" && -r "${GITEA_SSH_KNOWN_HOSTS_FILE}" ]]; then
    install -m 0600 "${GITEA_SSH_KNOWN_HOSTS_FILE}" "$known_file"
  else
    die "$label requires a pinned host key in GITEA_SSH_KNOWN_HOSTS or GITEA_SSH_KNOWN_HOSTS_FILE"
  fi

  ssh_bin=${SSH_BIN:-ssh}
  host_key_alias_option=""
  if [[ -n "${GITEA_SSH_HOST_KEY_ALIAS:-}" ]]; then
    host_key_alias_option=" -o HostKeyAlias=$GITEA_SSH_HOST_KEY_ALIAS"
  fi
  CHILD_GIT_SSH_COMMAND="$ssh_bin -i $key_file -o BatchMode=yes -o IdentitiesOnly=yes$host_key_alias_option -o UserKnownHostsFile=$known_file -o StrictHostKeyChecking=yes"
}

git_with_transport() {
  local ssh_command=$1
  shift
  if [[ -n "$ssh_command" ]]; then
    GIT_SSH_COMMAND=$ssh_command "$GIT_BIN" "$@"
  else
    "$GIT_BIN" "$@"
  fi
}

IFS=$'\t' read -r bootstrap_child _ _ _ _ bootstrap_ssh_secret _ _ <<< "${SELECTED_ROWS[0]}"
if [[ -n "${NUCLEIC_SUBTREE_SYNC_BOT_SSH_KEY:-}" ]]; then
  bootstrap_ssh_secret=NUCLEIC_SUBTREE_SYNC_BOT_SSH_KEY
fi
configure_transport "$bootstrap_ssh_secret" "$source_url" "bootstrap-$bootstrap_child"
HEARTBEAT_SSH_COMMAND=$CHILD_GIT_SSH_COMMAND

if [[ "${NUCLEIC_SYNC_MIRROR_REFRESHED:-0}" == 1 ]]; then
  [[ -e "$MIRROR/HEAD" ]] || die "pre-refreshed mirror is missing HEAD: $MIRROR"
  [[ "$($GIT_BIN --git-dir="$MIRROR" rev-parse --is-bare-repository)" == true ]] || die "not a bare mirror: $MIRROR"
  $GIT_BIN --git-dir="$MIRROR" remote set-url origin "$source_url"
  log "using workflow-refreshed bare mirror"
elif [[ ! -e "$MIRROR/HEAD" ]]; then
  [[ ! -e "$MIRROR" ]] || die "mirror path exists but is not a bare Git repository: $MIRROR"
  mkdir -p -- "$(dirname -- "$MIRROR")"
  log "creating persistent bare mirror at $MIRROR (one-time clone)"
  git_with_transport "$CHILD_GIT_SSH_COMMAND" clone --mirror "$source_url" "$MIRROR"
else
  [[ "$($GIT_BIN --git-dir="$MIRROR" rev-parse --is-bare-repository)" == true ]] || die "not a bare mirror: $MIRROR"
  $GIT_BIN --git-dir="$MIRROR" remote set-url origin "$source_url"
  log "refreshing persistent bare mirror"
  git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" fetch --prune origin
fi
# `clone --mirror` also sets the *push* mirror bit. This repository must remain
# a full fetch mirror, but all writes below are narrow, reviewed refspecs.
$GIT_BIN --git-dir="$MIRROR" config remote.origin.mirror false

export GIT_AUTHOR_NAME=${GIT_AUTHOR_NAME:-Nucleic subtree sync}
export GIT_AUTHOR_EMAIL=${GIT_AUTHOR_EMAIL:-nucleic-sync@invalid}
export GIT_COMMITTER_NAME=${GIT_COMMITTER_NAME:-Nucleic subtree sync}
export GIT_COMMITTER_EMAIL=${GIT_COMMITTER_EMAIL:-nucleic-sync@invalid}

child_remote_url() {
  local child=$1
  local override_name normalized
  normalized=$(printf '%s' "$child" | tr '[:lower:]-' '[:upper:]_')
  override_name="NUCLEIC_SYNC_CHILD_URL_$normalized"
  if [[ -n "${!override_name-}" ]]; then
    printf '%s\n' "${!override_name}"
  elif [[ -n "${NUCLEIC_CHILD_REMOTE_BASE:-}" ]]; then
    printf '%s/%s.git\n' "${NUCLEIC_CHILD_REMOTE_BASE%/}" "$child"
  else
    printf '%s@%s:%s/%s.git\n' "${GITEA_SSH_USER:-git}" "${GITEA_SSH_HOST:?GITEA_SSH_HOST is required}" "${OWNER:?OWNER is required}" "$child"
  fi
}

fetch_origin_ref() {
  local remote_ref=$1
  local required=$2
  local label=$3
  local line destination

  FETCHED_SHA=""
  line=$(git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" ls-remote --refs origin "$remote_ref")
  if [[ -z "$line" ]]; then
    if [[ "$required" == required ]]; then
      die "$label is missing on the monorepo remote: $remote_ref"
    fi
    return
  fi
  FETCHED_SHA=${line%%[[:space:]]*}
  ((FETCH_COUNTER += 1))
  destination="$RUN_REF_ROOT/origin/$FETCH_COUNTER"
  git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" fetch --no-tags origin "$remote_ref:$destination" >/dev/null
  $GIT_BIN --git-dir="$MIRROR" cat-file -e "$FETCHED_SHA^{commit}"
}

fetch_child_head() {
  local child_url=$1
  local branch=$2
  local line destination

  FETCHED_SHA=""
  line=$(git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" ls-remote --heads "$child_url" "refs/heads/$branch")
  if [[ -z "$line" ]]; then
    return
  fi
  FETCHED_SHA=${line%%[[:space:]]*}
  ((FETCH_COUNTER += 1))
  destination="$RUN_REF_ROOT/child/$FETCH_COUNTER"
  git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" fetch --no-tags "$child_url" "refs/heads/$branch:$destination" >/dev/null
  $GIT_BIN --git-dir="$MIRROR" cat-file -e "$FETCHED_SHA^{commit}"
}

is_ancestor() {
  [[ -n "$1" && -n "$2" ]] && $GIT_BIN --git-dir="$MIRROR" merge-base --is-ancestor "$1" "$2"
}

remove_worktree() {
  local path=$1
  $GIT_BIN --git-dir="$MIRROR" worktree remove "$path"
}

run_git_subtree() {
  local worktree=$1
  shift

  # Debian/Ubuntu install git-subtree with a /bin/sh shebang. dash imposes a
  # fixed 1,000-function recursion limit, while git-subtree recursively repairs
  # rev-list boundary ordering in check_parents(). A sufficiently deep source
  # history therefore exits 129 before the split completes. This script already
  # requires Bash, so invoke git-subtree with that same interpreter explicitly.
  # Git normally supplies these two environment adjustments when it dispatches
  # `git subtree`; reproduce them for the direct script invocation.
  (
    cd -- "$worktree"
    PATH="$GIT_EXEC_PATH_DIR:$PATH" GIT_EXEC_PATH="$GIT_EXEC_PATH_DIR" \
      "$BASH_BIN" "$GIT_SUBTREE_BIN" "$@"
  )
}

compute_split_and_publish_cache() {
  local child=$1
  local prefix=$2
  local branch=$3
  local source_tip=$4
  local cache_ref=$5
  local cache_tip=$6
  local attempt base worktree split_output candidate latest_cache

  for attempt in 1 2 3 4 5; do
    base=${cache_tip:-$source_tip}
    worktree="$SCRATCH_ROOT/cache-$child-$branch-$attempt"
    $GIT_BIN --git-dir="$MIRROR" worktree add --detach "$worktree" "$base" >/dev/null

    if ! $GIT_BIN --git-dir="$MIRROR" cat-file -e "$source_tip:$prefix" 2>/dev/null; then
      remove_worktree "$worktree"
      die "projection=$child branch=$branch prefix is absent at source $source_tip: $prefix"
    fi

    if ! is_ancestor "$source_tip" "$base"; then
      if ! $GIT_BIN -C "$worktree" merge --no-edit "$source_tip"; then
        conflict_paths=$($GIT_BIN -C "$worktree" diff --name-only --diff-filter=U)
        $GIT_BIN -C "$worktree" merge --abort >/dev/null 2>&1 || true
        remove_worktree "$worktree"
        die "CACHE_SOURCE_MERGE_CONFLICT child=$child branch=$branch cache=${cache_tip:-none} source=$source_tip paths=${conflict_paths:-unknown}"
      fi
    fi

    if ! split_output=$(run_git_subtree "$worktree" split --prefix="$prefix" --rejoin); then
      remove_worktree "$worktree"
      die "git subtree split --rejoin failed for child=$child branch=$branch"
    fi
    SPLIT_SHA=${split_output##*$'\n'}
    $GIT_BIN --git-dir="$MIRROR" cat-file -e "$SPLIT_SHA^{commit}" || {
      remove_worktree "$worktree"
      die "git subtree split returned a non-commit for child=$child branch=$branch: $SPLIT_SHA"
    }
    candidate=$($GIT_BIN -C "$worktree" rev-parse HEAD)
    CACHE_COMMIT=$candidate

    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "dry-run: would publish cache child=$child branch=$branch cache=$candidate split=$SPLIT_SHA"
      remove_worktree "$worktree"
      return
    fi

    if [[ -n "$cache_tip" && "$candidate" == "$cache_tip" ]]; then
      log "cache-lock=unchanged child=$child branch=$branch cache=$candidate split=$SPLIT_SHA"
      remove_worktree "$worktree"
      return
    fi

    if git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" push origin "$candidate:$cache_ref"; then
      MUTATED=1
      log "cache-lock=acquired child=$child branch=$branch cache=$candidate split=$SPLIT_SHA"
      remove_worktree "$worktree"
      return
    fi

    remove_worktree "$worktree"
    log "cache-lock=contended child=$child branch=$branch attempt=$attempt; refetching and retrying"
    fetch_origin_ref "$cache_ref" required "cache ref after competing push"
    latest_cache=$FETCHED_SHA
    cache_tip=$latest_cache
  done
  die "CACHE_LOCK_RETRY_EXHAUSTED child=$child branch=$branch"
}

materialize_scan_allowlist() {
  local source_tip=$1
  local output_path=$2
  if [[ -z "$SCAN_ALLOWLIST" ]]; then
    return
  fi
  if [[ "$SCAN_ALLOWLIST" == /* || "$SCAN_ALLOWLIST" == ../* || "$SCAN_ALLOWLIST" == */../* ]]; then
    die "scan_allowlist must be a repo-relative path without '..': $SCAN_ALLOWLIST"
  fi
  if ! $GIT_BIN --git-dir="$MIRROR" show "$source_tip:$SCAN_ALLOWLIST" > "$output_path"; then
    die "configured scan allowlist is absent at $source_tip: $SCAN_ALLOWLIST"
  fi
}

run_secret_scan() {
  local child=$1
  local branch=$2
  local split_sha=$3
  local source_tip=$4
  local scan_key="$child:$branch:$split_sha"
  local scan_repo scan_checkout config_path
  local -a gitleaks_args

  if [[ "${NUCLEIC_SYNC_SKIP_SCAN:-0}" == 1 ]]; then
    log "secret-scan=skipped-by-harness child=$child branch=$branch"
    COMPLETED_SCANS["$scan_key"]=1
    return
  fi
  if [[ -n "${COMPLETED_SCANS[$scan_key]:-}" ]]; then
    return
  fi
  command -v "$GITLEAKS_BIN" >/dev/null 2>&1 || die "gitleaks binary not found: $GITLEAKS_BIN"
  command -v "$TRUFFLEHOG_BIN" >/dev/null 2>&1 || die "trufflehog binary not found: $TRUFFLEHOG_BIN"

  scan_repo="$SCRATCH_ROOT/scan-$child-$branch.git"
  scan_checkout="$SCRATCH_ROOT/scan-$child-$branch"
  $GIT_BIN init --bare --initial-branch=main "$scan_repo" >/dev/null
  $GIT_BIN --git-dir="$MIRROR" push "$scan_repo" "$split_sha:refs/heads/main" >/dev/null
  $GIT_BIN --git-dir="$scan_repo" symbolic-ref HEAD refs/heads/main
  $GIT_BIN clone --quiet "$scan_repo" "$scan_checkout"

  gitleaks_args=(git --redact --no-banner)
  if [[ -n "$SCAN_ALLOWLIST" ]]; then
    config_path="$SCRATCH_ROOT/gitleaks-$child-$branch.toml"
    materialize_scan_allowlist "$source_tip" "$config_path"
    gitleaks_args+=(--config "$config_path")
  fi
  gitleaks_args+=("$scan_repo")

  log "secret-scan=gitleaks child=$child branch=$branch split=$split_sha"
  "$GITLEAKS_BIN" "${gitleaks_args[@]}"
  log "secret-scan=trufflehog child=$child branch=$branch split=$split_sha"
  "$TRUFFLEHOG_BIN" git "file://$scan_checkout" --fail --no-update
  COMPLETED_SCANS["$scan_key"]=1
}

run_outbound_gates() {
  local child=$1
  local branch=$2
  local split_sha=$3
  local source_tip=$4
  local scan_policy=$5

  # Deliberately no builds, dependency resolution, or scripts from the synced tree.
  if [[ "$scan_policy" == every-outbound || "$PRE_PUBLISH_CHILD" == "$child" ]]; then
    run_secret_scan "$child" "$branch" "$split_sha" "$source_tip"
  else
    log "gates=metadata-only child=$child branch=$branch scan-policy=$scan_policy (builds run only in unprivileged PR CI)"
  fi
}

push_state_ref() {
  local sha=$1
  local ref=$2
  local label=$3
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: would set $label ref=$ref sha=$sha"
    return
  fi
  if ! git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" push origin "$sha:$ref"; then
    die "STATE_REF_NON_FAST_FORWARD label=$label ref=$ref sha=$sha (retain refs and rerun reconciliation)"
  fi
  MUTATED=1
}

push_child_branch() {
  local child=$1
  local child_url=$2
  local branch=$3
  local split_sha=$4
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: would fast-forward child=$child branch=$branch to $split_sha"
    return
  fi
  if ! git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" push "$child_url" "$split_sha:refs/heads/$branch"; then
    die "CHILD_FAST_FORWARD_REJECTED child=$child branch=$branch split=$split_sha"
  fi
  MUTATED=1
}

urlencode() {
  "$PYTHON_BIN" -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

gitea_request() {
  local method=$1
  local endpoint=$2
  local payload=$3
  local pat=$4
  local -a command_args

  GITEA_RESPONSE_FILE="$SCRATCH_ROOT/gitea-response-$RANDOM.json"
  command_args=(-sS -o "$GITEA_RESPONSE_FILE" -w '%{http_code}' -X "$method"
    -H "Authorization: token $pat" -H 'Accept: application/json')
  if [[ -n "$payload" ]]; then
    command_args+=(-H 'Content-Type: application/json' --data-binary "$payload")
  fi
  command_args+=("$endpoint")

  if [[ -n "${GITEA_API_STUB:-}" ]]; then
    GITEA_HTTP_STATUS=$("$GITEA_API_STUB" "${command_args[@]}") || die "GITEA_API_STUB transport failed for $method $endpoint"
  else
    GITEA_HTTP_STATUS=$(curl "${command_args[@]}") || die "Gitea API transport failed for $method $endpoint"
  fi
  GITEA_HTTP_STATUS=${GITEA_HTTP_STATUS//$'\n'/}
}

find_open_pr() {
  local child=$1
  local inbound_branch=$2
  local pat=$3
  local encoded_head endpoint

  [[ -n "$pat" ]] || die "child=$child inbound reconciliation requires its PAT secret"
  encoded_head=$(urlencode "${OWNER}:$inbound_branch")
  endpoint="${GITEA_URL%/}/api/v1/repos/$OWNER/$REPO/pulls?state=open&head=$encoded_head&base=dev&limit=50"
  gitea_request GET "$endpoint" "" "$pat"
  [[ "$GITEA_HTTP_STATUS" == 200 ]] || die "Gitea open-PR query failed: HTTP $GITEA_HTTP_STATUS"
  OPEN_PR_NUMBER=$($PYTHON_BIN - "$GITEA_RESPONSE_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
if isinstance(data, list) and data:
    print(data[0].get("number", data[0].get("index", "")))
PY
)
}

upsert_inbound_pr() {
  local child=$1
  local prefix=$2
  local child_head=$3
  local inbound_branch=$4
  local pat=$5
  local title body create_payload edit_payload endpoint

  title="sync: import $child dev into $prefix"
  body="Automated non-squashed git-subtree import from \`$child\` dev at \`$child_head\`."
  body+=$'\n\n'
  body+="**MERGE COMMIT ONLY.** Do not squash or rebase this PR. Those methods destroy the git-subtree join ancestry and permanently wedge the projection. Builds and tests run in ordinary unprivileged PR CI; this sync job never executes child-authored code."
  create_payload=$($PYTHON_BIN -c 'import json,sys; print(json.dumps({"title":sys.argv[1],"body":sys.argv[2],"base":"dev","head":sys.argv[3]}))' "$title" "$body" "${OWNER}:$inbound_branch")
  edit_payload=$($PYTHON_BIN -c 'import json,sys; print(json.dumps({"title":sys.argv[1],"body":sys.argv[2],"base":"dev"}))' "$title" "$body")

  find_open_pr "$child" "$inbound_branch" "$pat"
  if [[ -n "$OPEN_PR_NUMBER" ]]; then
    endpoint="${GITEA_URL%/}/api/v1/repos/$OWNER/$REPO/pulls/$OPEN_PR_NUMBER"
    gitea_request PATCH "$endpoint" "$edit_payload" "$pat"
    case "$GITEA_HTTP_STATUS" in
      200) log "inbound-pr=updated child=$child number=$OPEN_PR_NUMBER" ;;
      409|422) log "inbound-pr=already-exists child=$child number=$OPEN_PR_NUMBER http=$GITEA_HTTP_STATUS" ;;
      *) die "Gitea PR update failed for child=$child: HTTP $GITEA_HTTP_STATUS" ;;
    esac
    return
  fi

  endpoint="${GITEA_URL%/}/api/v1/repos/$OWNER/$REPO/pulls"
  gitea_request POST "$endpoint" "$create_payload" "$pat"
  case "$GITEA_HTTP_STATUS" in
    200|201) log "inbound-pr=created child=$child" ;;
    409|422) log "inbound-pr=already-exists child=$child http=$GITEA_HTTP_STATUS" ;;
    *) die "Gitea PR creation failed for child=$child: HTTP $GITEA_HTTP_STATUS" ;;
  esac
}

trailer_value() {
  local commit=$1
  local key=$2
  $GIT_BIN --git-dir="$MIRROR" show -s --format=%B "$commit" |
    $GIT_BIN interpret-trailers --parse |
    awk -F': ' -v wanted="$key" '$1 == wanted { value=$2 } END { print value }'
}

check_squashed_inbound() {
  local child=$1
  local source_tip=$2
  local split_sha=$3
  local pat=$4
  local inbound_ref="refs/heads/sync/inbound/$child"
  local inbound_tip recorded_child recorded_source

  fetch_origin_ref "$inbound_ref" optional "inbound branch"
  inbound_tip=$FETCHED_SHA
  [[ -n "$inbound_tip" ]] || return 0
  recorded_child=$(trailer_value "$inbound_tip" Nucleic-Child-Head)
  recorded_source=$(trailer_value "$inbound_tip" Nucleic-Source-Head)
  [[ -n "$recorded_child" ]] || return 0
  if is_ancestor "$recorded_child" "$split_sha"; then
    return
  fi

  # An unchanged source means the PR has simply not landed yet. If dev moved,
  # distinguish an open/rebased branch from a closed squash/rebase merge.
  if [[ "$source_tip" == "$recorded_source" ]]; then
    log "inbound-pr=pending child=$child child-head=$recorded_child"
    return
  fi
  if is_ancestor "$inbound_tip" "$source_tip"; then
    die "SQUASHED_INBOUND_DETECTED child=$child child-head=$recorded_child source=$source_tip split=$split_sha: merged inbound ancestry is absent from the split; follow tools/subtree-sync/README.md#squashed-inbound-recovery"
  fi
  find_open_pr "$child" "sync/inbound/$child" "$pat"
  if [[ -n "$OPEN_PR_NUMBER" ]]; then
    log "inbound-pr=pending child=$child number=$OPEN_PR_NUMBER child-head=$recorded_child"
    return
  fi
  die "SQUASHED_INBOUND_DETECTED child=$child child-head=$recorded_child source=$source_tip split=$split_sha: the prior inbound PR is no longer open and its child head is absent; it was merged by squash/rebase or otherwise lost. Follow tools/subtree-sync/README.md#squashed-inbound-recovery"
}

run_inbound() {
  local child=$1
  local prefix=$2
  local source_tip=$3
  local child_head=$4
  local child_url=$5
  local pat=$6
  local cache_commit=$7
  local inbound_branch="sync/inbound/$child"
  local inbound_ref="refs/heads/$inbound_branch"
  local old_tip worktree message conflict_paths new_tip

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: would rebuild $inbound_branch from source=$source_tip and child=$child_head, then upsert its PR"
    return
  fi

  fetch_origin_ref "$inbound_ref" optional "inbound branch"
  old_tip=$FETCHED_SHA
  worktree="$SCRATCH_ROOT/inbound-$child"
  # The cache commit has the same tree as source dev plus the --rejoin parent
  # that connects the synthetic split history. Starting here is what permits a
  # genuinely non-squashed subtree pull even after a first publication.
  $GIT_BIN --git-dir="$MIRROR" worktree add --detach "$worktree" "$cache_commit" >/dev/null
  message="Sync $child dev into the monorepo

Nucleic-Child: $child
Nucleic-Prefix: $prefix
Nucleic-Child-Head: $child_head
Nucleic-Source-Head: $source_tip"

  if ! git_with_transport "$CHILD_GIT_SSH_COMMAND" -C "$worktree" subtree pull --prefix="$prefix" "$child_url" dev -m "$message"; then
    conflict_paths=$($GIT_BIN -C "$worktree" diff --name-only --diff-filter=U)
    if [[ -n "$conflict_paths" ]]; then
      KEEP_SCRATCH=1
      printf '[subtree-sync] INBOUND_SUBTREE_CONFLICT child=%s source=%s child-head=%s paths:\n%s\n' \
        "$child" "$source_tip" "$child_head" "$conflict_paths" >&2
      return 1
    fi
    remove_worktree "$worktree"
    die "inbound git subtree pull failed for child=$child source=$source_tip child-head=$child_head"
  fi
  new_tip=$($GIT_BIN -C "$worktree" rev-parse HEAD)

  if [[ -n "$old_tip" ]]; then
    git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" push \
      --force-with-lease="$inbound_ref:$old_tip" origin "$new_tip:$inbound_ref"
  else
    git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" push \
      --force-with-lease="$inbound_ref:" origin "$new_tip:$inbound_ref"
  fi
  remove_worktree "$worktree"
  MUTATED=1
  log "inbound-branch=updated child=$child source=$source_tip child-head=$child_head"
  upsert_inbound_pr "$child" "$prefix" "$child_head" "$inbound_branch" "$pat"
}

reconcile_dev() {
  local child=$1 prefix=$2 source_tip=$3 split_sha=$4 child_head=$5 published=$6 child_url=$7 pat=$8 scan_policy=$9 published_ref=${10} cache_commit=${11}

  if [[ -z "$child_head" && -z "$published" ]]; then
    log "decision=a first-publication child=$child branch=dev split=$split_sha"
    run_outbound_gates "$child" dev "$split_sha" "$source_tip" "$scan_policy"
    push_child_branch "$child" "$child_url" dev "$split_sha"
    push_state_ref "$split_sha" "$published_ref" published
  elif [[ -n "$child_head" && "$child_head" == "$split_sha" ]]; then
    log "decision=b converged-or-crash-recovery child=$child branch=dev split=$split_sha"
    if [[ "$published" != "$child_head" ]]; then
      push_state_ref "$child_head" "$published_ref" published
    fi
  elif [[ -n "$published" && "$child_head" == "$published" ]] && is_ancestor "$published" "$split_sha"; then
    log "decision=c monorepo-only-change child=$child branch=dev published=$published split=$split_sha"
    run_outbound_gates "$child" dev "$split_sha" "$source_tip" "$scan_policy"
    push_child_branch "$child" "$child_url" dev "$split_sha"
    push_state_ref "$split_sha" "$published_ref" published
  elif [[ -n "$child_head" ]] && is_ancestor "$child_head" "$split_sha"; then
    log "decision=d child-work-represented-upstream child=$child branch=dev child-head=$child_head split=$split_sha"
    run_outbound_gates "$child" dev "$split_sha" "$source_tip" "$scan_policy"
    push_child_branch "$child" "$child_url" dev "$split_sha"
    push_state_ref "$split_sha" "$published_ref" published
  elif [[ -n "$published" && -n "$child_head" && "$child_head" != "$split_sha" ]] && is_ancestor "$published" "$child_head"; then
    log "decision=e new-child-work-inbound child=$child branch=dev published=$published child-head=$child_head split=$split_sha"
    run_inbound "$child" "$prefix" "$source_tip" "$child_head" "$child_url" "$pat" "$cache_commit"
  elif [[ -n "$published" && -n "$child_head" ]] && ! is_ancestor "$published" "$child_head"; then
    die "FORCE_PUSHED_CHILD_DEV child=$child child-head=$child_head published=$published split=$split_sha: child dev no longer descends from the published ref; refs retained"
  else
    die "DECISION_F_FAIL_STOP child=$child branch=dev source=$source_tip split=$split_sha child-head=${child_head:-absent} published=${published:-absent}: unrelated heads, non-fast-forward history, or child behind published; refs retained"
  fi
}

reconcile_main() {
  local child=$1 source_tip=$2 split_sha=$3 child_head=$4 published=$5 child_url=$6 scan_policy=$7 published_ref=$8

  if [[ -z "$child_head" && -z "$published" ]]; then
    log "decision=a first-publication child=$child branch=main split=$split_sha"
    run_outbound_gates "$child" main "$split_sha" "$source_tip" "$scan_policy"
    push_child_branch "$child" "$child_url" main "$split_sha"
    push_state_ref "$split_sha" "$published_ref" published
  elif [[ -n "$child_head" && "$child_head" == "$split_sha" ]]; then
    log "decision=b converged-or-crash-recovery child=$child branch=main split=$split_sha"
    if [[ "$published" != "$child_head" ]]; then
      push_state_ref "$child_head" "$published_ref" published
    fi
  elif [[ -n "$published" && "$child_head" == "$published" ]] && is_ancestor "$published" "$split_sha"; then
    log "decision=c monorepo-only-change child=$child branch=main published=$published split=$split_sha"
    run_outbound_gates "$child" main "$split_sha" "$source_tip" "$scan_policy"
    push_child_branch "$child" "$child_url" main "$split_sha"
    push_state_ref "$split_sha" "$published_ref" published
  elif [[ -n "$child_head" && "$child_head" != "$published" ]]; then
    die "CHILD_ONLY_MAIN_COMMIT child=$child child-head=$child_head published=${published:-absent} split=$split_sha: main accepts monorepo fast-forwards only"
  else
    die "DECISION_F_FAIL_STOP child=$child branch=main source=$source_tip split=$split_sha child-head=${child_head:-absent} published=${published:-absent}: non-fast-forward or unrelated history; refs retained"
  fi
}

for row in "${SELECTED_ROWS[@]}"; do
  IFS=$'\t' read -r child prefix _enabled branches _visibility ssh_secret pat_secret scan_policy <<< "$row"
  if [[ -n "${NUCLEIC_SUBTREE_SYNC_BOT_SSH_KEY:-}" ]]; then
    ssh_secret=NUCLEIC_SUBTREE_SYNC_BOT_SSH_KEY
  fi
  child_url=$(child_remote_url "$child")
  configure_transport "$ssh_secret" "$child_url" "$child"
  pat=${NUCLEIC_SUBTREE_SYNC_BOT_PAT:-${!pat_secret-}}
  IFS=',' read -r -a child_branches <<< "$branches"

  for branch in "${child_branches[@]}"; do
    if [[ -n "$SOURCE_REF_SELECTOR" && "$branch" != "$SOURCE_REF_SELECTOR" ]]; then
      continue
    fi

    source_ref="refs/heads/$branch"
    cache_ref="refs/nucleic-sync/cache/$child/$branch"
    published_ref="refs/nucleic-sync/published/$child/$branch"
    log "reconcile child=$child branch=$branch prefix=$prefix"

    # A source branch a projection declares but the monorepo does not carry is a
    # skip, not a fail-stop: projections.toml lists dev and main for every child,
    # while the monorepo currently publishes only some of them. Skipping mutates
    # nothing, so the branch resumes reconciliation unchanged once it appears.
    # An explicit --source-ref still fails, so an operator asking for a specific
    # branch never gets a silent no-op.
    fetch_origin_ref "$source_ref" optional "source branch"
    source_tip=$FETCHED_SHA
    fetch_origin_ref "$cache_ref" optional "cache state"
    cache_tip=$FETCHED_SHA
    fetch_origin_ref "$published_ref" optional "published state"
    published=$FETCHED_SHA

    if [[ -z "$source_tip" ]]; then
      if [[ -n "$SOURCE_REF_SELECTOR" ]]; then
        die "MISSING_REQUESTED_SOURCE_BRANCH child=$child branch=$branch: --source-ref named $source_ref but the monorepo remote does not carry it"
      fi
      if [[ -n "$published" || -n "$cache_tip" ]]; then
        log "WARNING: source-branch=absent child=$child branch=$branch published=${published:-none} cache=${cache_tip:-none}: this branch was reconciled before and its source is gone; sync state is retained untouched"
      else
        log "source-branch=absent child=$child branch=$branch: $source_ref is not on the monorepo remote; skipping"
      fi
      continue
    fi

    if [[ -n "$published" && -z "$cache_tip" ]]; then
      die "DELETED_CACHE_REF child=$child branch=$branch published=$published: cache state is missing; never reinitialize it. Follow tools/subtree-sync/README.md#cache-ref-loss--re-baseline"
    fi

    fetch_child_head "$child_url" "$branch"
    child_head=$FETCHED_SHA
    compute_split_and_publish_cache "$child" "$prefix" "$branch" "$source_tip" "$cache_ref" "$cache_tip"
    split_sha=$SPLIT_SHA
    cache_commit=$CACHE_COMMIT

    if [[ "$PRE_PUBLISH_CHILD" == "$child" ]]; then
      run_secret_scan "$child" "$branch" "$split_sha" "$source_tip"
    fi

    if [[ "$branch" == dev ]]; then
      check_squashed_inbound "$child" "$source_tip" "$split_sha" "$pat"
      reconcile_dev "$child" "$prefix" "$source_tip" "$split_sha" "$child_head" "$published" "$child_url" "$pat" "$scan_policy" "$published_ref" "$cache_commit"
    else
      reconcile_main "$child" "$source_tip" "$split_sha" "$child_head" "$published" "$child_url" "$scan_policy" "$published_ref"
    fi
  done
done

update_heartbeat() {
  local outcome=$1
  local heartbeat_ref=refs/nucleic-sync/heartbeat
  local attempt old tree timestamp commit

  CHILD_GIT_SSH_COMMAND=$HEARTBEAT_SSH_COMMAND
  tree=$(printf '' | $GIT_BIN --git-dir="$MIRROR" mktree)
  for attempt in 1 2 3 4 5; do
    fetch_origin_ref "$heartbeat_ref" optional heartbeat
    old=$FETCHED_SHA
    timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [[ -n "$old" ]]; then
      commit=$(printf '%s outcome=%s\n\n' "$timestamp" "$outcome" | $GIT_BIN --git-dir="$MIRROR" commit-tree "$tree" -p "$old")
    else
      commit=$(printf '%s outcome=%s\n\n' "$timestamp" "$outcome" | $GIT_BIN --git-dir="$MIRROR" commit-tree "$tree")
    fi
    if git_with_transport "$CHILD_GIT_SSH_COMMAND" --git-dir="$MIRROR" push origin "$commit:$heartbeat_ref"; then
      log "heartbeat=$timestamp outcome=$outcome commit=$commit"
      return
    fi
    log "heartbeat contention attempt=$attempt; retrying"
  done
  die "HEARTBEAT_UPDATE_FAILED after concurrent retries"
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  log "dry-run complete; heartbeat not mutated"
elif [[ "$MUTATED" -eq 0 ]]; then
  update_heartbeat no-op
else
  update_heartbeat mutated
fi
