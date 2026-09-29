#!/bin/bash
#
# Base seal — silence system-app notifications and dismiss everything already delivered.
#
# Runs INSIDE a macOS guest, as the auto-login user (NOT root), over the vsock exec channel at the very
# end of the base's readiness boot, immediately before the clean power-off that seals the base. Every
# clone boots from that disk, so whatever this leaves in the notification store is what every clone
# starts with.
#
# Why here and not in provision-macos-guest.sh: both stores live in usernoted's group container,
# which macOS guards as another app's data. The HID-driven provisioning Terminal has no Full Disk
# Access and is refused ("authorization denied"); the in-guest agent has FDA (Lane B / Lane A policy),
# and the bash it spawns inherits that as its responsible process.
#
# Two passes:
#
#   1. Per-app switch OFF for Apple's own notification sources (`com.apple.*`, `_SYSTEM_CENTER_:*`),
#      except Safari/WebKit so browser (web push) notifications keep working; third-party apps are
#      never touched. On macOS 27 the per-app settings are the `apps` array of
#      group.com.apple.usernoted.plist, and bit 25 (0x2000000) of each entry's `flags` is the
#      System Settings "Allow notifications" switch; bits 1–2 (0x6) are badges/sounds. This sticks for
#      every app System Settings lists. It does NOT stick for hidden system agents whose
#      UserNotifications bundle sets UNSuppressUserAuthorizationPrompt (BTMNotificationAgent,
#      SoftwareUpdateNotification, …): usernoted re-authorizes those every time they connect. No
#      non-MDM override exists for them — a hand-written /Library/Managed Preferences file is wiped at
#      boot and legacy dscl MCX is ignored — so pass 2 is what keeps their alerts off a clone's screen.
#
#   2. Dismiss every delivered/pending notification by emptying usernoted's db2 store, then restart
#      usernoted + NotificationCenter so nothing is still held on screen. This is what removes a
#      persistent alert posted during provisioning (e.g. BTM's "… Extensions Added"), which would
#      otherwise be re-presented at every clone login.
#
# Machine-readable markers on stdout (the host logs these; they never gate the seal):
#   NOTIF_SETTINGS disabled=<n> kept=<n> skipped=<reason>   pass 1 outcome
#   NOTIF_DELIVERED before=<n> after=<n>                     pass 2 outcome (after=0 is the goal)
#   QUIET_NOTIFICATIONS_OK  /  QUIET_NOTIFICATIONS_FAIL: <reason>

set -u

GROUP="$HOME/Library/Group Containers/group.com.apple.usernoted"
PREFS="$GROUP/Library/Preferences/group.com.apple.usernoted.plist"
DB="$GROUP/db2/db"
PB=/usr/libexec/PlistBuddy

# "Allow notifications" | sounds | badges.
CLEAR_MASK=$(( 0x2000000 | 0x4 | 0x2 ))

# ── Pass 1: per-app switch ───────────────────────────────────────────────────────────────────────
disabled=0
kept=0
skipped=""
if [ ! -f "$PREFS" ]; then
  skipped="no-prefs"
else
  tmp="$(mktemp -t nucleic-usernoted)"
  if ! defaults export "$PREFS" "$tmp" 2>/dev/null; then
    skipped="export-failed"
  else
    i=0
    while bundle="$("$PB" -c "Print :apps:$i:bundle-id" "$tmp" 2>/dev/null)"; do
      case "$bundle" in
        com.apple.Safari*|com.apple.WebKit*)
          kept=$((kept + 1)) ;;
        com.apple.*|_SYSTEM_CENTER_:*)
          if flags="$("$PB" -c "Print :apps:$i:flags" "$tmp" 2>/dev/null)"; then
            new=$(( flags & ~CLEAR_MASK ))
            if [ "$new" != "$flags" ]; then
              "$PB" -c "Set :apps:$i:flags $new" "$tmp" 2>/dev/null && disabled=$((disabled + 1))
            fi
          fi ;;
        *)
          kept=$((kept + 1)) ;;
      esac
      i=$((i + 1))
    done
    if [ "$disabled" -gt 0 ] && ! defaults import "$PREFS" "$tmp" 2>/dev/null; then
      skipped="import-failed"
      disabled=0
    fi
  fi
  rm -f "$tmp"
fi
echo "NOTIF_SETTINGS disabled=$disabled kept=$kept skipped=${skipped:-none}"

# usernoted caches the settings; restart it so they take effect, and give the auto-authorizing agents
# a moment to reconnect (and re-post, if they are going to) BEFORE the store is emptied below.
killall usernoted 2>/dev/null || true
sleep 3

# ── Pass 2: dismiss everything delivered ─────────────────────────────────────────────────────────
count_delivered() {
  /usr/bin/sqlite3 "$DB" "SELECT count(*) FROM record;" 2>/dev/null || echo "?"
}
before="$(count_delivered)"
# `record` holds delivered notifications, `requests` pending ones; `delivered`/`displayed` are its
# presentation bookkeeping. `app` (the registrations) and `categories` stay, so nothing re-registers.
/usr/bin/sqlite3 "$DB" \
  "DELETE FROM record; DELETE FROM requests; DELETE FROM delivered; DELETE FROM displayed;" \
  2>/dev/null
killall usernoted NotificationCenter 2>/dev/null || true
sleep 1
after="$(count_delivered)"
echo "NOTIF_DELIVERED before=$before after=$after"

if [ "$after" = "0" ]; then
  echo "QUIET_NOTIFICATIONS_OK"
else
  echo "QUIET_NOTIFICATIONS_FAIL: $after delivered notification(s) remain (db unreadable if '?')"
fi
exit 0
