#!/usr/bin/env bash
# NAT simulation: one client against TWO hosts behind the same home NAT (the "home cluster"
# case in hydrangea/docs/HYDRANGEA_BRIDGED_DIRECT_PLAN.md §2.2–2.4, D3). Drives the real punch
# core (`nucleic-punch-harness`) for client→hostB and client→hostC at the same time.
#
#     client ── natA ──┐            ┌── natB ──┬── hostB 10.0.2.2
#     10.0.1.2          │  inet ns  │          └── hostC 10.0.2.3
#                  198.51.100.x  (STUN)  203.0.113.x
#
# natB is port-preserving (endpoint-independent mapping, the usual home router); Linux
# conntrack filters by address AND port, like most consumer routers. natA is the client's NAT:
#   cellular  `masquerade random` → symmetric (a carrier-grade NAT)
#   cone      port-preserving      → cone
#
# Expected (the point of the scenario: both hosts behave the SAME, so a per-host difference
# in the field must come from something else — IPv6, a firewall, or a transient failure):
#   cellular  client classifies symmetric; both punches fail
#   cone      both punches succeed
#
# Usage:  sudo scripts/nat-sim/two-hosts.sh <cellular|cone> [harness_path]
# Requires root (netns + nftables), iproute2, nftables and a built harness. The reflexive
# punch depends on the kernel's nf_conntrack behaviour (see README "Punch-through caveat").
set -euo pipefail

MODE="${1:-cellular}"
HARNESS="${2:-.build/debug/nucleic-punch-harness}"

if [[ $EUID -ne 0 ]]; then echo "error: must run as root (netns + nftables)" >&2; exit 1; fi
if [[ ! -x "$HARNESS" ]]; then echo "error: harness not found at $HARNESS" >&2; exit 1; fi
case "$MODE" in cellular|cone) ;; *) echo "error: mode must be cellular|cone" >&2; exit 1;; esac

