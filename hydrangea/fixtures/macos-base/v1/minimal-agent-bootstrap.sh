#!/bin/bash
SHARE="/Volumes/My Shared Files/nucleic-provision"
exec > >(/usr/bin/tee "$SHARE/provision.log") 2>&1
touch "$SHARE/STARTED" 2>/dev/null || true
# The Terminal shell this is typed into is not ours to trust: on a reentrant base it is
# hydrashell, and a live run inherited umask 077 from it. `cp -R` without -p applies the umask
# (and sudo unions it with its own), which installed a 0700/0600 root-owned agent bundle the
# agent user could not execute — launchd EX_CONFIG, then a 300s vsock-ping timeout.
umask 022
PW="$(cat "$SHARE/password")"
CODE=0
run_required() {
  "$@"
  RESULT=$?
  if [ "$RESULT" -ne 0 ]; then
    echo "✗ minimal-agent command failed (exit $RESULT): $*" >&2
    CODE=1
  fi
  return 0
}

printf '%s\n' "$PW" | sudo -S sh -c 'grep -q "includedir /private/etc/sudoers.d" /etc/sudoers || printf "%s\n" "@includedir /private/etc/sudoers.d" >> /etc/sudoers; mkdir -p /etc/sudoers.d; printf "%s\n" "agent ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/nucleic-agent; chmod 0440 /etc/sudoers.d/nucleic-agent' 2>/dev/null || CODE=1

run_required sudo /bin/mkdir -p /usr/local/bin
run_required sudo /bin/cp "$SHARE/hydrashell" /usr/local/bin/hydrashell
run_required sudo /bin/chmod 0755 /usr/local/bin/hydrashell
run_required sudo /usr/bin/dscl . -create "/Users/agent" UserShell /usr/local/bin/hydrashell

AGENT_UID="$(/usr/bin/id -u "agent")"
# A reentrant base has the previous agent running out of the bundle about to be replaced.
sudo /bin/launchctl bootout "gui/$AGENT_UID/xyz.blakeslee.hydrangea.vmagent" 2>/dev/null || true
run_required sudo /bin/rm -rf /Applications/HydrangeaVMAgent.app
run_required sudo /bin/cp -R "$SHARE/HydrangeaVMAgent.app" /Applications/HydrangeaVMAgent.app
sudo /usr/bin/xattr -dr com.apple.quarantine /Applications/HydrangeaVMAgent.app 2>/dev/null || true
# Modes are not covered by the code signature, so normalise them regardless of the umask the
# copy ran under: the LaunchAgent executes this bundle as agent, not root.
run_required sudo /usr/sbin/chown -R root:wheel /Applications/HydrangeaVMAgent.app
run_required sudo /bin/chmod -R u=rwX,go=rX /Applications/HydrangeaVMAgent.app
if ! sudo -u "agent" /bin/test -x /Applications/HydrangeaVMAgent.app/Contents/MacOS/HydrangeaVMAgent; then
  echo "✗ the installed agent is not executable by agent:" >&2
  /bin/ls -le /Applications/HydrangeaVMAgent.app/Contents /Applications/HydrangeaVMAgent.app/Contents/MacOS >&2
  CODE=1
fi
run_required /usr/bin/codesign -v /Applications/HydrangeaVMAgent.app
run_required sudo /bin/cp "$SHARE/xyz.blakeslee.hydrangea.vmagent.plist" "/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist"
run_required sudo /usr/sbin/chown root:wheel "/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist"
run_required sudo /bin/chmod 0644 "/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist"

# Declarative first boot already requests auto-login. Reapplying it is useful for an older
# re-provisioned base, but sysadminctl is not an authoritative readiness signal: it can return
# nonzero when the requested state already exists. The next MDM boot's agent probe is the
# authoritative proof that an Aqua auto-login session came back.
if sudo /usr/sbin/sysadminctl -autologin set -userName "agent" -password "$PW" 2>/dev/null; then
  echo "✓ Auto-login configured for agent."
else
  echo "⚠ Auto-login refresh reported an error; the next-boot agent probe will verify it." >&2
fi
sudo /bin/launchctl bootout "gui/$AGENT_UID/xyz.blakeslee.hydrangea.vmagent" 2>/dev/null || true
# bootstrap may race launchd's automatic /Library/LaunchAgents load. Its exit status is not
# authoritative; the final service lookup below is.
sudo /bin/launchctl bootstrap "gui/$AGENT_UID" "/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist" 2>/dev/null || true
# A loaded service is not a running one: an agent launchd cannot spawn stays loaded in
# "spawn scheduled" with "last exit code = 78: EX_CONFIG", and the only later symptom is the
# next boot's vsock ping timing out. Wait for `state = running` and fail here instead.
AGENT_RUNNING=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
  /bin/sleep 2
  if sudo /bin/launchctl print "gui/$AGENT_UID/xyz.blakeslee.hydrangea.vmagent" 2>/dev/null \
    | /usr/bin/grep -q "state = running"; then
    AGENT_RUNNING=1
    break
  fi
