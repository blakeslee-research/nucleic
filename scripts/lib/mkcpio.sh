#!/usr/bin/env bash
# Write the fixed Nucleic bootstrap tree as an SVR4/newc cpio archive on stdout.
#
# Keep this implementation to macOS' base command set. The Linux base is an end-user feature, so
# building its initramfs cannot depend on Python, cpio, or the Xcode command-line tools being
# installed on the host.
set -euo pipefail

root="${1:?usage: mkcpio.sh ROOT}"

zeros() {
    local count="$1"
    if [ "$count" -gt 0 ]; then
        dd if=/dev/zero bs=1 count="$count" 2>/dev/null
    fi
}

inode=1
emit() {
    local name="$1" mode="$2" nlink="$3" kind="$4" source="${5:-}"
    local size=0 namesize pad

    case "$kind" in
        file) size="$(wc -c < "$source" | tr -d '[:space:]')" ;;
        link) size="${#source}" ;;
        empty) ;;
        *) echo "mkcpio: unknown entry kind: $kind" >&2; return 1 ;;
    esac

    namesize=$((${#name} + 1))
    # magic, ino, mode, uid, gid, nlink, mtime, filesize, dev major/minor,
    # rdev major/minor, namesize, checksum. Ownership and timestamps are normalized.
    printf '070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X' \
        "$inode" "$mode" 0 0 "$nlink" 0 "$size" 0 0 0 0 "$namesize" 0
    printf '%s\0' "$name"
    pad=$(( (4 - ((110 + namesize) % 4)) % 4 ))
    zeros "$pad"

    case "$kind" in
        file) cat "$source" ;;
        link) printf '%s' "$source" ;;
    esac
    zeros $(( (4 - (size % 4)) % 4 ))
    inode=$((inode + 1))
}

# Modes include the file type bits expected by the kernel's initramfs unpacker.
dir_mode=$((040755))
file_mode=$((0100755))
link_mode=$((0120777))

emit bin          "$dir_mode"  2 empty
emit bin/busybox  "$file_mode" 1 file "$root/bin/busybox"
emit bin/sh       "$link_mode" 1 link busybox
emit dev          "$dir_mode"  2 empty
emit init         "$file_mode" 1 file "$root/init"
emit mnt          "$dir_mode"  2 empty
emit proc         "$dir_mode"  2 empty
emit sys          "$dir_mode"  2 empty
emit TRAILER!!!   0             1 empty
