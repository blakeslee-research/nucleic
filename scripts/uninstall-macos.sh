#!/bin/bash
# Wipe a Nucleic install from a Mac, leaving it ready for a clean reinstall.
#
# Nucleic ships as a self-contained .app — no installer, no /usr/local writes — so removal is a
# sweep of the data root, the per-channel app state, and the app bundles. This script does that
# sweep in the order that matters: quit the app and its VMs first (they hold open files under the
# data root), harvest the project list before deleting the database that holds it, then delete.
#
#   ./scripts/uninstall-macos.sh              # dry run: print exactly what would be removed
#   ./scripts/uninstall-macos.sh --apply      # do it
#
# Options:
#   --apply            Actually delete. Without it, nothing is touched.
#   --keep-images      Preserve containers/ and macvms/ (the multi-GB base images and .ipsw
#                      restore images). Everything else still goes. Turns a full rebuild on next
#                      launch into a ~2-minute one.
#   --control          ALSO delete ~/.nucleic/control — the repos Nucleic clones and manages
#                      itself. Refuses if any of them has unpushed commits or a dirty tree
#                      unless --force-control is also given.
#   --force-control    Delete ~/.nucleic/control even with unpushed work. Unrecoverable.
#   --no-prune         Skip pruning stale git worktree registrations from your own repos.
#   --keep-apps        Leave the .app bundles in /Applications.
#   --verbose          Also list paths that are already absent.
#
# BEFORE YOU RUN THIS: if this Mac is paired into a mesh, leave the mesh from inside the app
# first (Settings -> Mesh -> Leave). Leaving tombstones the device on its peers and purges the
# mirrors they hold. Once the data root is gone the app can no longer do that, and every peer
# keeps a dead entry for this Mac forever.

set -euo pipefail

APPLY=0
KEEP_IMAGES=0
WIPE_CONTROL=0
FORCE_CONTROL=0
PRUNE=1
KEEP_APPS=0
VERBOSE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --apply)         APPLY=1 ;;
    --keep-images)   KEEP_IMAGES=1 ;;
    --control)       WIPE_CONTROL=1 ;;
    --force-control) WIPE_CONTROL=1; FORCE_CONTROL=1 ;;
    --no-prune)      PRUNE=0 ;;
    --keep-apps)     KEEP_APPS=1 ;;
    --verbose|-v)    VERBOSE=1 ;;
    -h|--help)       sed -n '2,31p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

[ "$(uname -s)" = "Darwin" ] || { echo "This script is macOS-only." >&2; exit 1; }
[ -n "${HOME:-}" ] && [ -d "$HOME" ] || { echo "HOME is not set to a real directory." >&2; exit 1; }

SUPPORT="$HOME/Library/Application Support"
DATA_ROOT="$SUPPORT/Nucleic"
RUNNER_ROOT="$SUPPORT/NucleicRunner"
CONTROL_ROOT="$HOME/.nucleic/control"
DB="$DATA_ROOT/nucleic.sqlite"

CHANNELS="dev canary beta rc release"
BUNDLE_PREFIX="xyz.blakeslee.nucleic.desktop"
APP_NAMES=("Nucleic.app" "Nucleic Dev.app" "Nucleic Canary.app" "Nucleic Beta.app" "Nucleic RC.app")

# Keychain accounts, from the reverse-DNS constants in Sources/NucleicCore. These are the whole
# key — the items carry no kSecAttrService.
KEYCHAIN_ACCOUNTS=(
  com.nucleic.host.identity
  com.nucleic.host.installid
  com.nucleic.host.relay-credential
  com.nucleic.host.relay-room-credential
  com.nucleic.host.runner-pool-credential
  com.nucleic.device.credential-sealing
  com.nucleic.runner.credential-sealing
  com.nucleic.github.token
  com.nucleic.github.sshPrivateKey
  com.nucleic.github.sshPassphrase
  com.nucleic.github.managedSSHPrivateKey
  com.nucleic.control.anthropic-api-key
  com.nucleic.control.xai-api-key
  com.nucleic.control.openai-api-key
)

RED=$'\033[31m'; YEL=$'\033[33m'; DIM=$'\033[2m'; BLD=$'\033[1m'; OFF=$'\033[0m'
if [ ! -t 1 ]; then RED=""; YEL=""; DIM=""; BLD=""; OFF=""; fi

