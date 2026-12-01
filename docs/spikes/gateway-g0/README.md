# Gateway G0 prototype kit (certificate round trip and R2 forwarder)

Throwaway prototypes and run scripts for the prototype half of Track G wave G0, written up in
[GATEWAY_G0_RESULTS.md](../GATEWAY_G0_RESULTS.md) (section "Prototype results (certificate round trip and forwarder)").
Plan: [HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN](../../../hydrangea/docs/HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md) §2.2, §2.3, §6 G-W6, §9 R5
and R6. Nothing here is product code, and none of it was built with Swift: the protocol mechanics and the numbers are what
matter, so everything is Go 1.26 (stdlib `crypto/tls`, `golang.org/x/crypto/acme`, `github.com/flynn/noise`) plus shell and
Python. Run on 2026-11-11.

No key, certificate, capture or log is committed. Run-time material lives in `state/` (shared between the containers,
gitignored, removed by `scripts/clean.sh`) and in `/tmp` inside each container.

## Layout

| Path | What it is |
|---|---|
| `cmd/gw` | the gateway side. In-process TLS 1.3 listener (one `tls.Config`: `GetConfigForClient` answers `acme-tls/1`, `GetCertificate` serves the live certificate from an atomic pointer), ACME client with DNS-01 and TLS-ALPN-01 (`acme.go`), renewal loop with hot swap, outbound tunnel client with jittered reconnect, a small HTTP handler (`/`, `/ping`, `/bulk?n=`, `/up`, `/hold`) |
| `cmd/edge` | the forwarder (`hydrangead edge` stand-in). Public TCP listener, ClientHello limits and SNI allowlist, per-source rate limit, tunnel acceptor, splice with half close, `-tap` debug capture of relayed bytes, `SIGUSR1` drops the tunnel, `SIGUSR2` prints stats |
| `hello` | ClientHello reader: record and handshake limits, SNI extraction, ECH and ALPN detection, refusal reasons mapped to alerts |
| `tunnel` | Noise IK handshake (`noise.go`), frame layer, multiplexing and per-stream flow control (`session.go`), WAN delay emulation for tests |
| `cmd/probe` | measurement client: `hello` (certificate details, latency percentiles), `bulk` (throughput), `idle` and `active` (connection holders for memory sizing), `watch` (renewal continuity), `raw` (malformed input cases) |
| `fuzz/tlsfuzz.py` | pre-authentication mutation fuzzer for experiment 4 |
| `scripts/` | `env.sh`, `build.sh`, `lab-ca.sh` (Pebble and its DNS test server), `gw-up.sh`, `edge-up.sh`, `exp4-scan.sh`, `tap_records.py`, `clean.sh` |

## Lab

Three containers on one container network stand in for the internet, the VPS and the home network. The session's
`linux_container` tool created them from the hydrangeaOS agent image (Linux 6.12, arm64, 5 vCPU, 4 GiB, Go 1.26.5); any
three containers that can reach each other work, for example three `docker run --network g0` containers with the
worktree mounted at the same path in each.

| Role | Runs | Address used in the results |
|---|---|---|
| LAB | Pebble (ACME test CA, `:14000`), `pebble-challtestsrv` (DNS test server `:8053`, management `:8055`), the measurement client, the scanners | 192.168.64.3 |
| VPS | `edge` (public `:443`, tunnel `:7443`), `tcpdump` | 192.168.64.4 |
| GW | `gw` (direct `:443`, dials the VPS tunnel port) | 192.168.64.5 |

The worktree is mounted at the same absolute path in all three. `state/` therefore carries the public material between
them: Pebble's directory CA (so the ACME client verifies the directory over TLS), Pebble's root, and the two tunnel public keys.
Set `LAB_IP`, `VPS_IP` and `GW_IP` if your addresses differ. The test name is `gw.g0.test`.

## Reproduce

All paths are relative to this directory. `bash scripts/build.sh` builds `gw`, `edge` and `probe` into `/tmp/bin` of the
container it runs in (nothing is built into the tree). Install `tcpdump`, `nmap`, `sslscan` and `dnsutils` with apt where used.