NSES=(client hostB hostC natA natB inet)
WORK="$(mktemp -d)"
cleanup() {
  [[ -n "${STUN_PID1:-}" ]] && kill "$STUN_PID1" 2>/dev/null || true
  [[ -n "${STUN_PID2:-}" ]] && kill "$STUN_PID2" 2>/dev/null || true
  for ns in "${NSES[@]}"; do ip netns del "$ns" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "==> building topology (mode: $MODE)"
for ns in "${NSES[@]}"; do ip netns add "$ns"; done

link() { # ns1 if1 addr1  ns2 if2 addr2   (an empty addr leaves that end unaddressed)
  ip link add "$2" netns "$1" type veth peer name "$5" netns "$4"
  [[ -n "$3" ]] && ip -n "$1" addr add "$3" dev "$2"; ip -n "$1" link set "$2" up
  [[ -n "$6" ]] && ip -n "$4" addr add "$6" dev "$5"; ip -n "$4" link set "$5" up
}
link client c-nat 10.0.1.2/24      natA nat-c 10.0.1.1/24
link natA  a-inet 198.51.100.2/24  inet inet-a 198.51.100.1/24
link inet  inet-b 203.0.113.1/24   natB nat-b 203.0.113.2/24

# The home LAN: a bridge in natB with both hosts on it.
ip -n natB link add br0 type bridge
ip -n natB addr add 10.0.2.1/24 dev br0
ip -n natB link set br0 up
link natB b-hostB "" hostB eth0 10.0.2.2/24
link natB b-hostC "" hostC eth0 10.0.2.3/24
ip -n natB link set b-hostB master br0
ip -n natB link set b-hostC master br0

for ns in "${NSES[@]}"; do ip -n "$ns" link set lo up; done

ip -n client route add default via 10.0.1.1
ip -n hostB route add default via 10.0.2.1
ip -n hostC route add default via 10.0.2.1
ip -n natA route add 203.0.113.0/24 via 198.51.100.1
ip -n natB route add 198.51.100.0/24 via 203.0.113.1

enable_forwarding() {
  if ip netns exec "$1" sh -c 'command -v sysctl >/dev/null'; then
    ip netns exec "$1" sysctl -qw net.ipv4.ip_forward=1
  else
    ip netns exec "$1" sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward'
  fi
}
for ns in natA natB inet; do enable_forwarding "$ns"; done

nat_rules() { # ns wan-if flag
  # nftables first; kernels built without nf_tables (CONFIG_NF_TABLES unset, e.g. the
  # hydrangeaos scratch kernel) still have legacy iptables NAT, with the same semantics.
  if ip netns exec "$1" nft -f - 2>/dev/null <<EOF
table ip nat {
  chain post {
    type nat hook postrouting priority 100;
    oifname "$2" masquerade $3
  }
}
EOF
  then return 0; fi
  local random=(); [[ "$3" == random ]] && random=(--random)
  ip netns exec "$1" iptables -t nat -A POSTROUTING -o "$2" -j MASQUERADE "${random[@]}"
}
CLIENT_FLAG=""; [[ "$MODE" == "cellular" ]] && CLIENT_FLAG="random"
nat_rules natA a-inet "$CLIENT_FLAG"
nat_rules natB nat-b ""

STUN_PORT=3478
echo "==> starting two STUN servers in inet ns"
ip netns exec inet "$HARNESS" stun-server --port "$STUN_PORT" --bind 198.51.100.1 &
STUN_PID1=$!
ip netns exec inet "$HARNESS" stun-server --port "$STUN_PORT" --bind 203.0.113.1 &
STUN_PID2=$!
sleep 1
STUN_ENV="NUCLEIC_STUN_SERVERS=198.51.100.1:$STUN_PORT,203.0.113.1:$STUN_PORT"

echo "==> classifying NATs"
# `classify` prints {"natClass":"cone|symmetric|unknown",...}; its exit code only flags unknown.
nat_class() { # ns
  ip netns exec "$1" env "$STUN_ENV" "$HARNESS" classify 2>/dev/null \
    | sed -n 's/.*"natClass":"\([a-z]*\)".*/\1/p'
}
CLASS_CLIENT="$(nat_class client || true)"
CLASS_B="$(nat_class hostB || true)"
echo "    client: ${CLASS_CLIENT:-?}  hostB: ${CLASS_B:-?}"

echo "==> punching client <-> hostB and client <-> hostC concurrently"
punch() { # ns role out peer token peertoken
  ip netns exec "$1" env "$STUN_ENV" "$HARNESS" punch \
    --role "$2" --out "$WORK/$3.cand" --peer-file "$WORK/$4.cand" \
    --token "$5" --peer-token "$6" --budget 12
}
set +e
punch client a cb hb aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb &
P1=$!
punch hostB  b hb cb bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa &
P2=$!
punch client a cc hc cccccccccccccccccccccccccccccccc dddddddddddddddddddddddddddddddd &
P3=$!
punch hostC  b hc cc dddddddddddddddddddddddddddddddd cccccccccccccccccccccccccccccccc &
P4=$!
# Never a bare `wait`: the STUN servers are background jobs too and never exit.
wait "$P1"; RCB=$?; wait "$P2"; RB=$?; wait "$P3"; RCC=$?; wait "$P4"; RC=$?
set -e

echo "==> results: client↔hostB: client=$RCB host=$RB | client↔hostC: client=$RCC host=$RC"

B_OK=$(( RCB == 0 && RB == 0 ))
C_OK=$(( RCC == 0 && RC == 0 ))
if [[ "$MODE" == "cone" ]]; then
  if [[ "$CLASS_CLIENT" == cone ]] && (( B_OK && C_OK )); then
    echo "PASS: cone client punched both hosts"; exit 0
  fi
  echo "FAIL: cone mode (client=$CLASS_CLIENT hostB=$B_OK hostC=$C_OK)"; exit 1
fi
# cellular: the client must classify symmetric, and both hosts must behave the same.
if [[ "$CLASS_CLIENT" == symmetric ]] && (( B_OK == C_OK )); then
  echo "PASS: symmetric client; both hosts behaved the same (punched=$B_OK)"
  exit 0
fi
echo "FAIL: cellular mode (client=$CLASS_CLIENT hostB punched=$B_OK hostC punched=$C_OK)"
exit 1
