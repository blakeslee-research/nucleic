# NAT-traversal simulation (Hydrangea direct, SYNC_PROTOCOL §3.3)

Drives the **real** STUN + hole-punch core (`hydrangea/Sources/HydrangeaProtocol/Sync/Direct`, via
the `nucleic-punch-harness` executable) across Linux network namespaces joined by NAT gateways —
so results are evidence about the shipping punch logic, not a mock.

## Running

Needs root (netns + nftables), `iproute2`, `nftables`, and a built harness. Run inside a
privileged Linux container or VM:

```sh
swift build --product nucleic-punch-harness
sudo scripts/nat-sim/run.sh cone        # both NATs port-preserving  → punch should succeed
sudo scripts/nat-sim/run.sh symmetric   # both NATs random-port      → detect symmetric, give up
```

Topology: `peerA ── natA ── inet(STUN) ── natB ── peerB`, private home subnets deliberately
**not** cross-routed so the only path between peers is through their public reflexive
addresses (a genuine punch).

### Two hosts behind one home NAT (`two-hosts.sh`)

The home-cluster case from `hydrangea/docs/HYDRANGEA_BRIDGED_DIRECT_PLAN.md` §2: one client
punching two hosts that share a port-preserving home NAT, both at once.

```sh
sudo scripts/nat-sim/two-hosts.sh cellular   # client behind a random-port (carrier-grade) NAT
sudo scripts/nat-sim/two-hosts.sh cone       # client behind a port-preserving NAT
```

`cellular` expects the client to classify symmetric and **both hosts to behave the same** (with
Linux conntrack's address-and-port filtering, both punches fail). `cone` expects both punches to
succeed. A field report of "one home Mac went direct, the others did not" is therefore not
explained by the NATs alone; read the per-attempt `mesh-direct` log lines (D1) on each Mac.

## What it validates

- **STUN discovery + NAT classification** against real NATs: `cone` mode is detected as
  `cone` (same mapped port from both STUN servers), `symmetric` mode as `symmetric`
  (differing ports). This is the signal the punch *policy* keys off
  (`punchWorthAttempting`), and it passes.
- **Candidate gathering**: each peer produces its reflexive + local candidates with the
  correct ports (cone preserves the port; the reflexive port equals the local port).

## Punch-through caveat

The reflexive punch-through leg in the netns sandbox depends on the host's
`nf_conntrack` module behaving as an endpoint-independent-mapping / address-restricted-
filtering NAT — which not every CI kernel/container exposes identically. The punch *logic*
itself is proven directly and deterministically elsewhere and does not depend on this
harness:

- `PunchEngineTests` — the state machine, incl. lossy convergence, over injected I/O.
- `PunchEngineTests.liveLoopbackPunchValidatesBothSides` — two real UDP sockets, real
  round-trip validation.
- `DirectPathLoopbackTests` (macOS) — the full punch → QUIC port-handoff → framed transfer.

Treat this harness as the STUN/classification check and a manual punch-through probe on a
kernel you control; the automated punch-correctness guarantee lives in the unit + loopback
tests above.