```sh
# LAB: the test CA and DNS. Arguments: certificate validity in seconds, Retry-After seconds.
bash scripts/build.sh probe
bash scripts/lab-ca.sh 3600 1
# point the name at the gateway (direct) or at the VPS (R2):
curl -s -X POST -d '{"host":"gw.g0.test"}' http://127.0.0.1:8055/clear-a
curl -s -X POST -d '{"host":"gw.g0.test","addresses":["192.168.64.5"]}' http://127.0.0.1:8055/add-a   # or the VPS address

# Experiment 1a, DNS-01 (GW): issue once and exit; prints every ACME round trip with its time
bash scripts/build.sh gw
/tmp/bin/gw -state /tmp/gw-dns01 -directory https://192.168.64.3:14000/dir -ca-bundle state/dir-ca.pem \
  -challenge dns01 -challtest http://192.168.64.3:8055 -listen :443 -exit-after-issue

# Experiment 1b, TLS-ALPN-01 (GW): the same listener answers the challenge
/tmp/bin/gw -state /tmp/gw-alpn -directory https://192.168.64.3:14000/dir -ca-bundle state/dir-ca.pem \
  -challenge alpn01 -listen :443 -exit-after-issue

# Experiment 1c, renewal while serving (LAB first: lab-ca.sh 90 1, so a certificate lives 89 s and renews at 59 s)
bash scripts/gw-up.sh alpn01                                  # GW, direct; add TUNNEL=1 for R2
/tmp/bin/probe watch -addr 192.168.64.5:443 -ca state/acme-root.pem -secs 110 -rate 10     # LAB
# failure: while it runs, repoint the name at an address nobody listens on (clear-a, add-a 192.168.64.99), later restore it

# Experiment 2, the forwarder (VPS, then GW with TUNNEL=1, then LAB against the VPS address)
bash scripts/build.sh edge ; bash scripts/gw-up.sh alpn01      # GW first: it writes state/gw.pub
bash scripts/edge-up.sh -v                                     # VPS: authorises state/gw.pub, forwards gw.g0.test only
TUNNEL=1 bash scripts/gw-up.sh alpn01                          # GW: dials the VPS, reconnects with backoff
/tmp/bin/probe hello -addr 192.168.64.4:443 -ca state/acme-root.pem -n 300 -req 2000
/tmp/bin/probe raw   -addr 192.168.64.4:443 -ca state/acme-root.pem -slow                  # every refusal case
kill -USR1 $(pgrep -x edge)                                    # VPS: drop the tunnel mid-stream
kill -STOP $(pgrep -x gw); sleep 25; kill -CONT $(pgrep -x gw) # GW: silent blackhole, keepalive timeout
# ciphertext check (VPS): edge-up.sh -tap /tmp/tap, tcpdump -w, then
python3 -I scripts/tap_records.py G0-PLAINTEXT-MARKER-4f1c9e /tmp/tap/*

# Experiment 3, numbers (LAB). Raise the forwarder's limits first: edge-up.sh -rate 1000000 -burst 1000000 -per-ip 1000000 -max-pending 100000
/tmp/bin/probe hello -addr 192.168.64.5:443 -ca state/acme-root.pem -n 300 -req 2000       # direct
/tmp/bin/probe bulk  -addr 192.168.64.4:443 -ca state/acme-root.pem -bytes $((1<<30)) -c 1 # forwarded
ulimit -n 65536; /tmp/bin/probe idle -addr 192.168.64.4:443 -ca state/acme-root.pem -n 5000 -hold 40s
# WAN delay: both ends with -wan-delay 25ms (one way, so 50 ms round trip) and -window 262144 / 1048576

# Experiment 4, smoke check (LAB): scanners, tlsfuzzer and the fuzzer, direct and through the forwarder
bash scripts/exp4-scan.sh direct=192.168.64.5 forwarder=192.168.64.4
```

`gw` takes `-serve-without-sni` for the direct tlsfuzzer run only (tlsfuzzer cannot send an SNI). `probe` flags are
listed by `probe <command> -h`.

## Running the same prototype against a public CA's staging endpoint

Needs the owner's domain and DNS token, so it was not run. Two small changes cover both challenge types.

1. TLS-ALPN-01 needs no code change. On a host that receives public 443 (R1), or with the name pointing at the VPS (R2):
   ```sh
   /tmp/bin/gw -name <the real name> -state <dir> -directory https://acme-staging-v02.api.letsencrypt.org/directory \
     -challenge alpn01 -listen :443 -exit-after-issue
   ```
   Leave `-ca-bundle` unset so the system roots verify the directory. Check the result with
   `openssl s_client -connect <name>:443 -servername <name>` and note that the staging root is not in system trust stores.
   Rate limits apply per registered domain, so use the staging directory until two consecutive runs are clean.
2. DNS-01 needs the TXT write to go to the real DNS provider. In `cmd/gw/acme.go`, `issuer.dnsSet` posts to the test
   server's `/set-txt` and `/clear-txt`; replace the body of that one function with the provider's record create and
   delete call (for Cloudflare, `POST` and `DELETE` on `/zones/<zone>/dns_records` with a token scoped to that zone's DNS
   edit), and add a propagation wait of the provider's documented length before `Accept` (the local test server answers
   in 0 ms, public DNS does not). Then run the command above with `-challenge dns01`.

Both runs print the same per-request table, so the round trip counts and timings can be compared with the local numbers.
Staging does not reproduce production rate limits or its multi-perspective validation time; the first production issuance
must be a deliberate, supervised step.
