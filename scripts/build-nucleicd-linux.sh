#!/usr/bin/env bash
# Build the fully-static linux/amd64 `nucleicd` for the runner container image
# (docs/HYDRANGEA_RUNNER.md §9; Cloudflare Containers run amd64 only).
#
# Cross-compiles with Swift's Static Linux SDK (musl), so it works at native speed from ANY
# build host arch — including the arm64 swift container on an Apple-silicon Mac. The one wrinkle
# is GRDB: it links the system sqlite3, which the musl sysroot doesn't ship, so this script
# compiles the SQLite amalgamation for the target (Debian-equivalent feature flags) and installs
# it into the SDK sysroot first. Exercised end to end: the resulting binary boots under
# qemu-x86_64, enrolls with the deployed relay, and mints pairing codes.
#
# Run inside a Swift toolchain matching SWIFT_VERSION (e.g.):
#   docker run --rm -v "$PWD":/src -w /src swift:6.3-bookworm scripts/build-nucleicd-linux.sh
# Output: .build/x86_64-swift-linux-musl/release/nucleicd  (copy into containers/nucleic-runner/)
set -euo pipefail

SWIFT_VERSION="6.3.3"
SDK_BUNDLE_VERSION="0.1.0"
# From https://www.swift.org/api/v1/install/releases.json (platform "static-sdk").
SDK_CHECKSUM="87c3eaf908e67c0e13a84367119e12273cec1d2cd3d81f7d74bb36722d6b607b"
SDK_URL="https://download.swift.org/swift-${SWIFT_VERSION}-release/static-sdk/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE_static-linux-${SDK_BUNDLE_VERSION}.artifactbundle.tar.gz"
SDK_ID="x86_64-swift-linux-musl"
SCRATCH="${NUCLEICD_SCRATCH:-.build}"

toolchain=$(swift --version 2>/dev/null | head -1)
case "$toolchain" in
  *"$SWIFT_VERSION"*) ;;
  *) echo "error: need Swift $SWIFT_VERSION (the static SDK is toolchain-locked); have: $toolchain" >&2
     exit 1 ;;
esac

command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl; }
command -v unzip >/dev/null || { apt-get update -qq && apt-get install -y -qq unzip; }

if ! swift sdk list 2>/dev/null | grep -q "static-linux-${SDK_BUNDLE_VERSION}"; then
  echo "==> installing the Static Linux SDK ${SWIFT_VERSION}/${SDK_BUNDLE_VERSION}"
  tmp=$(mktemp -d)
  curl -sL "$SDK_URL" -o "$tmp/sdk.tar.gz"
  swift sdk install "$tmp/sdk.tar.gz" --checksum "$SDK_CHECKSUM"
  rm -rf "$tmp"
fi

sysroot=$(dirname "$(find ~/.swiftpm/swift-sdks -name SDKSettings.json -path '*x86_64*' | head -1)")
[ -n "$sysroot" ] || { echo "error: couldn't locate the x86_64 musl sysroot" >&2; exit 1; }

# The ONE SQLite of the binary: GRDB's database and HydrangeaCore's metadata wrapper (the
# `CHydrangeaSQLite` system library, OPT-1.2) both link this archive. PINNED: a release, its
# download path, and both digests of the zip (sqlite.org publishes the SHA3-256 of every release on
# https://sqlite.org/download.html; the SHA-256 is the same file measured with coreutils). To
# update, change all four values together and check the new SHA3-256 against that page.
SQLITE_VERSION="3.55.0"
SQLITE_ZIP_PATH="2026/sqlite-amalgamation-3550000.zip"
SQLITE_ZIP_SHA3_256="d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214"
SQLITE_ZIP_SHA256="c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782"
# A stamp beside the archive says which pin built it, so a changed pin rebuilds an old sysroot.
if [ ! -f "$sysroot/usr/lib/libsqlite3.a" ] \
    || [ "$(cat "$sysroot/usr/lib/libsqlite3.a.pin" 2>/dev/null)" != "$SQLITE_VERSION $SQLITE_ZIP_SHA256" ]; then
  echo "==> building SQLite $SQLITE_VERSION (musl, x86_64) into the SDK sysroot"
  tmp=$(mktemp -d)
  curl -fsSL "https://sqlite.org/$SQLITE_ZIP_PATH" -o "$tmp/sq.zip" \
    || { echo "error: couldn't download SQLite $SQLITE_VERSION" >&2; exit 1; }
  got256=$(sha256sum "$tmp/sq.zip" | cut -d' ' -f1)
  [ "$got256" = "$SQLITE_ZIP_SHA256" ] \
    || { echo "error: SQLite zip SHA-256 mismatch (got $got256)" >&2; exit 1; }
  # SHA3-256 where a tool offers it (openssl 1.1.1+ or python3); the SHA-256 above already holds.
  got3=$(openssl dgst -sha3-256 "$tmp/sq.zip" 2>/dev/null | sed 's/.*= //' \
    || true)
  [ -n "$got3" ] || got3=$(python3 -c 'import hashlib,sys; print(hashlib.sha3_256(open(sys.argv[1],"rb").read()).hexdigest())' "$tmp/sq.zip" 2>/dev/null || true)
  if [ -n "$got3" ] && [ "$got3" != "$SQLITE_ZIP_SHA3_256" ]; then
    echo "error: SQLite zip SHA3-256 mismatch (got $got3)" >&2; exit 1
  fi
  (cd "$tmp" && unzip -q sq.zip)
  src=$(echo "$tmp"/sqlite-amalgamation-*)
  # Feature flags match what Debian's libsqlite3 ships (GRDB expects column metadata etc.).
  clang --target=x86_64-unknown-linux-musl --sysroot "$sysroot" -O2 \
    -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_ENABLE_FTS5 \
    -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_SNAPSHOT -DSQLITE_ENABLE_DBSTAT_VTAB \
    -c "$src/sqlite3.c" -o "$tmp/sqlite3.o"
  ar rcs "$tmp/libsqlite3.a" "$tmp/sqlite3.o"
  cp "$src/sqlite3.h" "$src/sqlite3ext.h" "$sysroot/usr/include/"
  cp "$tmp/libsqlite3.a" "$sysroot/usr/lib/"
  echo "$SQLITE_VERSION $SQLITE_ZIP_SHA256" > "$sysroot/usr/lib/libsqlite3.a.pin"
  rm -rf "$tmp"
fi

echo "==> cross-compiling nucleicd (release, $SDK_ID)"
swift build --scratch-path "$SCRATCH" --swift-sdk "$SDK_ID" -c release --product nucleicd
out="$SCRATCH/x86_64-swift-linux-musl/release/nucleicd"
echo "==> built: $out"
ls -la "$out"