done
run_required sudo /bin/launchctl print "gui/$AGENT_UID/xyz.blakeslee.hydrangea.vmagent"
if [ "$AGENT_RUNNING" -ne 1 ]; then
  echo "✗ the HydrangeaVMAgent LaunchAgent is loaded but not running (see its state and last" >&2
  echo "  exit code above; 78 = EX_CONFIG means launchd could not spawn the executable)." >&2
  /bin/ls -le /Applications/HydrangeaVMAgent.app/Contents/MacOS >&2
  CODE=1
fi

# ── System trust for the Nucleic MDM CA ───────────────────────────────────────────────────
# This boot is the ONLY place the guest can gain trust in our CA, and it must happen before
# any profile is opened (docs/MACOS_VM_MDM.md §2.3). Both of the obvious alternatives are
# closed by Apple, for different reasons:
#
#   * Since Big Sur, an admin-domain trust change requires interactive admin authorization, so
#     `add-trusted-cert` raises a SecurityAgent sheet owned by a root CLI with no GUI app. That
#     sheet never becomes key and defeated five consecutive automated attempts.
#   * Since Ventura, a root delivered by a MANUALLY installed configuration profile is no
#     longer auto-trusted for TLS — it lands in the keychain with SSL trust "no value
#     specified" — so the profile route cannot bootstrap trust either. (Auto-trust survives
#     only for roots delivered BY an MDM, which is the thing we are trying to enrol into.)
#
# So the authorization right that gates the change is relaxed for the length of this boot, the
# change is made, and the right is put back. The relaxation is READ BACK before it is relied
# on: `authorizationdb write` itself needs `system.right.write`, so it can silently no-op and
# leave the prompt exactly where it was — the most likely reason an earlier attempt at this
# route was recorded as "does not work".
# `security add-trusted-cert` is NEVER called here, and must not be re-added. It raises a
# SecurityAgent authorization sheet that has now wedged this build three separate times. The
# sheet is a GUI dialog raised by a root CLI with no GUI app: it never becomes key, so it
# cannot be driven, and it is not a terminal read, so redirecting stdin does not dismiss it.
# The command simply blocks until the whole boot times out. Relaxing the gating right first
# does not help either — `security authorizationdb write com.apple.trust-settings.admin allow`
# silently no-ops on macOS 27 (a live run read the rule straight back and found it unchanged).
#
# What is left is the file the API would have written. `/Library/Security/Trust Settings` is
# root-owned and carries no SIP `restricted` flag, and trustd reads the admin trust domain from
# there — so a plain `cp` establishes the same trust while calling no authorization-gated API
# at all, and `cp`/`chown`/`chmod` cannot prompt.
CA_CERT="$SHARE/nucleic-mdm-ca.cer"
CA_TRUST_PLIST="$SHARE/nucleic-mdm-trust-admin.plist"
ADMIN_TRUST="/Library/Security/Trust Settings/Admin.plist"
CA=0
CAFILE=0

# Hard deadline for anything that could conceivably block. macOS ships no timeout(1), and this
# boot has no way to answer a prompt, so an unbounded command turns a diagnosable failure into
# a silent 15-minute stall. Every `security` invocation below goes through this.
run_bounded() {
  SECS="$1"; shift
  "$@" &
  BPID=$!
  WAITED=0
  while kill -0 "$BPID" 2>/dev/null; do
    if [ "$WAITED" -ge "$SECS" ]; then
      kill -9 "$BPID" 2>/dev/null || true
      # sudo does not forward the kill to its child, and the only `security` this boot runs is
      # the one we just gave up on.
      sudo /usr/bin/killall -9 security 2>/dev/null || true
      echo "  ⚠ timed out after ${SECS}s (likely an unanswerable prompt): $*"
      return 124
    fi
    /bin/sleep 1
    WAITED=$((WAITED + 1))
  done
  wait "$BPID"
}

# Deliberately unredirected: verify-cert's own words are the most useful line in this log when
# trust does not land, and a `>/dev/null` here would also swallow run_bounded's timeout notice.
ca_verified() {
  sudo /usr/bin/killall trustd 2>/dev/null || true
  /bin/sleep 2
  run_bounded 30 sudo /usr/bin/security verify-cert -c "$CA_CERT" -p ssl 2>&1
}

if [ ! -f "$CA_CERT" ] || [ ! -f "$CA_TRUST_PLIST" ]; then
  echo "✗ CA trust: the CA root and/or its trust-settings file were never staged."
