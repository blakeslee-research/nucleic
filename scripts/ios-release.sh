#!/usr/bin/env bash
#
# Archive + upload the NucleicRemote iPhone app to App Store Connect (→ TestFlight).
#
#   scripts/ios-release.sh [--archive-only]
#
# iOS has no parallel "channels" like the Mac app: betas and RCs are TestFlight builds of the
# single app (bundle id xyz.blakeslee.nucleic.remote), distinguished by build number / TestFlight group,
# and a store release is a promoted TestFlight build. So this one script covers beta, rc, and
# release — what differs is which build you promote in App Store Connect.
#
# Prerequisites (one-time — see signing/README.md):
#   • An "Apple Distribution" certificate for the paid team (L7UDTQ6F5W) in the keychain.
#   • The App ID `xyz.blakeslee.nucleic.remote` registered + an app record created in App Store Connect.
#   • An App Store Connect API key (the same one notarization uses), passed by env:
#       NUCLEIC_ASC_KEY_PATH=/path/AuthKey_XXXX.p8
#       NUCLEIC_ASC_KEY_ID=<KeyID>
#       NUCLEIC_ASC_ISSUER_ID=<IssuerID>
#     With the key + -allowProvisioningUpdates, Xcode creates/downloads the distribution profile.
#
# Versioning: iOS keeps its own version state in ios/VERSION (seeded at 0.1.0), bumped by the
# same scripts/bump-version.sh the Mac app uses — so the marketing version starts at 0.1.0 and
# moves via the same BUMP knob (major|minor|patch|build). iOS has no channels, so it defaults to
# build-only: each TestFlight upload just increments the build number under the current marketing
# version; bump the marketing version explicitly with BUMP=minor|major|patch (e.g. make
# ios-release BUMP=minor). A failed run restores ios/VERSION so the build number isn't spent; a
# successful upload commits it so numbers stay monotonic.
#   NUCLEIC_BUMP           semver bump: build (default) | patch | minor | major
#   NUCLEIC_VERSION        pin the marketing version (skips the ios/VERSION bump)
#   NUCLEIC_IOS_BUILD      pin the build number      (skips the ios/VERSION bump)
#   NUCLEIC_VERSION_COMMIT commit the ios/VERSION bump on success (default 1; 0 leaves it unstaged)

set -euo pipefail

ARCHIVE_ONLY=0
[ "${1:-}" = "--archive-only" ] && ARCHIVE_ONLY=1

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PROJ="ios/NucleicRemote/NucleicRemote.xcodeproj"
SCHEME="NucleicRemote"
ARCHIVE="$ROOT/dist/ios/NucleicRemote.xcarchive"
EXPORT_DIR="$ROOT/dist/ios/export"

IOS_VERSION_FILE="$ROOT/ios/VERSION"

# Resolve the version. Default path: bump ios/VERSION (same mechanism as the Mac release) and,
# unless it succeeds, restore it on exit so a failed upload doesn't spend the build number. If
# NUCLEIC_VERSION or NUCLEIC_IOS_BUILD is set, treat it as an explicit pin and leave the file alone.
BUMP="${NUCLEIC_BUMP:-build}"   # iOS iterates builds under one marketing version; bump marketing explicitly
BUMPED=0
SUCCEEDED=0
if [ -n "${NUCLEIC_VERSION:-}" ] || [ -n "${NUCLEIC_IOS_BUILD:-}" ]; then
  NUCLEIC_MARKETING_VERSION=0.1.0; NUCLEIC_BUILD_NUMBER=0
  # shellcheck source=/dev/null
  [ -f "$IOS_VERSION_FILE" ] && . "$IOS_VERSION_FILE"
  MARKETING_VERSION="${NUCLEIC_VERSION:-$NUCLEIC_MARKETING_VERSION}"
  BUILD_NUMBER="${NUCLEIC_IOS_BUILD:-$NUCLEIC_BUILD_NUMBER}"
  echo "▸ Version (pinned): $MARKETING_VERSION (build $BUILD_NUMBER)"
else
  trap '[ "$SUCCEEDED" = 1 ] || git checkout -- ios/VERSION 2>/dev/null || true' EXIT
  read -r MARKETING_VERSION BUILD_NUMBER <<EOF
