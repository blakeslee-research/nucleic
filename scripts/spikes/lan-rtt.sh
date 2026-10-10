#!/bin/bash
# F4 spike: LAN RTT / jitter between two Macs over the real direct path.
# See docs/spikes/F4_TWO_MAC_PROCEDURE.md (section B) for the full procedure.
#
#   lan-rtt.sh serve                        # on the far Mac: UDP echo + 1 GiB HTTP load file
#   lan-rtt.sh probe --peer HOST            # on the near Mac: 60 s of 100 ms probes -> CSV
#   lan-rtt.sh probe --peer HOST --load     # same, with a parallel 1 GiB pull from HOST
#
# Why a Python 3 UDP echo pair and not ping: macOS ping refuses -i < 1 s unless root, and
# ICMP is answered in the kernel, so it hides user-space scheduling jitter that a real
# heartbeat (an app-level message) would see. The echo pair measures what B4's 100 ms
# heartbeat would see, needs no root, and needs only /usr/bin/python3 (Command Line Tools,
# already present on any Mac that builds the dev app). Standard library only.
#
# bash 3.2 compatible (macOS /bin/bash). Every environment capture is best-effort: a missing
# tool records "unknown" rather than aborting the run.

set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ANALYZER="$SCRIPT_DIR/lan-rtt-analyze.py"
DEFAULT_OUT="$SCRIPT_DIR/../../docs/spikes/results/lan-rtt"

UDP_PORT=9477
HTTP_PORT=9478
DURATION=60
INTERVAL_MS=100
SIZE=64
OUT_DIR="$DEFAULT_OUT"
PEER=""
LOAD=0
LOAD_URL=""
MEDIUM_OVERRIDE=""
TAG=""
ANALYZE=1
LOAD_MIB=1024

PYTHON="$(command -v /usr/bin/python3 || command -v python3 || true)"

usage() {
  cat <<'EOF'
Usage:
  lan-rtt.sh serve [--port 9477] [--http-port 9478] [--load-mib 1024]
  lan-rtt.sh probe --peer HOST [options]

probe options:
  --peer HOST          far Mac: its LAN IP or <name>.local (NOT a tailnet 100.x address)
  --port N             UDP echo port (default 9477)
  --duration S         seconds of measurement (default 60)
  --interval-ms N      probe interval in ms (default 100, the B4 heartbeat proposal)
  --size N             UDP payload bytes (default 64)
  --load               pull the far Mac's 1 GiB file in parallel while probing (phase=load)
  --load-url URL       pull a different URL instead (implies --load)
  --http-port N        port of the far Mac's `serve` HTTP file (default 9478)
  --medium wifi|wired  override the auto-detected medium
  --tag TEXT           free-text label stored in the CSV (e.g. "studio-to-laptop")
  --out DIR            CSV output dir (default docs/spikes/results/lan-rtt)
  --no-analyze         do not run lan-rtt-analyze.py at the end
EOF
}

die() { echo "lan-rtt: $*" >&2; exit 2; }

[ $# -ge 1 ] || { usage; exit 2; }
CMD="$1"; shift
while [ $# -gt 0 ]; do
  case "$1" in
    --peer) PEER="${2:-}"; shift 2 ;;
    --port) UDP_PORT="${2:-}"; shift 2 ;;
    --http-port) HTTP_PORT="${2:-}"; shift 2 ;;
    --duration) DURATION="${2:-}"; shift 2 ;;
    --interval-ms) INTERVAL_MS="${2:-}"; shift 2 ;;
    --size) SIZE="${2:-}"; shift 2 ;;
    --load) LOAD=1; shift ;;
    --load-url) LOAD=1; LOAD_URL="${2:-}"; shift 2 ;;
    --load-mib) LOAD_MIB="${2:-}"; shift 2 ;;
    --medium) MEDIUM_OVERRIDE="${2:-}"; shift 2 ;;
    --tag) TAG="${2:-}"; shift 2 ;;
    --out) OUT_DIR="${2:-}"; shift 2 ;;
    --no-analyze) ANALYZE=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[ -n "$PYTHON" ] || die "python3 not found (install the Xcode Command Line Tools: xcode-select --install)"

