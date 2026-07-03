#!/usr/bin/env bash
#
# Build a Developer-ID-signed DMG from an already-built channel .app.
#
#   scripts/make-dmg.sh {dev|canary|beta|rc|stable}
#
# Expects dist/<App Name>.app to exist (run scripts/package-app.sh <channel> first).
# Produces a compressed DMG with the standard drag-to-/Applications layout, signed
# with NUCLEIC_SIGN_ID (the DMG itself is signed so Gatekeeper trusts the container;
# notarization of the DMG is a separate step — see scripts/notarize.sh). The DMG file
# name is hyphenated (no spaces) so it works cleanly as a GitHub Release asset and a
# Sparkle appcast URL; the mounted volume name keeps the human-friendly spaced name.

set -euo pipefail

CHANNEL="${1:?usage: make-dmg.sh (dev|canary|beta|rc|stable)}"
SIGN_ID="${NUCLEIC_SIGN_ID:--}"

case "$CHANNEL" in
  dev)    APP_NAME="Nucleic Dev";    SLUG="Nucleic-Dev" ;;
  canary) APP_NAME="Nucleic Canary"; SLUG="Nucleic-Canary" ;;
  beta)   APP_NAME="Nucleic Beta";   SLUG="Nucleic-Beta" ;;
  rc)     APP_NAME="Nucleic RC";     SLUG="Nucleic-RC" ;;
  stable) APP_NAME="Nucleic";        SLUG="Nucleic" ;;
  *) echo "usage: $0 {dev|canary|beta|rc|stable}" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/$APP_NAME.app"
[ -d "$APP" ] || { echo "make-dmg: $APP not found — run scripts/package-app.sh $CHANNEL first" >&2; exit 1; }

# Version comes from the bundle so the DMG name matches what package-app.sh stamped.
plist="$APP/Contents/Info.plist"
SHORT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"

DMG="$ROOT/dist/${SLUG}-${SHORT_VERSION}.${BUILD_NUMBER}.dmg"
STAGE="$(mktemp -d)"
RW_DMG="$(mktemp -u).dmg"     # intermediate read/write image
MNT="$(mktemp -d)"            # explicit mountpoint for the read/write image
# Always tear down: detach the mount (if still attached) and remove the temp dirs/image.
trap 'diskutil unmount force "$MNT" >/dev/null 2>&1 || hdiutil detach "$MNT" -force >/dev/null 2>&1 || true; rm -rf "$STAGE" "$MNT" "$RW_DMG"' EXIT

echo "▸ Staging $APP_NAME.app for DMG"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

echo "▸ Building DMG → $DMG"
rm -f "$DMG"

# Build the image in explicit steps rather than the one-shot `hdiutil create -srcfolder … -format
# UDZO`: that convenience form internally mounts the image through the deprecated
# `hdiutil attach -mountpoint -nobrowse` path, which warns on recent macOS. Instead:
#   1) create a blank read/write image sized to the staged payload (no -srcfolder → nothing to
#      mount, so no deprecated attach),
#   2) mount it with the modern `diskutil image attach` (falling back to hdiutil on older macOS
#      that lacks that verb), copy the payload in, and detach,
#   3) convert the populated image to the final compressed UDZO artifact (convert never mounts).
SIZE_MB=$(( $(du -sm "$STAGE" | cut -f1) * 140 / 100 + 32 ))   # staged size + 40% headroom, ≥ ~32M
hdiutil create \
  -volname "$APP_NAME" \
  -fs HFS+ \
  -size "${SIZE_MB}m" \
  -format UDRW \
  -ov \
  "$RW_DMG" >/dev/null

if ! diskutil image attach --mountPoint "$MNT" --mountOptions nobrowse "$RW_DMG" >/dev/null 2>&1; then
  hdiutil attach "$RW_DMG" -mountpoint "$MNT" -nobrowse >/dev/null   # pre-`diskutil image` fallback
fi
cp -R "$STAGE/." "$MNT/"          # the .app plus the /Applications drop-target symlink
sync
diskutil unmount "$MNT" >/dev/null 2>&1 || hdiutil detach "$MNT" >/dev/null

hdiutil convert "$RW_DMG" -format UDZO -o "$DMG" >/dev/null

# Sign the DMG container itself (a real identity gets a secure timestamp; ad-hoc can't).
if [ "$SIGN_ID" = "-" ]; then
  codesign --force --timestamp=none --sign - "$DMG"
  echo "✓ $DMG  (ad-hoc — local only)"
else
  codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
  codesign --verify --verbose=1 "$DMG"
  echo "✓ $DMG  (signed: $SIGN_ID)"
fi
echo "  notarize next:  scripts/notarize.sh \"$DMG\""
