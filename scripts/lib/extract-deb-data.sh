#!/usr/bin/env bash
# Extract the data.tar{,.xz,.gz,.zst} member of a Debian package without `ar`.
#
# `ar` is supplied by Xcode's command-line tools on macOS, which an end user may not have. Debian's
# data member names fit in the classic 16-byte ar name field, so the tiny reader below is sufficient
# for both BusyBox and Ubuntu kernel-module packages.
set -euo pipefail

archive="${1:?usage: extract-deb-data.sh ARCHIVE OUT_DIR}"
out_dir="${2:?usage: extract-deb-data.sh ARCHIVE OUT_DIR}"
mkdir -p "$out_dir"

if [ "$(dd if="$archive" bs=1 count=8 2>/dev/null)" != "!<arch>" ]; then
    echo "unexpected .deb header: $archive" >&2
    exit 1
fi

archive_size="$(wc -c < "$archive" | tr -d '[:space:]')"
offset=8
while [ $((offset + 60)) -le "$archive_size" ]; do
    member="$(dd if="$archive" bs=1 skip="$offset" count=16 2>/dev/null | tr -d ' /')"
    member_size="$(dd if="$archive" bs=1 skip=$((offset + 48)) count=10 2>/dev/null | tr -d '[:space:]')"
    case "$member_size" in
        ''|*[!0-9]*) echo "invalid .deb member size in $archive" >&2; exit 1 ;;
    esac
    member_data=$((offset + 60))
    case "$member" in
        data.tar|data.tar.xz|data.tar.gz|data.tar.zst)
            # `dd bs=1 count=<payload size>` performs one-byte I/O on BSD/macOS and turns a large
            # kernel-modules package into a multi-minute extraction. tail/head seek and copy in
            # normal blocks while remaining part of the macOS base system.
            tail -c "+$((member_data + 1))" "$archive" | head -c "$member_size" > "$out_dir/$member"
            exit 0
            ;;
    esac
    offset=$((member_data + member_size + (member_size % 2)))
done

echo "unexpected .deb layout (no data.tar member): $archive" >&2
exit 1
