#!/bin/sh
# Vault V0 (macOS): one page, one browser, one fill mode. Throwaway measurement driver.
#   run_page.sh <app-name> <process-name> <page.html> <field-label> <mode: set|focusset|type> [secret]
# Opens the page, probes the fields, fills <field-label> by <mode>, then prints the page's own indicators
# and the server's /r log (lengths only). Needs /tmp/vault/axprobe and serve2.py running.
APP="$1"; PROC="$2"; PAGE="$3"; FIELD="$4"; MODE="$5"; SECRET="${6:-Secret123}"
P=$(pgrep -x "$PROC" | head -1)
open -a "$APP" "http://localhost:8000/$PAGE"
sleep 3
[ -z "$P" ] && P=$(pgrep -x "$PROC" | head -1)
: > /tmp/vault/req.log
echo "== $APP pid=$P $PAGE field=$FIELD mode=$MODE"
/tmp/vault/axprobe fields "$P" --chain | grep -v "smart search\|Address and search\|AXURL=chrome\|names=\[\]" | sed 's/^/  /'
case "$MODE" in
  set) /tmp/vault/axprobe set "$P" "$FIELD" "$SECRET" | grep -v '^before' ;;
  focusset) /tmp/vault/axprobe focus "$P" "$FIELD" | tail -1; /tmp/vault/axprobe set "$P" "$FIELD" "$SECRET" | grep -v '^before' ;;
  type) /tmp/vault/axprobe type "$P" "$FIELD" "$SECRET" ;;
esac
sleep 1.2
echo "-- page indicators"; /tmp/vault/axprobe texts "$P" pw; /tmp/vault/axprobe texts "$P" state
echo "-- server log (event counts, then the last line)"
grep "/r?" /tmp/vault/req.log | sed 's/HTTP.*//;s/.*GET //' > /tmp/vault/req.cut
sed 's/.*&f=\([^&]*\)&ev=\([^&]*\)&trusted=\([01]\).*/\1 \2 trusted=\3/' /tmp/vault/req.cut | sort | uniq -c
tail -1 /tmp/vault/req.cut
