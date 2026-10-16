#!/bin/bash
# Nucleic MDM enroll — staged + run by provisioning (docs/MACOS_VM_MDM.md §4). Console user,
# SIP-on; only the /etc/hosts pin uses passwordless sudo. Deliberately not one `sudo bash`.
set -uo pipefail
SHARE="$(cd "$(dirname "$0")" && pwd)"
HOSTNAME_PIN="mdm.nucleic.internal"

# The console user must be the agent account for `open` to reach a real System Settings, and
# for the surface to find the enrollment row. A mismatch means auto-login didn't take — report
# it (this is the auto-login canary) but continue; the surface still has a chance.
CONSOLE_USER="$(/usr/bin/stat -f%Su /dev/console 2>/dev/null || echo unknown)"
echo "[mdm-enroll] console user: $CONSOLE_USER (running as $(/usr/bin/id -un))"

echo "[mdm-enroll] discovering vmnet gateway…"
GW="$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')"
if [ -z "${GW:-}" ]; then
  echo "[mdm-enroll] ERROR: no default gateway (vmnet NAT down?)" >&2; exit 1
fi
# Pin the server DNS name to the gateway so the profile's stable URL resolves (the vmnet
# subnet is not fixed across clones — /etc/hosts is root-writable with SIP on).
sudo /usr/bin/sed -i '' "/[[:space:]]$HOSTNAME_PIN\$/d" /etc/hosts 2>/dev/null || true
printf '%s %s\n' "$GW" "$HOSTNAME_PIN" | sudo /usr/bin/tee -a /etc/hosts >/dev/null
if ! grep -q "[[:space:]]$HOSTNAME_PIN\$" /etc/hosts; then
  echo "[mdm-enroll] ERROR: could not pin $HOSTNAME_PIN in /etc/hosts" >&2; exit 1
fi
echo "[mdm-enroll] pinned $HOSTNAME_PIN -> $GW"

# Nothing else happens here. CA trust is established during the PRECEDING minimal-agent boot,
# in the guest's admin trust domain, because neither route available from this boot works:
# `security add-trusted-cert` raises a SecurityAgent sheet that a root CLI with no GUI app can
# never focus, and a root delivered by a MANUALLY installed configuration profile has not been
# auto-trusted for TLS since macOS Ventura (it installs with SSL trust "no value specified").
# The host verifies that trust — with macOS's own verdict — before it opens the enrollment
# profile (`preflightEnrollment`), so this script only has to make the name resolve.
echo "MDM_ENROLL_STAGED"