#!/usr/bin/env bash
#
# Generate (or refresh) the Sparkle appcast for a channel from the DMGs in dist/.
#
#   scripts/generate-appcast.sh {canary|beta|rc|stable}
#
# Sparkle's `generate_appcast` scans a folder of updates (our signed+notarized DMGs),
# writes an appcast XML describing them, and EdDSA-signs each entry with the private
# update key stored in your login keychain (created once by Sparkle's `generate_keys`
# — see signing/README.md). The enclosure (DMG) URLs are rewritten to NUCLEIC_FEED_BASE/<channel>/
# (the R2 host, channel-foldered for tidy download links), so the emitted appcast uploads as-is.
#
# Output: dist/appcast-<channel>.xml  (upload it + the channel's DMG(s) to the R2 bucket
# whose download base is NUCLEIC_FEED_BASE — scripts/upload-r2.sh does this).
#
# Env:
#   NUCLEIC_FEED_BASE   download base for enclosure URLs
#                       (default: https://updates.nucleic.blakeslee.xyz)
#   GENERATE_APPCAST    path to the generate_appcast tool (default: auto-detect)
#   NUCLEIC_APPCAST_MAX_VERSIONS  releases to retain per channel (default and maximum: 25;
#                       smaller positive values are allowed)
# Only the newest build's audience is published: items for a superseded minimum OS / hardware
# requirement are filtered out after generation, so the feed holds at most that many items total.
# upload-r2.sh uses this bounded feed as the source of truth and removes artifacts that fell out of
# it from R2 before publishing.

set -euo pipefail

CHANNEL="${1:?usage: generate-appcast.sh (canary|beta|rc|stable)}"
case "$CHANNEL" in
  canary) SLUG="Nucleic-Canary" ;;
  beta)   SLUG="Nucleic-Beta" ;;
  rc)     SLUG="Nucleic-RC" ;;
  stable) SLUG="Nucleic" ;;
  *) echo "usage: $0 {canary|beta|rc|stable}" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FEED_BASE="${NUCLEIC_FEED_BASE:-https://updates.nucleic.blakeslee.xyz}"
RELEASE_LIMIT="${NUCLEIC_APPCAST_MAX_VERSIONS:-25}"
case "$RELEASE_LIMIT" in
  ''|*[!0-9]*)
    echo "generate-appcast: NUCLEIC_APPCAST_MAX_VERSIONS must be an integer from 1 to 25" >&2
    exit 2
    ;;
esac
if [ "$RELEASE_LIMIT" -lt 1 ] || [ "$RELEASE_LIMIT" -gt 25 ]; then
  echo "generate-appcast: NUCLEIC_APPCAST_MAX_VERSIONS must be from 1 to 25" >&2
  exit 2
fi

# Locate generate_appcast: explicit env, then PATH, then the Sparkle SwiftPM artifact.
GEN="${GENERATE_APPCAST:-}"
[ -z "$GEN" ] && GEN="$(command -v generate_appcast || true)"
if [ -z "$GEN" ]; then
  GEN="$(find "$ROOT/.build" -type f -name generate_appcast -perm -u+x 2>/dev/null | head -1 || true)"
fi
if [ -z "$GEN" ] || [ ! -x "$GEN" ]; then
  cat >&2 <<EOF
generate-appcast: 'generate_appcast' tool not found.

It ships with Sparkle. Get it via either:
  • a normal build that resolves Sparkle, then it's under .build/ (auto-detected), or
  • the Sparkle release tarball / 'brew install --cask sparkle' (then set GENERATE_APPCAST).
EOF
  exit 1
fi

