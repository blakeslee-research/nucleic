#!/usr/bin/env bash
#
# Publish a channel's Sparkle artifacts (the signed/notarized DMG[s] + the EdDSA-signed
# appcast) to the R2 bucket served at updates.nucleic.blakeslee.xyz. The appcast already
# carries the update signatures, so this is plain static hosting — a bucket object PUT.
#
# Object layout:
#   <channel>/<file>.dmg      DMGs, foldered by channel for tidy download links
#                             (e.g. beta/Nucleic-Beta-0.1.0.828.dmg)
#   <channel>/<name>.delta    Sparkle binary deltas for the recent builds (e.g.
#                             "canary/Nucleic Canary973-972.delta"), so updating from a recent
#                             build downloads a few MB instead of the whole DMG
#   appcast-<channel>.xml     Sparkle feed at the bucket root (build's baked-in SUFeedURL)
#   <channel>/latest          302 → newest DMG, served by the cloud/nucleic-updates Worker
#
#   scripts/upload-r2.sh {canary|beta|rc|stable}
#
# Env:
#   NUCLEIC_R2_BUCKET   target R2 bucket (default: nucleic-updates)
#   NUCLEIC_FEED_BASE   feed host, used for the printed verify URL AND the
#                       already-uploaded existence check (default: https://updates.nucleic.blakeslee.xyz)
#   NUCLEIC_R2_FORCE    re-upload every artifact even if already present (default 0)
#   NUCLEIC_R2_DELTA_ITEMS  how many of the newest feed items to publish deltas for
#                       (default 3; "all" publishes every delta on disk — see the delta loop)
#   WRANGLER            wrangler invocation (default: "npx --yes wrangler")
#
# Auth: wrangler must be logged in (`wrangler login`) or CLOUDFLARE_API_TOKEN set with R2 write.
# Retention: each channel feed and its R2 artifacts are capped at the newest 25 releases. Objects
# that leave the feed are deleted before the new release is uploaded, so the bucket does not grow
# without bound. Root appcasts are retained permanently because shipped apps depend on their URLs.
set -euo pipefail

CHANNEL="${1:?usage: upload-r2.sh (canary|beta|rc|stable)}"
case "$CHANNEL" in
  canary) SLUG="Nucleic-Canary" ;;
  beta)   SLUG="Nucleic-Beta" ;;
  rc)     SLUG="Nucleic-RC" ;;
  stable) SLUG="Nucleic" ;;
  *) echo "usage: $0 {canary|beta|rc|stable}" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUCKET="${NUCLEIC_R2_BUCKET:-nucleic-updates}"
FEED_BASE="${NUCLEIC_FEED_BASE:-https://updates.nucleic.blakeslee.xyz}"
WRANGLER="${WRANGLER:-npx --yes wrangler}"
RELEASE_LIMIT=25

APPCAST="$ROOT/dist/appcast-$CHANNEL.xml"
[ -f "$APPCAST" ] || { echo "upload-r2: $APPCAST missing — run generate-appcast.sh $CHANNEL first" >&2; exit 1; }

shopt -s nullglob
dmgs=("$ROOT/dist/${SLUG}-"*.dmg)
shopt -u nullglob
[ "${#dmgs[@]}" -gt 0 ] || { echo "upload-r2: no ${SLUG}-*.dmg in dist/ — build a release first" >&2; exit 1; }

put() { # <local-file> <key> <content-type> <cache-control>
  echo "  ↑ $2"
  $WRANGLER r2 object put "$BUCKET/$2" --file "$1" \
    --content-type "$3" --cache-control "$4" --remote
}

delete() { # <key>
  echo "  ↓ $1 (retention)"
  $WRANGLER r2 object delete "$BUCKET/$1" --remote
}

