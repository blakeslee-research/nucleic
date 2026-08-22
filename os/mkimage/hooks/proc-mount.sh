#!/bin/sh
# mmdebstrap hook pair: give the chroot a real /proc for the duration of the package
# install, then take it away again before mmdebstrap tars the tree.
#
#   proc-mount.sh mount   <rootfs>   --setup-hook, before anything is installed
#   proc-mount.sh unmount <rootfs>   LAST --customize-hook, immediately before the tar
#
# Why: systemd's postinst runs systemd-tmpfiles, and since systemd 261 (Debian forky —
# so the vm-desktop flavor reached it first) that REFUSES to run without /proc:
# "/proc/ is not mounted, but required for successful operation of systemd-tmpfiles".
# dpkg reports it as "old systemd package postinst maintainer script subprocess failed"
# and mmdebstrap turns it into "E: setup failed". Trixie's systemd only warned ("Proceeding
# anyway. Your mileage may vary."), which is why every other tier strapped for this long
# with no /proc at all.
#
# mmdebstrap does mount /proc itself (chroot/mount/proc), but that mount is silently
# refused on the CI runner: the job runs in a container whose /proc carries Docker's masked
# paths, and the kernel will not let an unshared mount namespace mount a fresh procfs whose
# source it cannot see in full. Debian #1031222 is exactly this failure in debootstrap,
# fixed there by falling back to a bind mount of the host's /proc — always permitted, and
# what this does. build-rootfs.sh passes --skip=chroot/mount/proc so mmdebstrap's own
# attempt cannot stack a second mount on top of this one: unmount must pop exactly one
# mount, because anything still mounted at tar time would serialize the HOST's /proc into
# the image. /sys and /dev stay as mmdebstrap leaves them — systemd warns about /sys but
# nothing has made it fatal, and every mount here is one more thing to get off the tree.
set -eu

ACTION="${1:?usage: proc-mount.sh mount|unmount <rootfs>}"
R="${2:?missing rootfs dir}"

case "$ACTION" in
  mount)
    mkdir -p "$R/proc"
    if mount --bind /proc "$R/proc"; then
      # Detach from the host's propagation tree so the unmount below can never propagate
      # back out and disturb the runner's own /proc.
      mount --make-private "$R/proc"
      # The mount is only worth anything if the dpkg/apt calls that follow can see it —
      # assert it landed rather than discovering it inside a maintainer script.
      [ -e "$R/proc/self" ] || { echo "ERROR: $R/proc mounted but empty" >&2; exit 1; }
    elif [ "${HYDRANGEAOS_STRICT:-0}" = "1" ]; then
      echo "ERROR: could not bind-mount /proc into $R — systemd's postinst will fail" >&2
      exit 1
    else
      # Local/unsigned builds keep the same graceful degradation the rest of the builder
      # has: strap without /proc and let systemd warn, exactly as before this hook existed.
      echo "WARNING: could not bind-mount /proc into $R — building WITHOUT it" >&2
    fi
    ;;
  unmount)
    if mountpoint -q "$R/proc"; then
      umount "$R/proc"
    fi
    if mountpoint -q "$R/proc"; then
      echo "ERROR: $R/proc is still mounted — refusing to tar the host's procfs into the image" >&2
      exit 1
    fi
    ;;
  *)
    echo "unknown action: $ACTION (expected mount or unmount)" >&2
    exit 2
    ;;
esac