# Publish INCREMENTALLY into a persistent per-channel archives directory. generate_appcast is
# built for exactly this: it reuses an appcast already present in the directory and only ADDS
# entries for archives it hasn't seen, caching extracted metadata in ~/Library/Caches/Sparkle_generate_appcast.
#
# The old flow wiped this directory (rm -rf) and re-copied EVERY dist DMG each run, presenting the
# tool with the whole back-catalogue and NO prior appcast — so it re-mounted (hdiutil attach) and
# re-signed every historical DMG on every release. That's O(all releases): seconds when the catalogue
# was small, minutes once it grew (in lockstep with the R2 bucket). Keeping the directory + appcast and
# staging only genuinely-new DMGs makes each release O(1): it extracts just its own DMG.
STAGE="$ROOT/dist/appcast/$CHANNEL"      # persistent across releases — do NOT wipe (see above)
mkdir -p "$STAGE"
APPCAST_NAME="appcast-$CHANNEL.xml"
OUT="$ROOT/dist/$APPCAST_NAME"

# Seed the archives dir with the most recent appcast so generate_appcast updates it in place instead
# of rebuilding from nothing. Prefer the copy this script wrote last time; on a fresh checkout fall
# back to the live feed on R2 (the authoritative published appcast) so history isn't lost.
if [ ! -f "$STAGE/$APPCAST_NAME" ]; then
  if [ -f "$OUT" ]; then
    cp "$OUT" "$STAGE/$APPCAST_NAME"
  elif command -v curl >/dev/null 2>&1; then
    curl -fsS "$FEED_BASE/$APPCAST_NAME" -o "$STAGE/$APPCAST_NAME" 2>/dev/null || rm -f "$STAGE/$APPCAST_NAME"
  fi
fi

# Stage only DMGs not already represented in the feed (enclosure URLs carry the basename). Newly
# built releases get staged + extracted; the back-catalogue is left untouched — those entries persist
# from the reused appcast without re-mounting a single old DMG. Hardlink when possible (no copy, and a
# stable mtime keeps generate_appcast's cache warm); fall back to cp across filesystems.
shopt -s nullglob
dist_dmgs=("$ROOT/dist/${SLUG}-"*.dmg)
shopt -u nullglob
[ "${#dist_dmgs[@]}" -gt 0 ] || { echo "generate-appcast: no ${SLUG}-*.dmg in dist/ — build a release first" >&2; exit 1; }

# Build number -> the DMG the feed has already signed for it, so a dist DMG that reuses a spent
# build number is caught below by name. generate_appcast would catch it too, but only after
# mounting and signing everything, and its message ("Duplicate updates are not supported. Found
# archives X and Y …") names no fix. Each item's first .dmg enclosure is the update itself; the
# rest are .delta.
feed_builds=""
if [ -f "$STAGE/$APPCAST_NAME" ]; then
  feed_builds="$(awk '
    /<item[ >]/ { v = ""; f = "" }
    match($0, /<sparkle:version>[0-9]+/)      { v = substr($0, RSTART + 17, RLENGTH - 17) }
    f == "" && match($0, /url="[^"]*\.dmg"/)  { f = substr($0, RSTART + 5, RLENGTH - 6); sub(/.*\//, "", f) }
    /<\/item>/ { if (v != "" && f != "") print v "\t" f }
  ' "$STAGE/$APPCAST_NAME")"
fi