step() { printf '\n%s==> %s%s\n' "$BLD" "$1" "$OFF"; }
info() { printf '    %s\n' "$1"; }
warn() { printf '    %s%s%s\n' "$YEL" "$1" "$OFF"; }
skip() { printf '    %s%s%s\n' "$DIM" "$1" "$OFF"; }
# Absent paths are the common case on a machine that only ever ran one channel — noise unless asked for.
quiet() { [ "$VERBOSE" -eq 1 ] && skip "$1" || true; }

# Counts paths `del` actually acted on, so a step can say "nothing found" instead of printing
# nothing at all. Reset by the caller before a loop.
HITS=0

# Human-readable size of a path, blank if absent.
size_of() { [ -e "$1" ] && du -sh "$1" 2>/dev/null | cut -f1 || true; }

# Delete a path, honoring dry-run. Refuses anything that isn't under $HOME or /Applications, so a
# mangled variable can't take out the disk.
del() {
  local path="$1" label="${2:-}"
  case "$path" in
    "$HOME"/*|/Applications/*) ;;
    *) warn "refusing to delete outside \$HOME or /Applications: $path"; return 0 ;;
  esac
  [ "$path" != "$HOME" ] && [ "$path" != "/" ] || { warn "refusing: $path"; return 0; }
  [ -e "$path" ] || { quiet "absent   ${label:-$path}"; return 0; }

  local sz; sz="$(size_of "$path")"
  HITS=$((HITS + 1))
  if [ "$APPLY" -eq 1 ]; then
    rm -rf "$path"
    info "deleted  ${label:-$path}${sz:+  ($sz)}"
  else
    info "would rm ${label:-$path}${sz:+  ($sz)}"
  fi
}

printf '%s' "$BLD"
if [ "$APPLY" -eq 1 ]; then
  printf 'Nucleic wipe — APPLYING. This deletes data permanently.\n'
else
  printf 'Nucleic wipe — DRY RUN. Nothing will be modified. Re-run with --apply to execute.\n'
fi
printf '%s' "$OFF"

if [ "$APPLY" -eq 1 ] && [ -t 0 ]; then
  printf '\nDelete Nucleic'"$([ "$WIPE_CONTROL" -eq 1 ] && printf ', INCLUDING the managed repos in ~/.nucleic/control,')"' from this Mac? [type YES] '
  read -r reply
  [ "$reply" = "YES" ] || { echo "Aborted."; exit 1; }
fi

# ---------------------------------------------------------------------------
step "1. Quitting the app and its helpers"
# VM and container processes hold open files under the data root; deleting it underneath them
# leaves half-written bundles and orphaned vz processes.

for ch in $CHANNELS; do
  bid="$BUNDLE_PREFIX.$ch"
  if pgrep -f "$bid" >/dev/null 2>&1 || osascript -e "id of app id \"$bid\"" >/dev/null 2>&1; then
    if [ "$APPLY" -eq 1 ]; then
      osascript -e "quit app id \"$bid\"" >/dev/null 2>&1 || true
      info "quit     $bid"
    else
      info "would quit $bid"
    fi
  fi
done

[ "$APPLY" -eq 1 ] && sleep 3 || true

for proc in nucleic-power-helper nucleicd HydrangeaVMAgent NucleicVMAgent; do
  if pgrep -x "$proc" >/dev/null 2>&1 || pgrep -f "$proc" >/dev/null 2>&1; then
    if [ "$APPLY" -eq 1 ]; then
      pkill -f "$proc" 2>/dev/null || true
      info "killed   $proc"
    else
      info "would kill $proc"
    fi
  fi
done

leftover="$(pgrep -fl 'Nucleic|nucleic-|vmagent' 2>/dev/null | grep -v uninstall-macos || true)"
if [ -n "$leftover" ]; then
  warn "still running — these hold files open under the data root:"
  printf '%s\n' "$leftover" | sed 's/^/      /'
fi

# ---------------------------------------------------------------------------
step "2. Harvesting project roots before the database goes"
# Sessions run in git worktrees under <repo>/.nucleic/worktrees, which live inside YOUR repos,
# outside everything this script deletes. Deleting the data root without pruning leaves those
# repos with worktree registrations pointing at directories that no longer exist.

PROJECT_ROOTS=()
if [ -f "$DB" ] && command -v sqlite3 >/dev/null 2>&1; then
  while IFS= read -r root; do
    [ -n "$root" ] && PROJECT_ROOTS+=("$root")
  done < <(sqlite3 "$DB" "SELECT root_path FROM project;" 2>/dev/null || true)
  info "found ${#PROJECT_ROOTS[@]} registered project(s) in nucleic.sqlite"
elif [ -f "$DB" ]; then
  warn "sqlite3 not available; falling back to a filesystem scan"
else
  skip "no nucleic.sqlite — nothing to harvest"
fi

if [ "${#PROJECT_ROOTS[@]}" -eq 0 ] && [ "$PRUNE" -eq 1 ]; then
  info "scanning \$HOME for .nucleic/worktrees (depth 6)…"
  while IFS= read -r d; do
    PROJECT_ROOTS+=("$(dirname "$(dirname "$d")")")
  done < <(find "$HOME" -maxdepth 6 -type d -name worktrees -path '*/.nucleic/*' \
             -not -path "$HOME/Library/*" -not -path "$CONTROL_ROOT/*" 2>/dev/null || true)
fi

# ---------------------------------------------------------------------------
step "3. Pruning session worktrees from your own repos"
if [ "$PRUNE" -eq 0 ]; then
  skip "skipped (--no-prune)"
elif [ "${#PROJECT_ROOTS[@]}" -eq 0 ]; then
  skip "no projects to prune"
else
  for root in "${PROJECT_ROOTS[@]}"; do
    case "$root" in "$CONTROL_ROOT"/*) continue ;; esac   # handled by --control
    [ -d "$root/.git" ] || [ -f "$root/.git" ] || { skip "not a repo  $root"; continue; }
    info "$root"
    del "$root/.nucleic/worktrees" "  .nucleic/worktrees"
    del "$root/.nucleic/trunk"     "  .nucleic/trunk"
    if [ "$APPLY" -eq 1 ]; then
      git -C "$root" worktree prune 2>/dev/null && info "  worktree registrations pruned" || \
        warn "  git worktree prune failed"
      # Only if nothing else lives there — a project may keep other .nucleic/ state.
      rmdir "$root/.nucleic" 2>/dev/null || true
    else
      info "  would run: git -C '$root' worktree prune"
    fi
  done
fi

# ---------------------------------------------------------------------------
step "4. Data roots"
# NucleicPaths.dataRoot — transcripts, knowledge graphs, the Hydrangea durability store, secrets,
# tailnet state, logs, container images, VM bundles. Every derived path hangs off this one.

if [ "$KEEP_IMAGES" -eq 1 ] && [ -d "$DATA_ROOT" ]; then
  info "preserving images (--keep-images)"
  for entry in "$DATA_ROOT"/*; do
    [ -e "$entry" ] || continue
    case "$(basename "$entry")" in
      containers|macvms) skip "kept     $(basename "$entry")  ($(size_of "$entry"))" ;;
      *) del "$entry" "Nucleic/$(basename "$entry")" ;;
    esac
  done
else
  del "$DATA_ROOT" "Application Support/Nucleic"
fi

del "$RUNNER_ROOT" "Application Support/NucleicRunner"

# ---------------------------------------------------------------------------
step "5. Per-channel preferences, caches and saved state"
# Five channels coexist with distinct bundle IDs; each keeps its own prefs (Sparkle's update
# state included), caches and window state.

HITS=0
for ch in $CHANNELS; do
  bid="$BUNDLE_PREFIX.$ch"
  if [ "$APPLY" -eq 1 ]; then
    defaults delete "$bid" >/dev/null 2>&1 && info "defaults deleted $bid" || true
  else
    defaults read "$bid" >/dev/null 2>&1 && info "would delete defaults $bid" || true
  fi
  del "$HOME/Library/Preferences/$bid.plist"                    "Preferences/$bid.plist"
  del "$HOME/Library/Caches/$bid"                               "Caches/$bid"
  del "$HOME/Library/HTTPStorages/$bid"                         "HTTPStorages/$bid"
  del "$HOME/Library/HTTPStorages/$bid.binarycookies"           "HTTPStorages/$bid.binarycookies"
  del "$HOME/Library/WebKit/$bid"                               "WebKit/$bid"
  del "$HOME/Library/Saved Application State/$bid.savedState"   "SavedState/$bid"
done
[ "$HITS" -eq 0 ] && skip "no per-channel state found" || true
[ "$APPLY" -eq 1 ] && killall cfprefsd 2>/dev/null || true

# ---------------------------------------------------------------------------
step "6. Keychain"
# Two stores are in play. Developer-ID builds put secrets in the DATA-PROTECTION keychain under
# access group L7UDTQ6F5W.xyz.blakeslee.nucleic (KeychainOwnedAccess.swift:38-51) — the `security`
# CLI cannot see or delete those. Older/ad-hoc builds leave items in the legacy login keychain,
# which it can. We clear the legacy ones; the data-protection ones need a note.

legacy_hits=0
for acct in "${KEYCHAIN_ACCOUNTS[@]}"; do
  if security find-generic-password -a "$acct" >/dev/null 2>&1; then
    legacy_hits=$((legacy_hits + 1))
    if [ "$APPLY" -eq 1 ]; then
      while security delete-generic-password -a "$acct" >/dev/null 2>&1; do :; done
      info "deleted  $acct (login keychain)"
    else
      info "would rm $acct (login keychain)"
    fi
  fi
done
[ "$legacy_hits" -eq 0 ] && skip "no items in the legacy login keychain"

warn "Data-protection keychain items are NOT removable from a shell."
info "  Items under access group L7UDTQ6F5W.xyz.blakeslee.nucleic survive this wipe. They are"
info "  inert with the app gone, but a reinstalled Developer-ID build re-adopts them — most"
info "  notably com.nucleic.host.identity, so the Mac keeps its device identity. The file mirror"
info "  under Nucleic/Secrets IS deleted above, which is what ad-hoc builds read."
info "  To truly reset the identity, clear it from inside the app before uninstalling."

# ---------------------------------------------------------------------------
step "7. Login item / launch daemon"
# The Smart Sleep root helper is registered with SMAppService and can outlive the bundle.

found_daemon=0
for ch in $CHANNELS; do
  label="xyz.blakeslee.nucleic.power-helper.$ch"
  if launchctl print "system/$label" >/dev/null 2>&1; then
    found_daemon=1
    warn "registered daemon: $label"
    info "  sudo launchctl bootout system/$label"
  fi
done
# Background mode's login agent ("Start at login") is a per-user SMAppService agent.
for ch in $CHANNELS; do
  label="xyz.blakeslee.nucleic.background.$ch"
  if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
    found_daemon=1
    warn "registered login agent: $label"
    info "  launchctl bootout gui/$(id -u)/$label"
  fi
done
if [ "$found_daemon" -eq 1 ]; then
  info "  Then check System Settings > General > Login Items and remove any leftover entry."
else
  skip "no power-helper daemon registered"
fi

# ---------------------------------------------------------------------------
step "8. Application bundles"
if [ "$KEEP_APPS" -eq 1 ]; then
  skip "skipped (--keep-apps)"
else
  HITS=0
  for app in "${APP_NAMES[@]}"; do
    del "/Applications/$app" "$app"
  done
  [ "$HITS" -eq 0 ] && skip "no Nucleic app bundle in /Applications" || true
fi

# ---------------------------------------------------------------------------
step "9. Nucleic-controlled repos (~/.nucleic/control)"
# Real source repos that Nucleic cloned and manages. Unpushed branches here are unrecoverable.

if [ ! -d "$CONTROL_ROOT" ]; then
  skip "absent   $CONTROL_ROOT"
elif [ "$WIPE_CONTROL" -eq 0 ]; then
  warn "PRESERVED (pass --control to remove): $CONTROL_ROOT  ($(size_of "$CONTROL_ROOT"))"
  for r in "$CONTROL_ROOT"/*/; do
    [ -d "$r" ] || continue
    info "  $(basename "$r")"
  done
else
  dirty=0
  for r in "$CONTROL_ROOT"/*/; do
    [ -d "$r/.git" ] || continue
    name="$(basename "$r")"
    unpushed="$(git -C "$r" log --branches --not --remotes --oneline 2>/dev/null | wc -l | tr -d ' ')"
    changes="$(git -C "$r" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$unpushed" != "0" ] || [ "$changes" != "0" ]; then
      dirty=1
      warn "  $name: $unpushed unpushed commit(s), $changes uncommitted change(s)"
    else
      info "  $name: clean, fully pushed"
    fi
  done

  if [ "$dirty" -eq 1 ] && [ "$FORCE_CONTROL" -eq 0 ]; then
    printf '\n%sRefusing to delete %s — it holds work that exists nowhere else.%s\n' "$RED" "$CONTROL_ROOT" "$OFF"
    printf '%sPush it, or re-run with --force-control to discard it.%s\n' "$RED" "$OFF"
    exit 1
  fi
  del "$CONTROL_ROOT" "~/.nucleic/control"
  rmdir "$HOME/.nucleic" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
printf '\n%s' "$BLD"
if [ "$APPLY" -eq 1 ]; then
  printf 'Done. Reboot (or log out and back in) to clear launchd and preference caches.\n'
else
  printf 'Dry run complete. Re-run with --apply to execute.\n'
fi
printf '%s' "$OFF"