# ---------------------------------------------------------------- python: echo + probe
# One program, two subcommands. Passed on stdin so there is no temp file to leave behind.
run_py() {
"$PYTHON" -I - "$@" <<'PYEOF'
import argparse, math, os, select, socket, struct, sys, time

MAGIC = b"LRTT"
HDR = struct.Struct("!4sIQ")  # magic, seq, sender perf_counter_ns (echoed, unused by us)


def serve(a):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", a.port))
    n = 0
    print("echo: listening on udp/%d (Ctrl-C to stop)" % a.port, flush=True)
    try:
        while True:
            data, addr = s.recvfrom(4096)
            if data[:4] == MAGIC:
                s.sendto(data, addr)
                n += 1
    except KeyboardInterrupt:
        print("echo: %d packets echoed" % n)


def probe(a):
    try:
        addr = socket.getaddrinfo(a.peer, a.port, socket.AF_INET, socket.SOCK_DGRAM)[0][4]
    except OSError as e:
        print("probe: cannot resolve %s: %s" % (a.peer, e), file=sys.stderr)
        return 2
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.connect(addr)  # connected UDP: ICMP port-unreachable surfaces as ECONNREFUSED
    s.setblocking(False)
    pad = b"\0" * max(0, a.size - HDR.size)

    # Reachability check + ARP/Wi-Fi wake: 5 probes 200 ms apart, none recorded.
    heard = 0
    for i in range(5):
        try:
            s.send(HDR.pack(MAGIC, 0xFFFFFFFF, time.perf_counter_ns()) + pad)
        except OSError:
            pass
        r, _, _ = select.select([s], [], [], 0.2)
        if r:
            try:
                s.recv(4096)
                heard += 1
            except OSError:
                pass
    if heard == 0:
        print("probe: no echo from %s:%d - is `lan-rtt.sh serve` running there, and is udp/%d "
              "allowed through its firewall?" % (a.peer, a.port, a.port), file=sys.stderr)
        return 3
    time.sleep(0.2)
    while True:  # drain stragglers from the warm-up
        try:
            s.recv(4096)
        except OSError:
            break

    n = int(round(a.duration * 1000.0 / a.interval_ms))
    interval_ns = int(a.interval_ms * 1e6)
    sent_at = [None] * n
    rtt = [None] * n
    seq = 0
    slips = 0
    refused = 0
    t0 = time.perf_counter_ns()
    end_wait = t0 + n * interval_ns + int(a.grace * 1e9)
    while True:
        now = time.perf_counter_ns()
        if seq < n and now >= t0 + seq * interval_ns:
            if now - (t0 + seq * interval_ns) > interval_ns:
                slips += 1  # the sender itself ran >1 interval late (host stall), flagged
            ts = time.perf_counter_ns()
            try:
                s.send(HDR.pack(MAGIC, seq, ts) + pad)
            except OSError:
                refused += 1
            sent_at[seq] = ts
            seq += 1
            continue
        if seq >= n and now >= end_wait:
            break
        nxt = t0 + seq * interval_ns if seq < n else end_wait
        timeout = max(0, min(nxt, end_wait) - now) / 1e9
        r, _, _ = select.select([s], [], [], timeout)
        if r:
            while True:
                try:
                    data = s.recv(4096)
                except BlockingIOError:
                    break
                except OSError:
                    refused += 1
                    break
                rnow = time.perf_counter_ns()
                if len(data) < HDR.size:
                    continue
                magic, k, _ = HDR.unpack_from(data)
                if magic == MAGIC and k < n and sent_at[k] is not None and rtt[k] is None:
                    rtt[k] = (rnow - sent_at[k]) / 1e6

    os.makedirs(os.path.dirname(os.path.abspath(a.csv)), exist_ok=True)
    with open(a.csv, "w") as f:
        for kv in a.meta:
            f.write("# %s\n" % kv.replace("\n", " "))
        f.write("# interval_ms=%s\n# duration_s=%s\n# size_bytes=%d\n" % (
            a.interval_ms, a.duration, a.size))
        f.write("seq,t_send_s,rtt_ms\n")
        for i in range(n):
            t = "" if sent_at[i] is None else "%.4f" % ((sent_at[i] - t0) / 1e9)
            v = "" if rtt[i] is None else "%.3f" % rtt[i]
            f.write("%d,%s,%s\n" % (i, t, v))
        got = sum(1 for v in rtt if v is not None)
        f.write("# sent=%d\n# received=%d\n# send_slips=%d\n# socket_errors=%d\n" % (
            seq, got, slips, refused))
    print("probe: %d sent, %d received (%.2f%% loss), %d send slips" % (
        seq, got, 100.0 * (seq - got) / max(1, seq), slips))
    return 0


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    ps = sub.add_parser("serve")
    ps.add_argument("--port", type=int, default=9477)
    pp = sub.add_parser("probe")
    pp.add_argument("--peer", required=True)
    pp.add_argument("--port", type=int, default=9477)
    pp.add_argument("--duration", type=float, default=60)
    pp.add_argument("--interval-ms", dest="interval_ms", type=float, default=100)
    pp.add_argument("--size", type=int, default=64)
    pp.add_argument("--grace", type=float, default=1.0)
    pp.add_argument("--csv", required=True)
    pp.add_argument("--meta", action="append", default=[])
    a = p.parse_args()
    if a.cmd == "serve":
        serve(a)
        return 0
    return probe(a)


sys.exit(main())
PYEOF
}

