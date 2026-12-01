# Shared settings for the G0 lab. Source this from every script.
# Three containers on one network: LAB (CA, test DNS, client, scanners), VPS (edge), GW (gateway).
# The worktree is mounted at the same path in all three; state/ is the shared scratch directory (gitignored,
# holds run-time keys and certificates, removed by scripts/clean.sh).
export SPIKE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export STATE="$SPIKE_DIR/state"
export BIN=/tmp/bin                    # per container, outside the tree
export LAB_IP=${LAB_IP:-192.168.64.3}
export VPS_IP=${VPS_IP:-192.168.64.4}
export GW_IP=${GW_IP:-192.168.64.5}
export NAME=${NAME:-gw.g0.test}
export ACME_DIR=https://$LAB_IP:14000/dir
export CHALLTEST=http://$LAB_IP:8055
