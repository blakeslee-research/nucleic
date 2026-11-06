#!/usr/bin/env bash
# hydrangeaOS rootfs builder (HYDRANGEAOS.md §2.2): mmdebstrap against the pinned Debian snapshot,
# plus (optionally) the local Nucleic package pool. Produces a rootfs tar that CI turns
# into an OCI image (hydrangeaos-base/…) or the VM payload tarball.
#
#   build-rootfs.sh <tier> <arch> [--pool DIR] [--out DIR] [--channel edge|stable]
#
# Needs mmdebstrap and either root or an unshare-capable user. The snapshot mirror serves
# stale Release files by design, hence Check-Valid-Until off (standard snapshot practice).
set -euo pipefail

OS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TIER="${1:?usage: build-rootfs.sh <tier> <arch> [--pool DIR] [--out DIR] [--channel C]}"
ARCH="${2:?missing arch (arm64|amd64)}"
shift 2

POOL="" OUT="$OS_DIR/dist" CHANNEL="${HYDRANGEAOS_CHANNEL:-edge}"
while [ $# -gt 0 ]; do
  case "$1" in
    --pool) POOL="$(cd "$2" && pwd)"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

VERSION="$(cat "$OS_DIR/VERSION")"
# Per-flavor base (HYDRANGEAOS.md §7.4): the VM DESKTOP flavor (N5) builds entirely from a pinned
# Debian FORKY (testing) snapshot for GNOME 50 — trixie ships only GNOME 48 — while every
# other tier, including the HEADLESS VM, stays on the trixie snapshot. One coherent pocket per
# rootfs, no trixie/forky ABI mixing. VARIANT is the os-release identity class
# (base/agent/runner/vm, §2.3); FLAVOR distinguishes the two VM rootfs builds within
# VARIANT=vm (headless vs desktop).
case "$TIER" in
  vm-desktop)
    SUITE="forky"; VARIANT="vm"; FLAVOR="desktop"
    SNAPSHOT="$(cat "$OS_DIR/SNAPSHOT.forky" 2>/dev/null || cat "$OS_DIR/SNAPSHOT")"
    ;;
  vm)
    SUITE="trixie"; VARIANT="vm"; FLAVOR="headless"
    SNAPSHOT="$(cat "$OS_DIR/SNAPSHOT")"
    ;;
  *)
    SUITE="trixie"; VARIANT="$TIER"; FLAVOR=""
    SNAPSHOT="$(cat "$OS_DIR/SNAPSHOT")"
    ;;
esac
MIRROR="https://snapshot.debian.org/archive/debian/${SNAPSHOT}/"
PROFILE="$OS_DIR/mkimage/profiles/$TIER.pkgs"
[ -f "$PROFILE" ] || { echo "no profile for tier '$TIER' ($PROFILE)" >&2; exit 2; }
DEBIAN_KEYRING="${DEBIAN_ARCHIVE_KEYRING:-/usr/share/keyrings/debian-archive-keyring.gpg}"
[ -r "$DEBIAN_KEYRING" ] || {
  echo "Debian archive keyring not found at $DEBIAN_KEYRING" >&2
  echo "install a current debian-archive-keyring or set DEBIAN_ARCHIVE_KEYRING" >&2
  exit 2
}

pkg_list() { grep -vE '^\s*(#|$)' "$1" | tr '\n' ',' | sed 's/,$//'; }
INCLUDE="$(pkg_list "$PROFILE")"

SOURCES=("deb [check-valid-until=no] $MIRROR $SUITE main")
if [ -n "$POOL" ]; then
  # Flat file:// repo over the pool; trusted because it is CI's own just-built artifact —
  # end-user trust comes from the signed hosted repo (repo/publish.sh), not this path.
  if [ ! -f "$POOL/Packages" ] || [ -n "$(find "$POOL" -name '*.deb' -newer "$POOL/Packages" 2>/dev/null)" ]; then
    (cd "$POOL" && dpkg-scanpackages --multiversion . > Packages)
  fi
  # Late packages (profiles/<tier>.late-pkgs) install via a finish hook AFTER every
  # Debian package is configured — mandatory for hydrashell-default-shell: apt's configure
  # order is not deterministic, so a mid-transaction divert would run the remaining
  # Debian postinsts under hydrashell (observed: ca-certificates' UTF-8 filenames mangled).
  # The divert must be the image's final configure step.
  LATE_DEBS=()
  LPROFILE="$OS_DIR/mkimage/profiles/$TIER.late-pkgs"
  if [ -f "$LPROFILE" ]; then
    while IFS= read -r pkg; do
      deb="$(ls "$POOL/${pkg}_"*.deb 2>/dev/null | head -1)"
      if [ -n "$deb" ]; then
        LATE_DEBS+=("$deb")
      elif [ "${HYDRANGEAOS_STRICT:-0}" = "1" ]; then
        echo "ERROR: late package $pkg absent from pool" >&2; exit 1
      else
        echo "WARNING: late package $pkg absent from pool — building WITHOUT it" >&2
      fi
    done < <(grep -vE '^\s*(#|$)' "$LPROFILE")
  fi

  NPROFILE="$OS_DIR/mkimage/profiles/$TIER.hydrangeaos-pkgs"
  if [ -f "$NPROFILE" ]; then
    # Only request packages the pool actually carries: local builds legitimately lack
    # some (e.g. hydrangeaos-keyring without the signing key). Loud per-package warning;
    # HYDRANGEAOS_STRICT=1 (CI) turns any gap into a hard failure.
    while IFS= read -r pkg; do
      if grep -qx "Package: $pkg" "$POOL/Packages"; then
        INCLUDE="$INCLUDE,$pkg"
      elif [ "${HYDRANGEAOS_STRICT:-0}" = "1" ]; then
        echo "ERROR: $pkg requested by $TIER tier but absent from pool" >&2; exit 1
      else
        echo "WARNING: $pkg absent from pool — building WITHOUT it" >&2
      fi
    done < <(grep -vE '^\s*(#|$)' "$NPROFILE")
  fi
  SOURCES+=("deb [trusted=yes] copy://$POOL ./")