# enclosure_keys <appcast> — emit the channel-owned R2 keys referenced by a Sparkle feed. Limit
# accepted paths and extensions before passing anything to the destructive delete command: the XML
# may have originated at the public update host, but only generated release artifacts are in scope.
enclosure_keys() {
  sed -n 's/.*<enclosure[[:space:]][^>]*url="\([^"]*\)".*/\1/p' "$1" \
    | while IFS= read -r url; do
        case "$url" in
          "$FEED_BASE/$CHANNEL/"*.dmg|"$FEED_BASE/$CHANNEL/"*.delta)
            key="${url#"$FEED_BASE/"}"
            # Sparkle percent-encodes the spaces in delta filenames. These are the only escaped
            # characters in the generated artifact names; R2 itself stores the literal spaces.
            printf '%s\n' "${key//%20/ }"
            ;;
        esac
      done \
    | LC_ALL=C sort -u
}

# The local feed is the retention manifest. Refuse to publish an accidentally-unbounded appcast:
# otherwise its extra DMGs would be uploaded and there would be no safe stale set to delete.
release_count="$(awk '
  {
    rest = $0
    while (match(rest, /<item[ >]/)) {
      count++
      rest = substr(rest, RSTART + RLENGTH)
    }
  }
  END { print count + 0 }
' "$APPCAST")"
if [ "$release_count" -gt "$RELEASE_LIMIT" ]; then
  cat >&2 <<EOF
upload-r2: $(basename "$APPCAST") contains $release_count releases; the R2 limit is $RELEASE_LIMIT.
Regenerate it with scripts/generate-appcast.sh $CHANNEL before publishing.
(A feed at an exact multiple of the limit usually means Sparkle split it into audiences — it applies
--maximum-versions per sparkle:minimumSystemVersion/hardwareRequirements group. generate-appcast.sh
drops the superseded groups; an appcast built without it will trip this check.)
EOF
  exit 1
fi

# Fetch the authoritative pre-publish feed directly from R2, then delete every enclosure that fell
# out of the new 25-release feed. Pruning happens before PUTting the new DMG: a channel with 25
# releases drops to 24 stored DMGs before the replacement arrives, so it never grows to 26. The old
# feed can briefly reference the just-removed oldest item during this publish transaction; Sparkle
# always selects the newest applicable item, and the new feed replaces it moments later.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
REMOTE_APPCAST="$TMP_DIR/appcast.xml"
OLD_KEYS="$TMP_DIR/old-keys"
NEW_KEYS="$TMP_DIR/new-keys"
STALE_KEYS="$TMP_DIR/stale-keys"
READ_LOG="$TMP_DIR/r2-get.log"

# Keep wrangler's output: when the read fails and the feed exists we abort, and its message (expired
# login, missing CLOUDFLARE_API_TOKEN, network) is the only thing that says what to fix. Discarding
# it leaves the operator with a bare HTTP status that describes the healthy half of the check.
enclosure_keys "$APPCAST" >"$NEW_KEYS"
if $WRANGLER r2 object get "$BUCKET/appcast-$CHANNEL.xml" \
    --file "$REMOTE_APPCAST" --remote >"$READ_LOG" 2>&1; then
  enclosure_keys "$REMOTE_APPCAST" >"$OLD_KEYS"
  comm -23 "$OLD_KEYS" "$NEW_KEYS" >"$STALE_KEYS"
  while IFS= read -r key; do
    [ -z "$key" ] || delete "$key"
  done <"$STALE_KEYS"
else
  # A missing feed is valid only for a channel's first publish. If the public feed exists, the R2
  # read failed for another reason (auth/network/etc.); fail closed instead of bypassing retention.
  status="$(curl -sS -o /dev/null -w '%{http_code}' "$FEED_BASE/appcast-$CHANNEL.xml")" || {
    echo "upload-r2: could not verify whether the existing R2 appcast is absent" >&2; exit 1; }
  if [ "$status" != "404" ]; then
    echo "upload-r2: could not read the existing R2 appcast (public host returned HTTP $status)" >&2
    echo "  The feed IS published, so the bucket read itself failed. wrangler said:" >&2
    while IFS= read -r line; do echo "  | $line" >&2; done <"$READ_LOG"
    if grep -q 'Authentication error\|code":10000' "$READ_LOG"; then
      echo "  A 403 'Authentication error' means wrangler is signed in to a Cloudflare account that does" >&2
      echo "  not own bucket '$BUCKET' (see the 'logged in ... email' line above). Switch accounts:" >&2
      echo "    wrangler logout && wrangler login      # sign in as the account that owns the bucket" >&2
      echo "  (if that login has several accounts, also set CLOUDFLARE_ACCOUNT_ID to the right one)" >&2
    fi
    echo "  Most often this is auth: run 'wrangler login', or set CLOUDFLARE_API_TOKEN to a token" >&2
    echo "  with R2 read+write on bucket '$BUCKET'. Then re-run: scripts/upload-r2.sh $CHANNEL" >&2
    exit 1
  fi
  echo "  · no existing $CHANNEL appcast; retention starts with this first publish"
