# HydrangeaHostSafety

The host-safety leaf of the Hydrangea package: the spawn and host-git safety code that the package's
own runners and the embedding host share, written once. Decision H3-D274 in
[`HYDRANGEA_HOST_GIT_HARDENING_PLAN.md`](../../docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md) created it;
the rounds that fill it are listed there (U0 to U8, SB1 to SB5).

Today it holds one piece: `SpawnSignalMask` (Linux only), which gives a spawned child an empty signal
mask. It was `package` in `HydrangeaProtocol`, with a second copy in the embedding host.

## Not SDK surface

This module is **not part of the Hydrangea SDK**. It has a library product only so that the embedding
host's package can name it, and the SDK documentation does not list it.

- It depends on nothing of Hydrangea: Foundation, the C library, `Synchronization`, and swift-crypto's
  `Crypto` where CryptoKit is absent, at most. `HydrangeaProtocol` does not depend on it, so a client
  that links only the wire protocol (the iPhone app) never builds it.
- Its default access is `package` (or internal). **Nothing in it is plain `public`, and nothing in it is
  `open`.**
- The only declarations visible outside the package are `@_spi(HostSafety) public` declarations listed
  in [`SPI-APPROVED.txt`](SPI-APPROVED.txt), the owner's approved list. A declaration is added to that
  file only after the owner approves it; a later round's members are approved with that round's
  member list.
- A client reaches them with `@_spi(HostSafety) import HydrangeaHostSafety` (the package's own targets
  too: `package` access does not open SPI). `@testable import` alone does not open SPI either.

**The `HostSafety` SPI carries no compatibility promise.** It exists for one embedding host and changes
whenever that host and this package change together. SPI is a convention, not a lock: anyone who
writes the `@_spi` import can call it, and tools that compare API across releases
(`swift-api-digester`, `swift package diagnose-api-breaking-changes`) do list SPI declarations. Such a
tool, if one is ever run on this package, must filter out the `HostSafety` group; a change to it is
never an SDK break.

## The checks that hold it

- `python3 tools/hydrangea-purity/check.py --surface`: every `public` here carries its own
  `@_spi(HostSafety)`; every `@_spi(HostSafety)` declaration (here or elsewhere in
  `hydrangea/Sources`) matches an entry of `SPI-APPROVED.txt`; no `open`, `public extension`,
  `@usableFromInline`, `@inlinable` or `@_exported import` here; and the rest of `hydrangea/Sources`
  gains no new plain `public` declaration against `tools/hydrangea-purity/surface-baseline.json`.
  With `--symbol-graph DIR` it also checks the compiler's symbol graph of this module.
- `python3 tools/hydrangea-purity/check.py`: the module and its tests are brand-gated like the
  `HydrangeaWorkspace*` targets, so the embedding host's names, paths and texts arrive as values.
