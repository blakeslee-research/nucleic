#!/usr/bin/env bash
# LAB container. Starts the local ACME test CA (Pebble) and its challenge test server (DNS only: the gateway
# answers TLS-ALPN-01 itself). Usage: lab-ca.sh [validity_seconds] [retry_after_seconds]
# Pebble and pebble-challtestsrv are built from a shallow clone of github.com/letsencrypt/pebble into /tmp/work.
set -euo pipefail
source "$(dirname "$0")/env.sh"
VALIDITY=${1:-3600}; RETRY=${2:-1}
mkdir -p "$STATE" /tmp/work "$BIN"
if [ ! -x "$BIN/pebble" ]; then
  (cd /tmp/work && { [ -d pebble ] || git clone -q --depth 1 https://github.com/letsencrypt/pebble.git; }
   cd pebble && go build -o "$BIN/pebble" ./cmd/pebble && go build -o "$BIN/pebble-challtestsrv" ./cmd/pebble-challtestsrv)
fi
pkill -f "$BIN/pebble-challtestsrv" 2>/dev/null || true; pkill -f "$BIN/pebble -config" 2>/dev/null || true; sleep 0.5
# a throwaway CA for Pebble's own HTTPS listener, so the gateway's ACME client verifies the directory over TLS normally
if [ ! -f "$STATE/dir-ca.pem" ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=g0 test directory CA" \
    -keyout "$STATE/dir-ca.key" -out "$STATE/dir-ca.pem" 2>/dev/null
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=pebble" -keyout "$STATE/dir.key" -out /tmp/dir.csr 2>/dev/null
  printf "subjectAltName=IP:%s,IP:127.0.0.1,DNS:localhost\n" "$LAB_IP" > /tmp/dir.ext
  openssl x509 -req -in /tmp/dir.csr -CA "$STATE/dir-ca.pem" -CAkey "$STATE/dir-ca.key" -CAcreateserial -days 2 -extfile /tmp/dir.ext -out "$STATE/dir.pem" 2>/dev/null
fi
cat > /tmp/pebble-config.json <<JSON
{"pebble":{"listenAddress":"0.0.0.0:14000","managementListenAddress":"0.0.0.0:15000",
 "certificate":"$STATE/dir.pem","privateKey":"$STATE/dir.key",
 "httpPort":5002,"tlsPort":443,"ocspResponderURL":"","externalAccountBindingRequired":false,
 "retryAfter":{"authz":$RETRY,"order":$RETRY},"keyAlgorithm":"ecdsa",
 "profiles":{"default":{"description":"g0","validityPeriod":$VALIDITY}}}}
JSON
nohup "$BIN/pebble-challtestsrv" -management :8055 -dnsserver :8053 -http01= -https01= -doh= -tlsalpn01= -defaultIPv6= -defaultIPv4 "$GW_IP" > /tmp/challtestsrv.log 2>&1 &
PEBBLE_VA_NOSLEEP=${NOSLEEP:-1} PEBBLE_WFE_NONCEREJECT=${NONCEREJECT:-0} PEBBLE_AUTHZREUSE=${AUTHZREUSE:-0} nohup "$BIN/pebble" -config /tmp/pebble-config.json -dnsserver 127.0.0.1:8053 > /tmp/pebble.log 2>&1 &
for i in $(seq 1 50); do curl -sk -m 1 https://127.0.0.1:15000/roots/0 -o "$STATE/acme-root.pem" && break; sleep 0.2; done
echo "pebble up, validity ${VALIDITY}s, Retry-After ${RETRY}s"; head -c 60 "$STATE/acme-root.pem"; echo
