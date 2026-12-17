#!/usr/bin/env bash
#
# Build guest/NucleicVMAgent into a signed HydrangeaVMAgent.app bundle, ready to be baked into the
# macOS-VM golden base image (docs/MACOS_VM_NATIVE_AGENT.md §11).
#
#   ./scripts/build-vm-agent.sh [output-dir]        # default output: guest/NucleicVMAgent/dist
#
# Signing: TCC keys its grants to the app's DESIGNATED REQUIREMENT, and an ad-hoc signature changes
# identity every build — so a pre-inserted TCC row would stop matching after a rebuild. Sign with a
# stable identity via $NUCLEIC_VMAGENT_SIGN_IDENTITY (a Developer ID, or a self-signed code-signing
# cert in the login keychain). Falls back to ad-hoc WITH A WARNING so a first local round-trip still
# works (you must re-provision TCC after every ad-hoc rebuild).
#
# Runs on the HOST (needs the Swift toolchain); the produced .app runs inside the GUEST. Stage the
# app next to scripts/provision-macos-guest.sh (or in the shared workspace) when provisioning.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$REPO_ROOT/guest/NucleicVMAgent"
OUT_DIR="${1:-$PKG_DIR/dist}"
APP="$OUT_DIR/HydrangeaVMAgent.app"
IDENTITY="${NUCLEIC_VMAGENT_SIGN_IDENTITY:-}"

# Per-mount scratch dir (keyed on the guest package's own path) so a build off the VM's
# virtiofs share doesn't poison the host's guest/NucleicVMAgent/.build. See scripts/lib/build-scratch.sh.
bash "$REPO_ROOT/scripts/lib/guard-swift-cache.sh" "$PKG_DIR"
SCRATCH_ARGS="$(bash "$REPO_ROOT/scripts/lib/build-scratch.sh" "$PKG_DIR")"

echo "▸ Building HydrangeaVMAgent (release) …"
swift build $SCRATCH_ARGS --package-path "$PKG_DIR" -c release
BIN="$(swift build $SCRATCH_ARGS --package-path "$PKG_DIR" -c release --show-bin-path)/HydrangeaVMAgent"
[ -x "$BIN" ] || { echo "✗ build produced no binary at $BIN" >&2; exit 1; }

echo "▸ Assembling $APP …"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$PKG_DIR/Packaging/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/HydrangeaVMAgent"
# The LaunchAgent plist rides along so the provisioner can install it from one staged directory.
cp "$PKG_DIR/Packaging/xyz.blakeslee.hydrangea.vmagent.plist" "$OUT_DIR/"

