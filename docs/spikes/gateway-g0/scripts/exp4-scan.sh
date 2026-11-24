#!/usr/bin/env bash
# LAB container. Experiment 4 (risk R5 smoke check): scanners, protocol conformance scripts and the mutation fuzzer
# against the gateway listener directly and through the forwarder. Results go to /tmp/scan/<label>-<tool>.txt.
#   exp4-scan.sh direct=192.168.64.5 forwarder=192.168.64.4
# Needs nmap, sslscan, python3 with tlslite-ng and ecdsa (pip install --break-system-packages tlslite-ng ecdsa) and a
# clone of https://github.com/tlsfuzzer/tlsfuzzer in /tmp/work. Run the forwarder with raised limits (-rate, -burst,
# -per-ip) or the tools are rate limited, which is itself a result. testssl.sh was tried and abandoned: its /dev/tcp
# sockets fail in this container ("5: Bad file descriptor") and hydrashell, the container's /bin/bash, rejects its regex.
set -uo pipefail
source "$(dirname "$0")/env.sh"
FUZZ_SECONDS=${FUZZ_SECONDS:-180}
TLSFUZZER=${TLSFUZZER:-/tmp/work/tlsfuzzer}
SCRIPTS=${SCRIPTS:-"test-tls13-conversation test-tls13-malformed-messages test-tls13-finished test-tls13-record-layer-limits \
test-tls13-version-negotiation test-tls13-ccs test-tls13-empty-alert test-tls13-lengths test-tls13-nociphers \
test-tls13-unrecognised-groups test-tls13-zero-length-data test-tls13-legacy-version test-tls13-large-number-of-extensions"}
mkdir -p /tmp/scan
for spec in "$@"; do
  label=${spec%%=*}; ip=${spec#*=}
  echo "=== $label ($ip) $(date +%T)"
  nmap -Pn -p 443 --script ssl-enum-ciphers,ssl-cert -sV --version-light "$ip" --script-args "tls.servername=$NAME" > "/tmp/scan/$label-nmap.txt" 2>&1
  sslscan --no-colour --sni-name="$NAME" "$ip:443" > "/tmp/scan/$label-sslscan.txt" 2>&1
  # tlsfuzzer connects to the name it is given, so point the name at this target for the run
  grep -v " $NAME\$" /etc/hosts > /tmp/hosts.new; echo "$ip $NAME" >> /tmp/hosts.new; cat /tmp/hosts.new > /etc/hosts
  : > "/tmp/scan/$label-tlsfuzzer.txt"
  # tlsfuzzer cannot send an SNI, and the forwarder refuses a hello without one, so through the forwarder only the
  # first script runs and it is expected to fail at the first message. Direct runs need gw -serve-without-sni.
  RUN=$SCRIPTS; if [ "$label" != direct ]; then RUN=test-tls13-conversation; fi
  for s in $RUN; do
    [ -f "$TLSFUZZER/scripts/$s.py" ] || { echo "$s: not in this tlsfuzzer checkout" >> "/tmp/scan/$label-tlsfuzzer.txt"; continue; }
    out=$(cd "$TLSFUZZER" && PYTHONPATH=. timeout 150 python3 "scripts/$s.py" -h "$NAME" -p 443 2>&1); rc=$?
    echo "### $s rc=$rc" >> "/tmp/scan/$label-tlsfuzzer.txt"
    echo "$out" | grep -E "^(Test end|successful:|failed:|skipped|total:|Basic|Test .*:|  )" | tail -12 >> "/tmp/scan/$label-tlsfuzzer.txt"
    echo "$out" | grep -E "Test (end|failed)|Unexpected|  \(" | head -8 >> "/tmp/scan/$label-tlsfuzzer.txt"
  done
  FUZZ_SEED=${FUZZ_SEED:-1} python3 -I "$SPIKE_DIR/fuzz/tlsfuzz.py" "$ip" 443 "$NAME" "$FUZZ_SECONDS" 8 > "/tmp/scan/$label-fuzz.txt" 2>&1
  echo "done $label $(date +%T)"
done
