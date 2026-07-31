#!/usr/bin/env bash
#
# Invalidate SwiftBuild products when the compiler/Xcode identity changes.
#
# SwiftBuild's explicit Clang module cache lives under <scratch>/out. SwiftPM does
# not reliably invalidate every dependency-scan record when a DEVELOPMENT-SNAPSHOT
# toolchain or Xcode beta changes in place. The stale records then make downstream
# Swift targets fail to resolve generated C modules such as _AtomicsShims and CNIO*.
#
# Keep the expensive, toolchain-independent SwiftPM state (repositories, checkouts,
# and downloaded binary artifacts) and discard only generated build products.

set -euo pipefail

root="${1:-$PWD}"

# There is nothing useful to fingerprint in non-Swift build environments. This also
# keeps light Makefile inspection in the Linux control container side-effect free.
command -v swift >/dev/null 2>&1 || exit 0

script_dir="$(cd "$(dirname "$0")" && pwd)"
scratch_args="$(bash "$script_dir/build-scratch.sh" "$root")"
if [[ "$scratch_args" == "--scratch-path "* ]]; then
  scratch="${scratch_args#--scratch-path }"
else
  scratch="$root/.build"
fi

swift_path="$(command -v swift)"
swiftc_path="$(command -v swiftc 2>/dev/null || true)"

identity="$({
  printf 'swift=%s\n' "$swift_path"
  printf 'swiftc=%s\n' "$swiftc_path"
  "$swift_path" --version 2>&1
  printf 'DEVELOPER_DIR=%s\n' "${DEVELOPER_DIR:-}"
  printf 'SDKROOT=%s\n' "${SDKROOT:-}"
  printf 'TOOLCHAINS=%s\n' "${TOOLCHAINS:-}"
  if command -v xcodebuild >/dev/null 2>&1; then
    xcodebuild -version 2>&1 || true
  fi
  if command -v xcrun >/dev/null 2>&1; then
    printf 'macos-sdk=%s\n' "$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
    printf 'clang=%s\n' "$(xcrun --find clang 2>/dev/null || true)"
  fi
} )"

mkdir -p "$scratch"
stamp="$scratch/.nucleic-swift-toolchain"
previous=""
if [[ -f "$stamp" ]]; then
  previous="$(<"$stamp")"
fi

# An absent stamp means this checkout predates the guard. Adopt the current identity
# without forcing a one-time full rebuild; subsequent toolchain changes are detected.
if [[ -n "$previous" && "$previous" != "$identity" && -d "$scratch/out" ]]; then
  echo "▸ Swift/Xcode toolchain changed; clearing stale SwiftBuild products in $scratch/out" >&2
  rm -rf "$scratch/out"
fi

tmp_stamp="$stamp.tmp.$$"
printf '%s\n' "$identity" > "$tmp_stamp"
mv -f "$tmp_stamp" "$stamp"
