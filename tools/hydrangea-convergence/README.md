# Hydrangea convergence gate

Until the SDK Phase 8 cutover this tool enforced the parallel-period drift policy in
[`hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §8.2](../../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md) over
every monorepo copy of moved code. The cutover
([`HYDRANGEA_CUTOVER_RUNBOOK.md`](../../hydrangea/docs/HYDRANGEA_CUTOVER_RUNBOOK.md)) deleted those
copies — the root package now consumes the SDK as a SwiftPM path dependency on `hydrangea/`, so
there is nothing left to fork for the protocol, Tailnet, mesh, core, continuity, transfer, mirror,
node and projection-store code. What the checker guards now is the short list of pairs that are
still twinned, each until the phase that retires it.

Run it from anywhere in the checkout (it is also a prerequisite of `make test` and
`make test-compile`, as `make check-convergence`):

```sh
python3 tools/hydrangea-convergence/check.py
```

A converged tree exits zero; the checker's `SUMMARY` line is authoritative. Drift exits nonzero
and names every affected file (with a unified diff for the source pairs).

## Surviving pairs

| Group | Hydrangea | Monorepo | Compared as | Why it is still twinned | Expires |
| --- | --- | --- | --- | --- | --- |
| `projection sources` (5 files) | `hydrangea/Sources/HydrangeaRemoteProjection` | the five SPM-target sources of `ios/NucleicRemote/NucleicRemote/Views/Transcript` | Swift, with the `HydrangeaRemoteProjection` → `NucleicRemoteProjection` module rename applied to import declarations and module-qualified references only | The iOS app compiles these sources directly; the root `NucleicRemoteProjection` target builds the same files for host tests | Phase 12 (iOS phone profile) |
| `projection tests` (3 files) | `hydrangea/Tests/HydrangeaRemoteProjectionTests` | `Tests/NucleicRemoteProjectionTests` | as above | Same reason | Phase 12 |
| `abi fixtures` (whole tree) | `hydrangea/fixtures/protocol-abi` | `fixtures/protocol-abi` | raw bytes, every file under both roots, no normalizer; a file on only one side is drift | The SDK corpus is canonical. `NucleicProtocolCTests` and the Windows C# suites find the root copy by its repo-root path | Phase 13 (Windows / `HydrangeaProtocolC`) |

The projection source root is the only mapping whose monorepo side is an app-UI directory rather
than a target root: only five of its files form the `NucleicRemoteProjection` target. The other
ten are SwiftUI cards, named as monorepo-side ignores; that list must stay identical to the
`exclude:` list on the root `Package.swift` projection target, so a new sibling card fails this gate
until it is classified. Both projection trees are also scanned for unmapped additions.

Normalization never touches comments, strings, type names, wire discriminators, storage paths or
other literals, and it is never a global rewrite. Both sides import `HydrangeaProtocol` since the
cutover, so the projection module is the only rename left.

The optional app-retained helper twins the runbook allowed (§6.2) are not checked: the app copies
of `KeychainOwnedAccess`, `LinuxSecretStore`, `FilePermissions` and `WindowsFileIO` now import the
SDK modules their SDK twins live inside, so the pairs can no longer match modulo a module rename.
`hydrangea/Package.swift`, `hydrangea/README.md` and `hydrangea/docs/**` remain the documented
exclusions.

## Changing the manifest

The manifest is embedded at the top of `check.py`; it is not inferred from the two trees at
runtime. When a phase retires a pair, delete its `TreeMapping` and its `EXPECTED_GROUP_COUNTS`
entry and update the table above. Never add a pair back for code the cutover moved: `hydrangea/`
is the only copy, and a fix lands there once.