# ---------------------------------------------------------------- environment capture
power_source() {
  pmset -g batt 2>/dev/null | head -1 | sed -n "s/.*drawing from '\(.*\)'.*/\1/p"
}

nic_bytes() {  # nic_bytes IFACE -> "ibytes obytes" (link-layer row of netstat -ib)
  netstat -ib -I "$1" 2>/dev/null | awk '$3 ~ /^<Link/ { print $(NF-4), $(NF-1); exit }'
}

hw_port_for() {  # hw_port_for DEVICE -> "Wi-Fi" / "Ethernet" / ...
  networksetup -listallhardwareports 2>/dev/null | awk -v dev="$1" '
    /^Hardware Port:/ { sub(/^Hardware Port: /, ""); port = $0 }
    /^Device:/ { sub(/^Device: /, ""); if ($0 == dev) { print port; exit } }'
}

wifi_link_detail() {
  system_profiler SPAirPortDataType 2>/dev/null | awk '
    /Current Network Information:/ { f = 1; next }
    /Other Local Wi-Fi Networks:/ { f = 0 }
    f && /(PHY Mode|Channel|Transmit Rate|Signal)/ { gsub(/^ +/, ""); printf "%s%s", sep, $0; sep = "; " }
    END { print "" }'
}

wired_link_detail() {
  ifconfig "$1" 2>/dev/null | awk '/media:/ { sub(/^[ \t]*media: /, ""); print; exit }'
}

# ---------------------------------------------------------------- serve
if [ "$CMD" = "serve" ]; then
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/lan-rtt-serve.XXXXXX")"
  HTTP_PID=""
  cleanup() {
    [ -n "$HTTP_PID" ] && kill "$HTTP_PID" 2>/dev/null
    rm -rf "$WORK"
  }
  trap cleanup EXIT INT TERM
  echo "lan-rtt: creating ${LOAD_MIB} MiB load file ..."
  dd if=/dev/zero of="$WORK/load.bin" bs=1048576 count="$LOAD_MIB" 2>/dev/null
  # Separate process: the Python GIL must not couple the file transfer to the echo loop.
  "$PYTHON" -I -m http.server "$HTTP_PORT" --bind 0.0.0.0 --directory "$WORK" \
    >"$WORK/http.log" 2>&1 &
  HTTP_PID=$!
  sleep 1
  if ! kill -0 "$HTTP_PID" 2>/dev/null; then
    echo "lan-rtt: the HTTP load server failed to start (tcp/$HTTP_PORT busy? a previous serve still running?):" >&2
    cat "$WORK/http.log" >&2
    exit 1
  fi
  echo "lan-rtt: this Mac's addresses (give the one on the LAN to the other Mac):"
  ifconfig 2>/dev/null | awk '/^[a-z0-9]+:/ { i = $1 } /inet / && $2 !~ /^127\./ { print "  " i " " $2 }'
  echo "lan-rtt: HTTP load file on tcp/$HTTP_PORT (/load.bin), UDP echo on udp/$UDP_PORT"
  run_py serve --port "$UDP_PORT"
  exit $?