else
  # The certificate itself still has to live in a keychain trustd searches — the trust entry
  # references it by fingerprint and does not carry it. `add-certificates` only imports (it
  # sets no trust), which is the part that historically does not prompt; it is bounded anyway,
  # and a timeout here is reported rather than fatal, because the file write below is the step
  # that actually establishes trust.
  echo "── importing the CA into the System keychain (no trust change) ──"
  run_bounded 60 sudo /usr/bin/security add-certificates \
    -k /Library/Keychains/System.keychain "$CA_CERT" 2>&1 || true

  echo "── writing the admin trust domain directly ──"
  sudo /bin/mkdir -p "$(dirname "$ADMIN_TRUST")" 2>&1 || true
  if [ -f "$ADMIN_TRUST" ]; then
    echo "  NOTE: an Admin.plist already exists and is being replaced; prior admin trust"
    echo "  settings (there should be none on a fresh base) would be lost."
  fi
  sudo /bin/cp "$CA_TRUST_PLIST" "$ADMIN_TRUST" 2>&1 || true
  sudo /usr/sbin/chown root:wheel "$ADMIN_TRUST" 2>&1 || true
  # 0644, not 0600: trustd does not run as root, and trust settings are public information
  # (certificates plus a trust flag) — an unreadable file would simply be ignored.
  sudo /bin/chmod 0644 "$ADMIN_TRUST" 2>&1 || true
  # Two facts, reported separately, because they fail for different reasons and only one of
  # them is actionable from this boot. CAFILE says the trust domain is on disk and the
  # certificate is in the keychain — everything this boot controls. CA says the running system
  # already honours it, which it may not until a restart: the settings are read at trustd
  # start-up, and `killall trustd` is not obviously equivalent to a boot.
  if sudo /bin/test -s "$ADMIN_TRUST"; then CAFILE=1; fi
  if run_bounded 30 sudo /usr/bin/security find-certificate \
    -c "Nucleic MDM Root CA" /Library/Keychains/System.keychain >/dev/null 2>&1
  then
    echo "  the CA is present in the System keychain"
  else
    echo "  ⚠ the CA is NOT in the System keychain — add-certificates did not import it, so"
    echo "    no trust setting can apply to it"
    CAFILE=0
  fi
  if ca_verified; then CA=1; fi
fi

if [ "$CA" -eq 1 ]; then
  echo "✓ CA trust: the Nucleic MDM root verifies for SSL in this guest."
elif [ "$CAFILE" -eq 1 ]; then
  echo "⚠ CA trust: the trust domain is installed and the CA is in the System keychain, but"
  echo "  this running system does not honour it yet. Trust settings are read when trustd"
  echo "  starts, and this boot ends in a shutdown — so the next boot's pre-flight is the"
  echo "  authoritative answer. Continuing rather than failing on a possibly stale verdict."
  echo "── security dump-trust-settings -d ──"
  run_bounded 30 sudo /usr/bin/security dump-trust-settings -d 2>&1 || true
elif [ -f "$CA_CERT" ]; then
  # Distinguish "no trust at all" from "trusted, but not for SSL" — the latter is the Ventura
  # symptom and needs a different fix from the former.
  if run_bounded 30 sudo /usr/bin/security verify-cert -c "$CA_CERT" -p basic 2>&1; then
    echo "✗ CA trust: the root verifies for BASIC but NOT for SSL — an SSL-scoped trust"
    echo "  setting is missing, not the trust record itself."
  else
    echo "✗ CA trust: the root does not verify at all; no admin-domain trust was recorded."
  fi
  echo "── security dump-trust-settings -d ──"
  run_bounded 30 sudo /usr/bin/security dump-trust-settings -d 2>&1 || true
  echo "── $ADMIN_TRUST ──"
  sudo /bin/ls -l "$ADMIN_TRUST" 2>&1 || true
  sudo /usr/bin/plutil -p "$ADMIN_TRUST" 2>&1 | /usr/bin/head -40 || true
fi

test -x /usr/local/bin/hydrashell || CODE=1
test -d /Applications/HydrangeaVMAgent.app || CODE=1
test -f "/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist" || CODE=1
SIP=$(csrutil status 2>/dev/null | grep -qi disabled && echo 1 || echo 0)
APP=$(test -d /Applications/HydrangeaVMAgent.app && echo 1 || echo 0)
LA=$(test -f "/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist" && echo 1 || echo 0)
TCC=$(sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "SELECT count(*) FROM access WHERE service IN ('kTCCServiceScreenCapture','kTCCServiceAccessibility','kTCCServicePostEvent') AND auth_value=2;" 2>/dev/null || echo 0)
printf 'CODE=%s SIP=%s APP=%s LA=%s TCC=%s CA=%s CAFILE=%s\n' \
  "$CODE" "$SIP" "$APP" "$LA" "$TCC" "$CA" "$CAFILE" > "$SHARE/STATUS"
sync
if [ "$CODE" -eq 0 ]; then
  echo "✓ Minimal exec agent ready; shutting down for the MDM policy boot."
else
  echo "✗ Minimal exec-agent pass failed; status and log were synced before shutdown." >&2
fi
sudo shutdown -h now