staged=0
for dmg in "${dist_dmgs[@]}"; do
  base="$(basename "$dmg")"
  if [ -f "$STAGE/$APPCAST_NAME" ] && grep -qF "$base" "$STAGE/$APPCAST_NAME"; then
    # Already signed into the feed — but the signature covers the exact bytes staged at the time.
    # A dist DMG that no longer matches the staged copy means this build number was REBUILT after
    # it was signed (typically re-running a release that failed after this step). The feed keeps
    # the OLD signature + length, so whichever bytes reach the bucket must be the old ones too;
    # publishing the rebuild instead makes Sparkle reject the update with "The update is improperly
    # signed and could not be validated". We can't re-sign under the same name (enclosure URLs are
    # served immutable), and the old bytes are usually already published — which is fine and is why
    # this only warns. upload-r2.sh enforces the invariant where it actually matters, refusing to
    # publish bytes that don't match the length the feed signed.
    if [ -f "$STAGE/$base" ] && ! cmp -s "$dmg" "$STAGE/$base"; then
      echo "  ! $base was rebuilt after signing — feed keeps the signed copy" \
           "($(wc -c <"$STAGE/$base" | tr -d ' ') bytes, not the $(wc -c <"$dmg" | tr -d ' ')-byte rebuild)." >&2
      echo "    Only the signed bytes may be published under this name; release a new build number" \
           "to ship the rebuild." >&2
    fi
    continue   # already in the feed — nothing to (re)process
  fi
  # Not in the feed and a copy is sitting in old_updates: this build was retired by an earlier run
  # (aged past the retention window, or its whole audience was dropped below). Re-staging it only
  # gets it mounted, re-signed and pruned again every release — and the prune itself fails with
  # EEXIST once old_updates holds the name, which is where the "failed to move … to old_updates"
  # warnings came from. Leave it retired and drop the stale staged link.
  if [ -e "$STAGE/old_updates/$base" ]; then
    rm -f "$STAGE/$base"
    continue
  fi
  # A NEW DMG whose build number the feed already publishes under a different name can never be
  # shipped: Sparkle identifies an update by CFBundleVersion alone, so the two are the same update
  # to every client, and staging it only makes generate_appcast fail on the whole feed. Refuse it
  # here, where we can say which file has to go. (release-macos.sh checks the same invariant before
  # it builds; this catches a stray DMG already sitting in dist/ — e.g. left by a release that
  # minted a duplicate build before that check existed.)
  build="$(printf '%s' "${base%.dmg}" | sed -E 's/.*\.([0-9]+)$/\1/')"
  clash="$(printf '%s\n' "$feed_builds" | awk -F'\t' -v b="$build" '$1 == b { print $2; exit }')"
  if [ -n "$clash" ] && [ "$clash" != "$base" ]; then
    cat >&2 <<EOF
generate-appcast: $base reuses build $build, already published as $clash.

Sparkle keys an update on its build number (CFBundleVersion), so only one of these two can ever
exist in the feed — and it must be the one already signed and published, $clash.
Move $base out of dist/ (it is unpublishable under that name) and release a new build number.
EOF
    exit 1
  fi
  [ -e "$STAGE/$base" ] || ln "$dmg" "$STAGE/$base" 2>/dev/null || cp "$dmg" "$STAGE/$base"
  staged=$((staged + 1))
done

echo "▸ Generating appcast for $CHANNEL ($staged new DMG(s); reusing $STAGE)"
# Enclosure URLs land under the channel folder → updates.nucleic.blakeslee.xyz/<channel>/<dmg>
# (scripts/upload-r2.sh uploads the DMGs to that same key prefix). Trailing slash is required.
# Keep at most the newest RELEASE_LIMIT versions in each channel feed. generate_appcast moves older
# local DMGs to old_updates/ (--auto-prune-update-files then deletes those after 2 weeks), while
# upload-r2.sh immediately removes the corresponding remote DMGs and deltas from R2. Note the limit
# is per requirement group, not per feed — see the filter below, which collapses it back to one.
#
# generate_appcast mounts each *new* DMG to read its version/build metadata, and Sparkle's compiled
# tool still does that through the deprecated `hdiutil attach -mountpoint -nobrowse` path — printing a
# cosmetic "…is deprecated, use diskutil image attach…" warning we can't silence at the source (it
# lives inside the Sparkle binary; fixing it is upstream's job). Filter just those hdiutil
# deprecation lines out of its stderr; all other output and the tool's exit status pass through
# unchanged. fd 3 carries stdout past the grep; `|| true` stops grep-filters-everything from
# tripping pipefail, while a real generate_appcast failure still propagates (pipefail).
{ "$GEN" \
    --download-url-prefix "$FEED_BASE/$CHANNEL/" \
    --maximum-versions "$RELEASE_LIMIT" \
    --auto-prune-update-files \
    -o "$STAGE/$APPCAST_NAME" \
    "$STAGE" 2>&1 1>&3 \
    | { grep -vE '^hdiutil: WARNING:.*deprecated' >&2 || true; } ; } 3>&1

# -o pins the output name, so it's deterministic; guard anyway.
GENERATED="$STAGE/$APPCAST_NAME"
[ -f "$GENERATED" ] || {
  echo "generate-appcast: generate_appcast produced no appcast XML at $GENERATED" >&2; exit 1; }