fi

[ "$CMD" = "probe" ] || { usage; exit 2; }
[ -n "$PEER" ] || die "probe needs --peer HOST"

# ---------------------------------------------------------------- probe
PEER_IP="$("$PYTHON" -I -c 'import socket,sys; print(socket.getaddrinfo(sys.argv[1], None, socket.AF_INET)[0][4][0])' "$PEER" 2>/dev/null)"
[ -n "$PEER_IP" ] || die "cannot resolve $PEER"

ROUTE="$(route -n get "$PEER_IP" 2>/dev/null)"
IFACE="$(printf '%s\n' "$ROUTE" | awk '/interface:/ { print $2; exit }')"
GATEWAY="$(printf '%s\n' "$ROUTE" | awk '/gateway:/ { print $2; exit }')"
[ -n "$IFACE" ] || IFACE="unknown"

PORT_NAME=""
[ "$IFACE" != "unknown" ] && PORT_NAME="$(hw_port_for "$IFACE")"
MEDIUM="other"
case "$PORT_NAME" in
  *Wi-Fi*|*WiFi*|*AirPort*) MEDIUM="wifi" ;;
  *Ethernet*|*LAN*) MEDIUM="wired" ;;
  *Thunderbolt*) MEDIUM="thunderbolt-bridge" ;;
esac
case "$PEER_IP" in 127.*) MEDIUM="loopback" ;; esac
case "$IFACE" in
  lo0) MEDIUM="loopback" ;;
  utun*) MEDIUM="tunnel" ;;
esac
[ -n "$MEDIUM_OVERRIDE" ] && MEDIUM="$MEDIUM_OVERRIDE"

case "$MEDIUM" in
  wifi) LINK="$(wifi_link_detail)" ;;
  *) LINK="$(wired_link_detail "$IFACE")" ;;
esac
[ -n "${LINK:-}" ] || LINK="unknown (record by hand)"

POWER="$(power_source)"; [ -n "$POWER" ] || POWER="unknown"
POWER_LINE="$(pmset -g batt 2>/dev/null | sed -n 2p | sed 's/^[ \t]*//')"
PHASE="idle"; [ "$LOAD" = 1 ] && PHASE="load"
[ "$LOAD" = 1 ] && [ -z "$LOAD_URL" ] && LOAD_URL="http://$PEER_IP:$HTTP_PORT/load.bin"
HOST_NAME="$(scutil --get ComputerName 2>/dev/null || hostname)"
STAMP="$(date +%Y%m%d-%H%M%S)"
SAFE_HOST="$(printf '%s' "$HOST_NAME" | tr -c 'A-Za-z0-9' '-' | sed 's/-*$//')"
CSV="$OUT_DIR/lan-rtt-$SAFE_HOST-to-$(printf '%s' "$PEER" | tr -c 'A-Za-z0-9' '-' | sed 's/-*$//')-$MEDIUM-$PHASE-$STAMP.csv"

echo "lan-rtt: this Mac     : $HOST_NAME ($(sw_vers -productVersion 2>/dev/null), $(sysctl -n hw.model 2>/dev/null))"
echo "lan-rtt: peer         : $PEER ($PEER_IP)"
echo "lan-rtt: route        : interface=$IFACE gateway=${GATEWAY:-none}"
echo "lan-rtt: medium       : $MEDIUM (hardware port: ${PORT_NAME:-unknown})"
echo "lan-rtt: link         : $LINK"
echo "lan-rtt: power (here) : $POWER  ${POWER_LINE}"
echo "lan-rtt: phase        : $PHASE  duration=${DURATION}s interval=${INTERVAL_MS}ms"
case "$IFACE" in utun*) echo "lan-rtt: WARNING: route goes via a tunnel ($IFACE), not the LAN. Use the peer's LAN IP." ;; esac
case "$GATEWAY" in ""|link#*) : ;; *) echo "lan-rtt: WARNING: peer is reached via gateway $GATEWAY - not the same L2 segment, so not a direct LAN path." ;; esac
case "$POWER" in *AC*) : ;; *) echo "lan-rtt: WARNING: this Mac is not on AC (B4 eligibility needs both ends on AC)." ;; esac

