#!/bin/bash
# Build hydrangead_<version>_<arch>.deb (platform plan D1 slice 7).
#
#   build.sh [--binary <path>] [--build] [--version <v>] [--arch <a>] [--out <dir>]
#            [--scratch-path <dir>] [--no-strip]
#
#   --binary   use this hydrangead executable (default: build one, see --build)
#   --build    build it first: `swift build -c release --product hydrangead --static-swift-stdlib`
#              (the default when --binary is absent). The Swift runtime and Foundation are linked
#              statically, so the package needs only the system libraries below.
#   --version  the package version (default: read from `hydrangead --version`)
#   --arch     the Debian architecture (default: dpkg --print-architecture)
#   --out      where the .deb lands (default: ./out next to this script)
#   --scratch-path  SwiftPM's --scratch-path for the build
#   --no-strip keep the debug info in the packaged binary (stripped by default)
#
# Depends is computed from the binary's real shared-library needs with dpkg-shlibdeps, so it is
# exact for the build host's distribution (it falls back to the Ubuntu noble set when
# dpkg-shlibdeps is not installed). Recommends are the tools the host-kernel rung and the
# microVM rung use at run time; the daemon is shell-only and fully functional without them.
#
# Needs: dpkg-deb (dpkg), and for the default path swift plus the build libraries
# libarchive-dev libbz2-dev liblzma-dev zlib1g-dev libssl-dev libsqlite3-dev (dpkg-dev for dpkg-shlibdeps).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
package_root=$(cd "$here/../.." && pwd)   # hydrangea/
binary=""
build=0
version=""
arch=""
out="$here/out"
scratch=""
strip_binary=1

while [ $# -gt 0 ]; do
    case "$1" in
    --no-strip) strip_binary=0; shift ;;
    --binary) binary=$2; shift 2 ;;
    --build) build=1; shift ;;
    --version) version=$2; shift 2 ;;
    --arch) arch=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --scratch-path) scratch=$2; shift 2 ;;
    -h | --help) sed -n "2,26p" "$0"; exit 0 ;;
    *) echo "build.sh: unknown argument $1" >&2; exit 2 ;;
    esac
done

if [ -z "$binary" ]; then build=1; fi
if [ "$build" = 1 ]; then
    scratch_args=()
    if [ -n "$scratch" ]; then scratch_args=(--scratch-path "$scratch"); fi
    (cd "$package_root" && swift build -c release --product hydrangead --static-swift-stdlib \
        ${scratch_args[@]+"${scratch_args[@]}"})
    bin_path=$(cd "$package_root" && swift build -c release --product hydrangead \
        --static-swift-stdlib ${scratch_args[@]+"${scratch_args[@]}"} --show-bin-path)
    binary="$bin_path/hydrangead"
fi
[ -x "$binary" ] || { echo "build.sh: $binary is not an executable" >&2; exit 1; }

if [ -z "$version" ]; then
    version=$("$binary" --version | sed -n 's/^hydrangead \([0-9][0-9A-Za-z.+~-]*\).*/\1/p')
fi
[ -n "$version" ] || { echo "build.sh: cannot read the version from $binary --version" >&2; exit 1; }
if [ -z "$arch" ]; then arch=$(dpkg --print-architecture); fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
root="$stage/root"

install -d -m 0755 "$root/DEBIAN" "$root/usr/bin" "$root/usr/lib/systemd/system" \
    "$root/etc/hydrangead" "$root/usr/share/doc/hydrangead/examples"
install -m 0755 "$binary" "$root/usr/bin/hydrangead"
# A release SwiftPM build still carries debug info, most of the binary's size.
if [ "$strip_binary" = 1 ] && command -v strip >/dev/null 2>&1; then
    strip --strip-unneeded "$root/usr/bin/hydrangead"
fi
install -m 0644 "$package_root/packaging/systemd/hydrangead.service" \
    "$root/usr/lib/systemd/system/hydrangead.service"
install -m 0644 "$package_root/packaging/config/config.json" "$root/etc/hydrangead/config.json"
install -m 0644 "$package_root/packaging/systemd/hydrangead-rung2.conf" \
    "$root/usr/share/doc/hydrangead/examples/rung2.conf"
install -m 0644 "$package_root/packaging/config/config.rung2.json" \
    "$root/usr/share/doc/hydrangead/examples/config.rung2.json"
install -m 0644 "$package_root/packaging/deb/README.packaging.md" \
    "$root/usr/share/doc/hydrangead/README.packaging.md"
cat > "$root/usr/share/doc/hydrangead/copyright" <<'EOF'
hydrangead is distributed with the Hydrangea SDK. See the Hydrangea repository for its license.
EOF
chmod 0644 "$root/usr/share/doc/hydrangead/copyright"
install -m 0755 "$package_root/packaging/deb/postinst" "$root/DEBIAN/postinst"
install -m 0755 "$package_root/packaging/deb/prerm" "$root/DEBIAN/prerm"
install -m 0755 "$package_root/packaging/deb/postrm" "$root/DEBIAN/postrm"
echo /etc/hydrangead/config.json > "$root/DEBIAN/conffiles"

# Depends: what the binary needs at run time, resolved to packages by dpkg-shlibdeps.
depends=""
if command -v dpkg-shlibdeps >/dev/null 2>&1; then
    mkdir -p "$stage/shlibs/debian"
    printf 'Source: hydrangead\n\nPackage: hydrangead\nArchitecture: any\n' \
        > "$stage/shlibs/debian/control"
    depends=$(cd "$stage/shlibs" \
        && dpkg-shlibdeps -O -e"$root/usr/bin/hydrangead" 2>/dev/null \
        | sed -n 's/^shlibs:Depends=//p')
fi
if [ -z "$depends" ]; then
    # dpkg-shlibdeps unavailable (or the binary is fully static): the Ubuntu noble set for the
    # --static-swift-stdlib build.
    depends="libc6, libgcc-s1, libstdc++6, zlib1g, libbz2-1.0, liblzma5, libarchive13t64, libssl3t64, libsqlite3-0"
fi
depends="$depends, adduser"

installed_size=$(du -sk "$root" | cut -f1)
cat > "$root/DEBIAN/control" <<EOF
Package: hydrangead
Version: $version
Section: admin
Priority: optional
Architecture: $arch
Maintainer: Hydrangea <hydrangea@localhost>
Installed-Size: $installed_size
Depends: $depends
Recommends: crun, cloud-hypervisor, virtiofsd, util-linux
Description: Hydrangea host daemon
 hydrangead runs agents on a host with no host app: a headless Hydrangea node
 (pairing, leases, approvals), a local control socket (hydrangead control, hydrangead
 pair) and the workspace ladder. It runs as the hydrangead account on the shell-only rung;
 the hydrangeaOS host-kernel rung (crun containers under the kernel's gate) and the microVM
 rung (cloud-hypervisor, virtiofsd) are opt-in, see /usr/share/doc/hydrangead.
EOF

mkdir -p "$out"
deb="$out/hydrangead_${version}_${arch}.deb"
dpkg-deb -Zxz --root-owner-group --build "$root" "$deb" >/dev/null
echo "$deb"
