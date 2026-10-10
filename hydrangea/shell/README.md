# shell/ — hydrashell: hash, the Hydrangea agent shell

Design doc: [docs/HYDRASHELL.md](../../docs/HYDRASHELL.md). Vendored fork base:
[`third_party/brush/`](../third_party/brush/) (brush, pinned at
`brush-shell-v0.4.0`; fork patches are marked with `// hydrashell:` comments).

Status (HYDRASHELL.md): **M0–M2 complete**; M3's image + host work ships via hydrangeaOS N2/N3 —
`hydrangeaos-agent` bakes the `/bin/sh` divert and `Project.swift` pins it — with the M3
*gates* (in-image corpus parity, <3% overhead, a clean dogfood week) still pending.

- `hydrashell/` — the shell binary. More than the M0 embedding now: it loads the trusted,
  root-owned operator policy (`policy.rs`, HYDRASHELL.md §4.3 — kill switch, real-bash
  target, `require_observation`), installs the `hydrashell-observe` gate, flushes events at
  exit, and applies the compat fallback for `-c` input brush can't parse, deferring to
  brush for everything else.
- `hydrashell-observe/` — shipped: the `brush_core::gate::Gate` impl, shell-batch event model,
  data-flow taps with caps/redaction, near-live batching, and the transport chain (unix
  socket → HTTP → JSONL spool). Events reach the app's feed and land durably in the
  `hydrashell_event` table (`GRDBMetadataStore+HydrashellEvents`).
- `hydrangeaos-init/` — hydrangeaOS PID-1 supervisor for container surfaces (HYDRANGEAOS.md §5): reaps
  zombies, forwards SIGTERM/SIGINT, supervises a primary command as the container
  entrypoint (`hydrangeaos-init -- CMD …`, exiting with its status) or acts as the keepalive
  when given none, and under `HYDRANGEAOS_BRIDGE=1` also restarts the control bridge with
  backoff. Shipped as a Debian package by `os/packages/`.
- `corpus/` — transcript-replay compat harness: `replay.py` runs every command
  in `corpus.jsonl` under bash and hash in identical fresh workspaces and diffs
  exit/stdout/filesystem (stderr reported separately). Divergences are tracked
  in `corpus/DIVERGENCES.md`.

Build & test:

```sh
cargo build --release                              # binary: target/release/hydrashell
python3 corpus/replay.py --hydrashell <path>       # M0/M3 gate: >= 99% parity
```