fi

mkdir -p "$OUT"
TAR="$OUT/hydrangeaos-$TIER-$VERSION-$ARCH.tar"

export HYDRANGEAOS_TIER="$TIER" HYDRANGEAOS_VERSION="$VERSION" HYDRANGEAOS_ARCH="$ARCH" \
       HYDRANGEAOS_CHANNEL="$CHANNEL" HYDRANGEAOS_SNAPSHOT="$SNAPSHOT" HYDRANGEAOS_SUITE="$SUITE" \
       HYDRANGEAOS_VARIANT="$VARIANT" HYDRANGEAOS_FLAVOR="$FLAVOR"

# Bind-mount a real /proc for the install (hooks/proc-mount.sh explains why mmdebstrap's
# own chroot/mount/proc is not enough here). --setup-hook runs before any package is
# downloaded, so systemd's postinst sees /proc; the matching unmount is the LAST
# customize-hook below, so nothing is still mounted when mmdebstrap tars the tree.
HOOKS=(--setup-hook="$OS_DIR/mkimage/hooks/proc-mount.sh mount"' "$1"')
if [ "${#LATE_DEBS[@]}" -gt 0 ]; then
  LATE_ARGS=""
  for deb in "${LATE_DEBS[@]}"; do
    b="$(basename "$deb")"
    HOOKS+=(--customize-hook="copy-in $deb /tmp")
    LATE_ARGS="$LATE_ARGS /tmp/$b"
  done
  HOOKS+=(--customize-hook="chroot \"\$1\" dpkg -i$LATE_ARGS")
  HOOKS+=(--customize-hook="rm -f$(printf ' "$1"%s' $LATE_ARGS)")
fi
HOOKS+=(--customize-hook="$OS_DIR/mkimage/hooks/00-identity.sh"' "$1"')
# Must stay LAST: mmdebstrap runs customize-hooks in command-line order, and every hook
# above still wants /proc (the late-package dpkg -i runs maintainer scripts too).
HOOKS+=(--customize-hook="$OS_DIR/mkimage/hooks/proc-mount.sh unmount"' "$1"')

# mmdebstrap's tempdir lives under a WORK dir we own. If mmdebstrap dies between the two
# proc-mount.sh hooks (a failed apt-get update, a failed install), the unmount hook never
# runs: mmdebstrap's own cleanup then fails with "rm: skipping …/proc, since it's on a
# different device" and leaves the host's /proc bind-mounted on the runner. The trap pops
# anything still mounted under WORK (deepest first) and only then removes it, never
# crossing a filesystem boundary.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hydrangeaos-rootfs.XXXXXX")"
cleanup() {
  awk -v w="$WORK/" 'index($5, w) == 1 { print $5 }' /proc/self/mountinfo | sort -r |
    while IFS= read -r m; do umount -l "$m" || true; done
  rm -rf --one-file-system "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

echo "hydrangeaOS $VERSION/$CHANNEL: tier=$TIER arch=$ARCH snapshot=$SNAPSHOT pool=${POOL:-none}"
# snapshot.debian.org intermittently 503s ("No healthy backends") from its CDN. apt's
# default 3 quick retries fail the whole strap on a blip, so retry each fetch up to 10
# times with apt's exponential backoff (1s, 2s, 4s, … capped at 30s, about 4 min per file).
TMPDIR="$WORK" mmdebstrap \
  --architectures="$ARCH" \
  --variant=apt \
  --keyring="$DEBIAN_KEYRING" \
  --include="$INCLUDE" \
  --aptopt='Acquire::Check-Valid-Until "false"' \
  --aptopt='Acquire::Retries "10"' \
  --aptopt='Acquire::Retries::Delay "true"' \
  --skip=chroot/mount/proc \
  "${HOOKS[@]}" \
  "$SUITE" "$TAR" "${SOURCES[@]}"

echo "built $TAR"
