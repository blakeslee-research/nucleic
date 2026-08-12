#!/usr/bin/env bash
# Render website/og.png from og.svg — the site-wide Open Graph / Twitter card.
#
# The card is drawn with the site's own faces (website/fonts/*.woff2), which the
# renderer can only see through fontconfig, and only as TrueType. So: decompress
# the woff2 pair into a throwaway font dir, point fontconfig at it for this run
# only, and rasterise. Nothing is installed system-wide.
#
# Needs rsvg-convert (librsvg2-bin) and woff2_decompress (woff2). On a Mac:
#   brew install librsvg woff2
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
out="$root/website/og.png"

for tool in rsvg-convert woff2_decompress; do
	command -v "$tool" >/dev/null || { echo "missing $tool — see the header of $0" >&2; exit 1; }
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# woff2_decompress writes its .ttf beside the input, so copy first.
cp "$root"/website/fonts/*.woff2 "$tmp/"
for f in "$tmp"/*.woff2; do woff2_decompress "$f" >/dev/null; done

cat >"$tmp/fonts.conf" <<EOF
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <dir>$tmp</dir>
  <cachedir>$tmp/cache</cachedir>
</fontconfig>
EOF

FONTCONFIG_FILE="$tmp/fonts.conf" \
	rsvg-convert -w 1200 -h 630 -f png -o "$out" "$here/og.svg"

echo "wrote $out ($(du -h "$out" | cut -f1))"
