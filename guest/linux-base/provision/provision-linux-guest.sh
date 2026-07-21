#!/bin/bash
# Phase-2 first-boot provisioning for the headless naros-vm (docs/NAROS.md §7.4, milestone N4).
#
# Runs ONCE, as root, from `nucleic-firstboot.service` the first time the installed naros base
# rootfs boots. narOS collapses what the old Ubuntu script hand-installed (agent, sudoers,
# toolchain, desktop, AT-SPI, Firefox) into the `naros-tier-vm` meta-package — so this shrinks
# to: install that meta from the hosted apt repo, then write the readiness flag the host waits
# on. nash is ALREADY the forced shell (the divert is baked into the base rootfs), and the vsock
# control-plane agent is already up (the bootstrap bakes + enables it, so the host can poll this
# readiness flag while apt runs). The GNOME 50 desktop flavor extends naros-tier-vm in N5.
#
# The guest is a disposable, NAT-isolated VM; provisioning is unattended.
set -x
exec >>/var/log/nucleic-provision.log 2>&1
export DEBIAN_FRONTEND=noninteractive

log() { echo "[naros-provision $(date -u +%H:%M:%S)] $*"; }
progress() { echo "$*" > /var/lib/nucleic/progress; }   # tail'd by the host for a live sub-step

mkdir -p /var/lib/nucleic

# Wait for NAT DHCP so the hosted apt repo resolves (naros-keyring ships the source entry).
log "waiting for network"
progress "Waiting for network"
for i in $(seq 1 60); do
    getent hosts apt.naros.nucleic.blakeslee.xyz >/dev/null 2>&1 && break
    sleep 2
done

# The one substantive step: pull the VM tier (vsock agent, sudoers, systemd/dbus). Everything
# the old provisioner did by hand now lives in the meta-package's dependency graph (§7.4).
log "installing the naros-vm tier (apt install naros-tier-vm)"
progress "Installing the naros-vm tier"
apt-get update -y || true
apt-get install -y naros-tier-vm || log "WARN: naros-tier-vm install failed (is the hosted apt repo live?)"

# Seal: stop re-running, reclaim space, signal readiness (the host's gate before it powers off).
log "sealing the base"
progress "Finalizing"
systemctl disable nucleic-firstboot.service 2>/dev/null || true
apt-get clean || true
sync
touch /var/lib/nucleic/provisioned
log "provisioning complete"