META=(
  "tool=lan-rtt.sh"
  "started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  "host=$HOST_NAME"
  "host_os=$(sw_vers -productVersion 2>/dev/null)"
  "host_model=$(sysctl -n hw.model 2>/dev/null)"
  "peer=$PEER"
  "peer_ip=$PEER_IP"
  "iface=$IFACE"
  "gateway=${GATEWAY:-none}"
  "hardware_port=${PORT_NAME:-unknown}"
  "medium=$MEDIUM"
  "link=$LINK"
  "power_source=$POWER"
  "power_detail=$POWER_LINE"
  "phase=$PHASE"
  "tag=$TAG"
)

NIC_BEFORE="$(nic_bytes "$IFACE")"

LOAD_PID=""
LOAD_LOG="$(mktemp "${TMPDIR:-/tmp}/lan-rtt-load.XXXXXX")"
STOP_FLAG="$LOAD_LOG.stop"
if [ "$LOAD" = 1 ]; then
  echo "lan-rtt: starting parallel pull of $LOAD_URL"
  (
    # Back-to-back pulls until told to stop. Each curl logs "bytes seconds" when it finishes;
    # the interface byte counters below are the authoritative total.
    while [ ! -e "$STOP_FLAG" ]; do
      curl -s -o /dev/null --max-time 30 -w '%{size_download} %{time_total}\n' "$LOAD_URL" >>"$LOAD_LOG" 2>/dev/null || sleep 1
    done
  ) &
  LOAD_PID=$!
  sleep 1   # let the transfer ramp before the first sample
fi

stop_load() {
  [ -n "$LOAD_PID" ] || return 0
  touch "$STOP_FLAG"
  pkill -P "$LOAD_PID" curl 2>/dev/null
  kill "$LOAD_PID" 2>/dev/null
  wait "$LOAD_PID" 2>/dev/null
  rm -f "$STOP_FLAG"
  LOAD_PID=""
}
trap 'stop_load; rm -f "$LOAD_LOG"' EXIT INT TERM

META_ARGS=()
for kv in "${META[@]}"; do META_ARGS+=(--meta "$kv"); done

mkdir -p "$OUT_DIR"
T_START="$(date +%s)"
run_py probe --peer "$PEER" --port "$UDP_PORT" --duration "$DURATION" \
  --interval-ms "$INTERVAL_MS" --size "$SIZE" --csv "$CSV" "${META_ARGS[@]}"
RC=$?
T_END="$(date +%s)"
stop_load
[ $RC -eq 0 ] || exit $RC

NIC_AFTER="$(nic_bytes "$IFACE")"
{
  echo "# wall_clock_s=$((T_END - T_START))"
  if [ -n "$NIC_BEFORE" ] && [ -n "$NIC_AFTER" ]; then
    set -- $NIC_BEFORE; IB0=$1; OB0=$2
    set -- $NIC_AFTER; IB1=$1; OB1=$2
    echo "# nic_ibytes_delta=$((IB1 - IB0))"
    echo "# nic_obytes_delta=$((OB1 - OB0))"
  fi
  if [ "$LOAD" = 1 ]; then
    echo "# load_url=$LOAD_URL"
    echo "# load_completed_pulls=$(wc -l <"$LOAD_LOG" | tr -d ' ')"
    echo "# load_completed_bytes=$(awk '{ s += $1 } END { print s + 0 }' "$LOAD_LOG")"
  fi
} >>"$CSV"

echo "lan-rtt: wrote $CSV"
if [ "$ANALYZE" = 1 ] && [ -f "$ANALYZER" ]; then
  echo
  "$PYTHON" -I "$ANALYZER" "$CSV"
fi
