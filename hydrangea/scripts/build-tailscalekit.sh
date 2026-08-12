#!/usr/bin/env bash
#
# Build the vendored TailscaleKit.xcframework the Tailnet sync transport links against.
#
#   scripts/build-tailscalekit.sh
#
# TailscaleKit (github.com/tailscale/libtailscale, swift/) has no SwiftPM package and no
# tagged releases — it's an Xcode framework project wrapping a Go c-archive (tsnet), so we
# build it from a pinned commit and stage the result as a local binary target:
#
#   third_party/TailscaleKit/TailscaleKit.xcframework   (macOS + iOS + iOS-simulator slices)
#
# hydrangea/Package.swift picks the xcframework up automatically when it exists (see the
# `tailscaleKitAvailable` conditional there); without it every target still builds — the
# Tailnet transport just reports "not built in" at runtime. Like Resources/vmlinux-arm64,
# the artifact is a large binary and is NOT tracked; re-run this script after a clean clone.
#
# Requirements: Xcode (16.1+) and a Go toolchain (go.mod wants 1.25; any Go >= 1.21 will
# auto-download the right toolchain via GOTOOLCHAIN=auto).

set -euo pipefail

# Pinned libtailscale commit (main @ 2026-02-28, tailscale.com v1.94.1). Bump deliberately:
# the Swift wrapper API is pre-1.0 and the umbrella header mirrors the C API by hand.
LIBTAILSCALE_COMMIT="5e89501def80a6579ca5d0f9a02f336be62b8f2e"
LIBTAILSCALE_URL="https://github.com/tailscale/libtailscale.git"

# Package root = parent of scripts/ (this file lives at hydrangea/scripts/). Stages into
# hydrangea/third_party/TailscaleKit/ — matches Package.swift's Context.packageDirectory path.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STAGE="$ROOT/third_party/TailscaleKit"
CHECKOUT="$STAGE/.build/libtailscale"
OUT="$STAGE/TailscaleKit.xcframework"

command -v go >/dev/null || { echo "error: Go toolchain required (brew install go)" >&2; exit 1; }

mkdir -p "$STAGE/.build"
if [[ ! -d "$CHECKOUT/.git" ]]; then
  git clone "$LIBTAILSCALE_URL" "$CHECKOUT"
fi
git -C "$CHECKOUT" fetch --quiet origin "$LIBTAILSCALE_COMMIT" 2>/dev/null || git -C "$CHECKOUT" fetch --quiet origin
git -C "$CHECKOUT" checkout --quiet "$LIBTAILSCALE_COMMIT"

# Their swift/Makefile drives everything: the Go c-archive per platform (via the root
# Makefile), then xcodebuild for each framework slice. Unsigned by design; the app build
# signs on embed. Their Makefile pipes xcodebuild through xcpretty/cat (masking failures),
# so start from a clean slate and verify every slice actually exists afterwards — never
# package stale products from an earlier run.
rm -rf "$CHECKOUT/swift/build"
make -C "$CHECKOUT/swift" macos ios ios-sim

PRODUCTS="$CHECKOUT/swift/build/Build/Products"
for slice in Release Release-iphoneos Release-iphonesimulator; do
  [[ -e "$PRODUCTS/$slice/TailscaleKit.framework/TailscaleKit" ]] || {
    echo "error: missing $slice slice — xcodebuild failed inside libtailscale's Makefile (see output above)" >&2
    exit 1
  }
done
rm -rf "$OUT"
xcodebuild -create-xcframework \
  -framework "$PRODUCTS/Release/TailscaleKit.framework" \
  -framework "$PRODUCTS/Release-iphoneos/TailscaleKit.framework" \
  -framework "$PRODUCTS/Release-iphonesimulator/TailscaleKit.framework" \
  -output "$OUT"

# SwiftPM caches evaluated manifests by CONTENT, so an unchanged Package.swift keeps the
# pre-artifact "TailscaleKit unavailable" evaluation forever — the next build would silently
# skip the framework. Drop the manifest cache so the availability check re-runs.
rm -rf ~/Library/Caches/org.swift.swiftpm/manifests

echo "✓ $OUT ($(du -sh "$OUT" | cut -f1), libtailscale @ ${LIBTAILSCALE_COMMIT:0:12})"
echo "  (if Xcode has the iOS project open, File ▸ Packages ▸ Reset Package Caches once)"