# ── The Endpoint Security client (platform plan C4; docs/MACOS_VM_NATIVE_AGENT.md §15) ──────────────
# HydrangeaVMAgentES is a root LaunchDaemon in its own bundle nested at Contents/Helpers/, so it can
# carry the provisioning profile that authorizes the restricted endpoint-security.client entitlement.
# Embedded ONLY when $NUCLEIC_VMAGENT_ES_PROFILE names that profile (a Developer ID profile for
# release builds, or a Development profile listing the VM's provisioning UDID for an acceptance run)
# AND a real identity signs: a restricted entitlement without its profile makes AMFI kill the process,
# and Endpoint Security refuses an ad-hoc client anyway. Without them the agent ships as before and
# the host reports the guest as shell-only (es:notInstalled).
ES_PROFILE="${NUCLEIC_VMAGENT_ES_PROFILE:-}"
ES_BUNDLE_ID="xyz.blakeslee.hydrangea.vmagent.es"
ES_HELPER="$APP/Contents/Helpers/HydrangeaVMAgentES.app"
rm -f "$OUT_DIR/$ES_BUNDLE_ID.plist"
if [ -n "$ES_PROFILE" ]; then
  [ -f "$ES_PROFILE" ] || { echo "✗ NUCLEIC_VMAGENT_ES_PROFILE=$ES_PROFILE does not exist" >&2; exit 1; }
  [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ] || {
    echo "✗ the Endpoint Security helper needs a real signing identity (NUCLEIC_VMAGENT_SIGN_IDENTITY)" >&2
    exit 1
  }
  ES_BIN="$(dirname "$BIN")/HydrangeaVMAgentES"
  [ -x "$ES_BIN" ] || { echo "✗ build produced no HydrangeaVMAgentES at $ES_BIN" >&2; exit 1; }
  ES_WORK="$(mktemp -d)"
  trap 'rm -rf "$ES_WORK"' EXIT
  security cms -D -i "$ES_PROFILE" > "$ES_WORK/profile.plist" \
    || { echo "✗ could not decode $ES_PROFILE" >&2; exit 1; }
  TEAM_ID="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$ES_WORK/profile.plist" 2>/dev/null)"
  PROFILE_APP_ID="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$ES_WORK/profile.plist" 2>/dev/null)"
  PROFILE_ES="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.endpoint-security.client' "$ES_WORK/profile.plist" 2>/dev/null)"
  [ -n "$TEAM_ID" ] || { echo "✗ $ES_PROFILE names no TeamIdentifier" >&2; exit 1; }
  [ "$PROFILE_APP_ID" = "$TEAM_ID.$ES_BUNDLE_ID" ] || {
    echo "✗ $ES_PROFILE is for '$PROFILE_APP_ID', not '$TEAM_ID.$ES_BUNDLE_ID'" >&2; exit 1; }
  [ "$PROFILE_ES" = "true" ] || {
    echo "✗ $ES_PROFILE does not grant com.apple.developer.endpoint-security.client" >&2; exit 1; }

  echo "▸ Assembling the Endpoint Security helper (team $TEAM_ID) …"
  mkdir -p "$ES_HELPER/Contents/MacOS"
  cp "$PKG_DIR/Packaging/ES-Info.plist" "$ES_HELPER/Contents/Info.plist"
  cp "$ES_BIN" "$ES_HELPER/Contents/MacOS/HydrangeaVMAgentES"
  cp "$ES_PROFILE" "$ES_HELPER/Contents/embedded.provisionprofile"
  cat > "$ES_WORK/es.entitlements" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.developer.endpoint-security.client</key>
    <true/>
    <key>com.apple.application-identifier</key>
    <string>$TEAM_ID.$ES_BUNDLE_ID</string>
    <key>com.apple.developer.team-identifier</key>
    <string>$TEAM_ID</string>
</dict>
</plist>
ENT
  # Nested code is signed before the bundle that contains it.
  codesign --force --options runtime --entitlements "$ES_WORK/es.entitlements" --sign "$IDENTITY" "$ES_HELPER"
  cp "$PKG_DIR/Packaging/$ES_BUNDLE_ID.plist" "$OUT_DIR/"
  echo "  ✓ embedded $ES_HELPER (endpoint-security.client, profile $(basename "$ES_PROFILE"))."
else
  echo "  • no NUCLEIC_VMAGENT_ES_PROFILE — the Endpoint Security helper is not embedded (guest stays shell-only)."
fi

echo "▸ Signing …"
if [ -n "$IDENTITY" ]; then
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
  echo "  ✓ signed with '$IDENTITY' (hardened runtime)."
else
  codesign --force --sign - "$APP"
  echo "  ⚠ AD-HOC signed (set NUCLEIC_VMAGENT_SIGN_IDENTITY for a stable identity)." >&2
  echo "    An ad-hoc identity changes EVERY build, so the guest's pre-granted TCC rows stop" >&2
  echo "    matching after a rebuild — re-run provisioning Phase 7d after installing this build." >&2
fi
# Never let a quarantine xattr ride into the guest (the app is never downloaded, but be safe).
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

codesign --verify --deep "$APP"
echo "✓ $APP"
echo "  Stage it for provisioning: copy $OUT_DIR/* next to scripts/provision-macos-guest.sh in the guest."