$(NUCLEIC_VERSION_FILE="$IOS_VERSION_FILE" scripts/bump-version.sh "$BUMP")
EOF
  BUMPED=1
  echo "▸ Version: $MARKETING_VERSION (build $BUILD_NUMBER)   [bump=$BUMP]"
fi

# The channel stamp drives the in-app build banner (BuildBanner.swift) — the same channel
# names as the Mac's NUCLEIC_CHANNEL (dev/canary/beta/rc/stable). TestFlight uploads default
# to beta; pass NUCLEIC_CHANNEL=canary (etc.) to cut another channel's build.
CHANNEL="${NUCLEIC_CHANNEL:-beta}"

# App Store Connect API-key flags for xcodebuild (provisioning updates + upload).
AUTH=()
if [ -n "${NUCLEIC_ASC_KEY_PATH:-}" ] && [ -n "${NUCLEIC_ASC_KEY_ID:-}" ] && [ -n "${NUCLEIC_ASC_ISSUER_ID:-}" ]; then
  AUTH=(-authenticationKeyPath "$NUCLEIC_ASC_KEY_PATH"
        -authenticationKeyID "$NUCLEIC_ASC_KEY_ID"
        -authenticationKeyIssuerID "$NUCLEIC_ASC_ISSUER_ID")
elif [ "$ARCHIVE_ONLY" -eq 0 ]; then
  cat >&2 <<EOF
ios-release: upload requested but no App Store Connect API key in the environment.

  export NUCLEIC_ASC_KEY_PATH=/path/AuthKey_XXXX.p8
  export NUCLEIC_ASC_KEY_ID=<KeyID>
  export NUCLEIC_ASC_ISSUER_ID=<IssuerID>

Or run with --archive-only to just build the archive (then upload via Xcode Organizer).
EOF
  exit 1
fi

echo "▸ Archiving $SCHEME  (version $MARKETING_VERSION, build $BUILD_NUMBER)"
rm -rf "$ARCHIVE"
xcodebuild \
  -project "$PROJ" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates \
  "${AUTH[@]}" \
  MARKETING_VERSION="$MARKETING_VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  NUCLEIC_CHANNEL="$CHANNEL" \
  clean archive

if [ "$ARCHIVE_ONLY" -eq 1 ]; then
  # A real archive with this version now exists; keep the bump (don't let the trap revert it) so a
  # later automated upload won't reuse the same build number, but leave it uncommitted since we
  # didn't upload.
  SUCCEEDED=1
  echo "✓ Archive built: $ARCHIVE"
  echo "  Upload via Xcode → Window → Organizer → Distribute App → App Store Connect."
  [ "$BUMPED" -eq 1 ] && echo "  (ios/VERSION bumped to $MARKETING_VERSION build $BUILD_NUMBER, left uncommitted.)"
  exit 0
fi

echo "▸ Exporting + uploading to App Store Connect (TestFlight)"
rm -rf "$EXPORT_DIR"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportOptionsPlist ios/ExportOptions.plist \
  -exportPath "$EXPORT_DIR" \
  -allowProvisioningUpdates \
  "${AUTH[@]}"

# The build is uploaded — the version is "spent". Keep the bump (the EXIT trap no longer reverts
# ios/VERSION) and commit it so build numbers stay monotonic across uploads.
SUCCEEDED=1
if [ "$BUMPED" -eq 1 ] && [ "${NUCLEIC_VERSION_COMMIT:-1}" = "1" ] && ! git diff --quiet -- ios/VERSION 2>/dev/null; then
  git add ios/VERSION
  git commit -q -m "release(ios): v$MARKETING_VERSION (build $BUILD_NUMBER)" \
    && echo "▸ Committed iOS version bump → v$MARKETING_VERSION (build $BUILD_NUMBER)"
fi

echo "✓ Uploaded build $BUILD_NUMBER ($MARKETING_VERSION) to App Store Connect."
echo "  It will appear in TestFlight after processing. Assign it to a beta/rc tester group there,"
echo "  or submit it for App Store review to ship a release."