fi

# published_length <key> — Content-Length served at FEED_BASE, empty if absent (or curl missing /
# NUCLEIC_R2_FORCE=1, both of which mean "don't skip, just upload"). A cheap HEAD, no body transfer.
# Every path must succeed: these run in command substitutions, where `set -e` is live and a bare
# non-match (curl 404, grep miss) would abort the script instead of yielding "unknown".
published_length() { # <key>
  [ "${NUCLEIC_R2_FORCE:-0}" != "1" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  curl -fsI "$FEED_BASE/$1" 2>/dev/null | tr -d '\r' \
    | sed -n 's/^[Cc]ontent-[Ll]ength: *//p' | head -1 || true
}

# appcast_length <dmg-basename> — the length recorded for that enclosure in the feed, empty if the
# feed doesn't reference it. This is the byte count the entry's EdDSA signature was computed over.
appcast_length() { # <dmg basename>
  grep -F "$1\"" "$APPCAST" | grep -F '<enclosure' \
    | sed -n 's/.*[[:space:]]length="\([0-9]*\)".*/\1/p' | head -1 || true
}

# Guard: what we publish must be exactly what the feed signed. Sparkle validates the downloaded
# file against the entry's edSignature, so any drift between the DMG on disk (or already in the
# bucket) and the length the appcast records for it means the update will fail validation with
# "The update is improperly signed and could not be validated". Refuse to publish that.
signature_mismatch() { # <what> <expected> <actual> <where>
  cat >&2 <<EOF
upload-r2: $1 does not match the signed feed entry — refusing to publish.
  appcast: $2 bytes  (what the EdDSA signature covers)
  $4: $3 bytes
The DMG was rebuilt or replaced after generate-appcast.sh signed it. Recover by releasing a fresh
build number so the feed and the published bytes agree; if the mismatched bytes are already in the
bucket, first delete that <item> block from both copies of the feed so it stops being advertised:
  dist/appcast-$CHANNEL.xml   dist/appcast/$CHANNEL/appcast-$CHANNEL.xml
(NUCLEIC_R2_FORCE=1 overrides this check, but the enclosure URL is served immutable/cache-forever,
so overwriting an already-fetched object in place won't reliably reach clients.)
EOF
  exit 1
}

echo "▸ Uploading $CHANNEL → r2://$BUCKET"
# DMGs go under the channel folder (key "<channel>/<file>.dmg") for tidy, predictable download
# links — updates.nucleic.blakeslee.xyz/<channel>/<file>.dmg — matching the enclosure URLs
# generate-appcast.sh wrote (--download-url-prefix "$FEED_BASE/$CHANNEL/"). They're
# content-addressed by version → cache forever, so prior releases already in the bucket are skipped
# (they never change): only genuinely new DMGs upload, sparing egress + ops on every re-release.
for dmg in "${dmgs[@]}"; do
  base="$(basename "$dmg")"
  key="$CHANNEL/$base"
  signed="$(appcast_length "$base")"
  if [ -z "$signed" ]; then
    echo "  ! $base isn't referenced by $(basename "$APPCAST") — skipping (run generate-appcast.sh $CHANNEL)" >&2
    continue
  fi
  # Published objects are authoritative: once the signed bytes are in the bucket the local copy in
  # dist/ is irrelevant (a later rebuild of an old build number is harmless and must not block a
  # release). Only when the key is NOT yet published does the local file become what we'd publish,
  # and only then does it have to match the length the feed signed.
  live="$(published_length "$key")"
  if [ -n "$live" ]; then
    [ "$live" = "$signed" ] || signature_mismatch "$key" "$signed" "$live" "bucket"
    echo "  = $key (already uploaded — skipping)"
    continue
  fi
  local_len="$(wc -c <"$dmg" | tr -d ' ')"
  [ "$local_len" = "$signed" ] || signature_mismatch "$base" "$signed" "$local_len" "local "
  put "$dmg" "$key" "application/octet-stream" "public, max-age=31536000, immutable"
done

# Sparkle's binary deltas. generate_appcast writes them next to the archives it scans — the
# per-channel staging dir, NOT dist/ — and advertises them in the feed under the same channel
# prefix as the DMGs. They were never uploaded (this loop didn't exist and the DMG glob can't match
# them), so every delta enclosure 404'd and every client silently fell back to the full download.
#
# Scope: Sparkle only ever offers deltas belonging to the item it picked, which is the NEWEST
# applicable one — so the back-catalogue of deltas for superseded items is dead weight (2 GB+ on a
# long-lived canary channel). Publish the newest few items' worth and report what that leaves out.
# NUCLEIC_R2_DELTA_ITEMS=all publishes every delta present.
STAGE="$ROOT/dist/appcast/$CHANNEL"
DELTA_ITEMS="${NUCLEIC_R2_DELTA_ITEMS:-3}"
shopt -s nullglob
deltas=("$STAGE"/*.delta)
shopt -u nullglob
if [ "${#deltas[@]}" -gt 0 ]; then
  # Builds whose deltas we publish: the first N <sparkle:version> values, the feed being newest-first.
  if [ "$DELTA_ITEMS" = "all" ]; then
    in_scope() { :; }
  else
    recent="$(sed -n 's/.*<sparkle:version>\([0-9]*\)<.*/\1/p' "$APPCAST" | head -n "$DELTA_ITEMS")"
    in_scope() { printf '%s\n' "$recent" | grep -qxF "$1"; }
  fi
  out_of_scope=0
  for delta in "${deltas[@]}"; do
    base="$(basename "$delta")"
    # "<App Name><to>-<from>.delta" — the build it updates TO decides which item owns it.
    [[ "$base" =~ ([0-9]+)-[0-9]+\.delta$ ]] || continue
    if ! in_scope "${BASH_REMATCH[1]}"; then
      out_of_scope=$((out_of_scope + 1)); continue
    fi
    # The app name puts a space in the filename, so the feed (and the URL) percent-encode it while
    # the bucket key keeps it literal — the custom domain decodes the path back to the key.
    encoded="${base// /%20}"
    key="$CHANNEL/$base"
    signed="$(appcast_length "$encoded")"
    if [ -z "$signed" ]; then
      echo "  ! $base isn't referenced by $(basename "$APPCAST") — skipping (stale delta)" >&2
      continue
    fi
    live="$(published_length "$CHANNEL/$encoded")"
    if [ -n "$live" ]; then
      [ "$live" = "$signed" ] || signature_mismatch "$key" "$signed" "$live" "bucket"
      continue
    fi
    local_len="$(wc -c <"$delta" | tr -d ' ')"
    [ "$local_len" = "$signed" ] || signature_mismatch "$base" "$signed" "$local_len" "local "
    put "$delta" "$key" "application/octet-stream" "public, max-age=31536000, immutable"
  done
  [ "$out_of_scope" -eq 0 ] || echo "  · $out_of_scope delta(s) for older items not published" \
    "(NUCLEIC_R2_DELTA_ITEMS=$DELTA_ITEMS; use 'all' to publish every delta)"
fi

# The appcast (the Sparkle feed) stays at the bucket root, where each build's baked-in SUFeedURL
# points it. It changes each release → short cache so updates surface quickly.
put "$APPCAST" "appcast-$CHANNEL.xml" "application/xml" "public, max-age=300"

echo "✓ Uploaded $CHANNEL to r2://$BUCKET"
echo "  Verify: curl -I $FEED_BASE/appcast-$CHANNEL.xml"
echo "          curl -I $FEED_BASE/$CHANNEL/$(basename "${dmgs[0]}")"
echo "          curl -I $FEED_BASE/$CHANNEL/latest   # → 302 to the newest DMG"