# --maximum-versions is applied PER AUDIENCE, not per feed: items whose sparkle:minimumSystemVersion
# or sparkle:hardwareRequirements differ form their own group with its own RELEASE_LIMIT slots, so
# users a requirement bump left behind keep seeing the last build they can install. We ship one
# audience per channel, so after a minimum-OS bump the feed carries RELEASE_LIMIT current items PLUS
# a frozen set for the OS we no longer support — double the cap upload-r2.sh enforces, and it never
# shrinks again, because no new build ever lands in the obsolete group to push its entries out.
# Keep only the group the newest build belongs to. Dropping items is safe: each carries its own
# signature, nothing else references it, and upload-r2.sh deletes the artifacts of anything that
# falls out of the feed from R2.
awk '
  { line[NR] = $0 }
  /<item[ >]/    { n++; s[n] = NR }
  /<\/item>/     { e[n] = NR }
  END {
    best = -1; bestg = ""
    for (i = 1; i <= n; i++) {
      v = 0; g = ""
      for (j = s[i]; j <= e[i]; j++) {
        l = line[j]
        if (match(l, /<sparkle:version>[^<]*/))              v = substr(l, RSTART + 17, RLENGTH - 17) + 0
        if (match(l, /<sparkle:minimumSystemVersion>[^<]*/)) g = g "minimumSystemVersion=" substr(l, RSTART + 30, RLENGTH - 30) " "
        if (match(l, /<sparkle:hardwareRequirements>[^<]*/)) g = g "hardwareRequirements=" substr(l, RSTART + 30, RLENGTH - 30) " "
      }
      grp[i] = g
      if (v > best) { best = v; bestg = g }   # newest build wins; its group is the one we ship
    }
    for (i = 1; i <= n; i++)
      if (grp[i] != bestg) { dropped++; for (j = s[i]; j <= e[i]; j++) skip[j] = 1 }
    for (k = 1; k <= NR; k++) if (!(k in skip)) print line[k]
    if (dropped)
      printf "  ▸ dropped %d superseded item(s); feed now carries only [%s]\n", \
             dropped, (bestg == "" ? "no requirements" : bestg) > "/dev/stderr"
  }
' "$GENERATED" > "$GENERATED.tmp"
mv "$GENERATED.tmp" "$GENERATED"

# Retire staged artifacts the (filtered) feed no longer references, so the next run doesn't re-mount
# and re-sign them and Sparkle's own prune has nothing left to collide with. A name already present
# in old_updates was retired before — drop the duplicate rather than failing the move.
mkdir -p "$STAGE/old_updates"
REFERENCED="$STAGE/.referenced"
grep -oE 'url="[^"]+"' "$GENERATED" \
  | sed -e 's/^url="//' -e 's/"$//' -e 's|.*/||' -e 's/%20/ /g' | sort -u > "$REFERENCED"
retired=0
shopt -s nullglob
for f in "$STAGE"/*.dmg "$STAGE"/*.delta; do
  b="$(basename "$f")"
  grep -qxF "$b" "$REFERENCED" && continue
  if [ -e "$STAGE/old_updates/$b" ]; then rm -f "$f"; else mv "$f" "$STAGE/old_updates/$b"; fi
  retired=$((retired + 1))
done
shopt -u nullglob
rm -f "$REFERENCED"
if [ "$retired" -gt 0 ]; then
  echo "  ▸ retired $retired staged file(s) no longer in the feed → $STAGE/old_updates"
fi

cp "$GENERATED" "$OUT"
echo "✓ $OUT"
echo "  Upload to the R2 host '$FEED_BASE' (scripts/upload-r2.sh $CHANNEL):"
echo "    • $(basename "$OUT")            → $FEED_BASE/appcast-$CHANNEL.xml"
echo "    • each ${SLUG}-*.dmg referenced → $FEED_BASE/$CHANNEL/${SLUG}-<ver>.dmg"
echo "  (the embedded SUFeedURL points the app at $FEED_BASE/appcast-$CHANNEL.xml)"
