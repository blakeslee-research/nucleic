# nucleic-runner container image

The Antimatter runner's host-of-record container (design:
[docs/ANTIMATTER_RUNNER.md](../../docs/ANTIMATTER_RUNNER.md) §2, §9). Extends the
[`nucleic-sandbox`](../nucleic-sandbox) image with the `nucleicd` daemon, so a single container
is both the sync host of record and the agent sandbox — the CLOUD_RUNTIME `RunSpec.container =
nil` model, where the container *is* the sandbox.

## Build gate

The `nucleicd` **Linux** binary does not exist yet — it is the CLOUD_RUNTIME Phase-2 port
(swift-crypto Noise interop, GRDB-on-Linux, NIO approval server, file secret store). Until then:

- **Self-host on a Mac:** you don't need this image at all — `swift run nucleicd` runs the
  daemon natively (v0), joining the mesh as a `PeerKind.cloud` host.
- **Container build (when the port lands):**
  ```sh
  swift build -c release --product nucleicd      # on a Linux Swift toolchain
  cp .build/release/nucleicd containers/nucleic-runner/
  docker build -t nucleic-runner containers/nucleic-runner
  ```

The `containers` block in [`cloud/nucleic-runner/wrangler.jsonc`](../../cloud/nucleic-runner/wrangler.jsonc)
stays commented until this image builds; the rest of the runner stack (Worker + pool DO) deploys
and is tested without it.

## Runtime contract

The pool (`RunnerPool` DO → `RunnerContainer` DO) injects at start:
`NUCLEIC_RUNNER_{POOL_ID,INSTANCE_ID,EPOCH,INSTANCE_TOKEN,CONTROL_URL}` and optional
`NUCLEIC_RELAY_URL`. `nucleicd` enrolls with the relay, listens relay-only, heartbeats the pool
with its fencing epoch, and serves a one-shot pairing payload on loopback `:9200` for the
provisioning proxy.
