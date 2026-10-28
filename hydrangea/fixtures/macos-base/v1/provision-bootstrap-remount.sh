#!/bin/bash
# The HID-typed launch can only reach Apple's automount, so that's where we enter.
SHARE="/Volumes/My Shared Files/nucleic-provision"
touch "$SHARE/STARTED" 2>/dev/null || true
# Don't inherit the Terminal shell's umask (a reentrant base's hydrashell ran with 077).
umask 022
PW="$(cat "$SHARE/password")"
# Install durable passwordless sudo for the agent account. Provisioning and later agent turns
# are both non-interactive, so neither can satisfy a password prompt.
printf '%s\n' "$PW" | sudo -S sh -c 'grep -q "includedir /private/etc/sudoers.d" /etc/sudoers || printf "%s\n" "@includedir /private/etc/sudoers.d" >> /etc/sudoers; printf "%s\n" "agent ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/nucleic-agent; chmod 0440 /etc/sudoers.d/nucleic-agent' 2>/dev/null

# Everything below runs from a SPACE-FREE mountpoint. The provisioner hands its own path to
# dozens of shell steps (`$0`-derived asset lookups, log redirection, installer/plist
# tooling); on `/Volumes/My Shared Files/…` each one is a quoting bug waiting to happen.
# Same share, same files — just a mountpoint that can't be word-split. Best effort: if the
# mount doesn't take we stay on the automount path.
if sudo /bin/mkdir -p '/Volumes/nucleic-provision' \
  && sudo /sbin/mount_virtiofs 'nucleic-mount-0' '/Volumes/nucleic-provision' \
  && [ -f '/Volumes/nucleic-provision/provision-macos-guest.sh' ]; then
  SHARE='/Volumes/nucleic-provision'
fi
NUCLEIC_AGENT_PW="$PW" NUCLEIC_PROVISION_NO_SHUTDOWN=1 NUCLEIC_PROVISION_SHARE="$SHARE" /bin/bash "$SHARE/provision-macos-guest.sh" "" "$PW" > "$SHARE/provision.log" 2>&1
CODE=$?
SIP=$(csrutil status 2>/dev/null | grep -qi disabled && echo 1 || echo 0)
APP=$(test -d /Applications/HydrangeaVMAgent.app && echo 1 || echo 0)
LA=$(test -f "/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist" && echo 1 || echo 0)
TCC=$(sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "SELECT count(*) FROM access WHERE service IN ('kTCCServiceScreenCapture','kTCCServiceAccessibility','kTCCServicePostEvent') AND auth_value=2;" 2>/dev/null || echo 0)
printf 'CODE=%s SIP=%s APP=%s LA=%s TCC=%s\n' "$CODE" "$SIP" "$APP" "$LA" "$TCC" > "$SHARE/STATUS"
sync
if [ "$CODE" -eq 0 ]; then
  echo "✓ Full provisioning completed; shutting down cleanly for base publication."
else
  echo "✗ Full provisioning failed (exit $CODE); status and log were synced before shutdown." >&2
fi
sudo /sbin/umount '/Volumes/nucleic-provision' 2>/dev/null || true
sudo /bin/rmdir '/Volumes/nucleic-provision' 2>/dev/null || true
# Last terminal step: wipe the screen and scrollback so the sealed base's Terminal shows no
# trace of the provisioning run.
clear
sudo shutdown -h now