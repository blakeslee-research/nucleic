# Hydrangea convergence gate

This tool enforces the parallel-period drift policy in
[`hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §8.2](../../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md):

> **`hydrangea/` is authoritative for moved code, immediately.**
>
> **Normalized full-tree diff is the convergence gate.**

`check.py` compares every explicitly mapped shared source and test file with its live monorepo
copy. It applies each root's §2.1 inverse target-renames only to Swift import declarations and
module-qualified references; comments, strings, type names, wire discriminators, storage paths,
and other literals are never normalized. In particular, `HydrangeaMesh` → `NucleicCore` is
enabled only for the mesh and Node roots. The Node roots also normalize their package-local
`HydrangeaProtocol`, `HydrangeaTailnet`, `HydrangeaCore`, and `HydrangeaContinuity` module
references to the corresponding monorepo modules. It is never a global rewrite, so a
`NucleicCore` reference in another shared tree cannot be hidden. Missing files, content
differences, and new files under a covered tree that are not in the allowlist are all drift.
The transfer roots separately normalize `HydrangeaProtocol`, `HydrangeaCore`, and
`HydrangeaTransfer`; exact import pins remove only package imports that collapse into the
monorepo's single `NucleicCore` module.

`ProtocolABIFixtureTests.swift` has two unavoidable, exact structural differences: its comment
names its renamed test target, and its source-lookup string points into the renamed protocol
directory. The manifest byte-pins both expected line pairs. They are masked only when each side
matches its expected line exactly; every other byte in the file is compared normally. This is not
a general path-literal normalization rule.

Node, transfer, mesh, and protocol files have exact import-block/path masks for package module
boundaries that disappear or merge in the monorepo. The transfer pins cover the Mesh channel
consumer, node-hosting edges, repository's `HydrangeaCore` dependency, and all four portable test
imports.
These are byte-pinned rather than broad rewrites. In particular, this avoids rewriting the
`HydrangeaNode` type when its same-named package module becomes `NucleicCore`. Together with the
mesh-test and ABI masks, the inventory is 81 pinned differences across 78 files.

Run it from anywhere in the checkout:

```sh
python3 tools/hydrangea-convergence/check.py
```

A converged tree exits zero after checking 356 mapped files plus 11 documented exclusions (367
total); the checker's summary is authoritative. The last reconciliation (F2, SDK Phase 8
cutover prep) ported the monorepo's newer `HydrangeaService` restore fix and cloudflared/purpose
test coverage into the SDK, added `JSONValueDecoder`, `HydrangeaChunkerTests` and
`HydrangeaExpectations` (core and node test copies) as twins, and named `CredentialLineage.swift`
as an app-side monorepo ignore of the mesh source root. Drift exits nonzero and includes a normalized
unified diff for every affected file.

## Manifest

The manifest is deliberately embedded near the top of `check.py`; it is not inferred from the
two trees at runtime. Its current shared mappings are:

| Hydrangea | Monorepo | Files |
| --- | --- | ---: |
| `Sources/HydrangeaProtocol` | `Sources/NucleicProtocol` | 71 |
| `Sources/HydrangeaTailnet` | `Sources/NucleicTailnet` | 4 |
| `Tests/HydrangeaProtocolTests` | `Tests/NucleicProtocolTests` | 35 |
| `Sources/HydrangeaCore` | `Sources/NucleicCore/Hydrangea` | 20 |
| Relocated Hydrangea Core helpers, codecs, and tests | Their named `Sources/NucleicCore`, `Sources/NucleicCore/Git`, `Sources/NucleicCore/Windows`, and `Tests/NucleicCoreTests` origins | 10 |
| `Tests/HydrangeaCoreTests` | `Tests/NucleicHydrangeaTests` | 24 |
| `Sources/HydrangeaContinuity` | `Sources/NucleicCore/Cast` | 10 |
| `Tests/HydrangeaContinuityTests` | `Tests/NucleicCoreTests` | 7 |
| `Sources/HydrangeaMesh` | `Sources/NucleicCore/Sync` | 24 |
| Relocated Hydrangea Mesh helpers and source | Their named `Sources/NucleicCore` and `Sources/NucleicCore/Windows` origins | 7 |
| `Tests/HydrangeaMeshTests` | Explicitly scoped and relocated tests from monorepo test targets | 19 |
| `Sources/HydrangeaTransfer` | `Sources/NucleicCore/Transfer` | 12 |
| `Tests/HydrangeaTransferTests` | 4 explicitly scoped files from `Tests/NucleicCoreTests` | 4 |
| `Sources/HydrangeaMirror` | `Sources/NucleicCore/Mirror` | 2 |
| `Tests/HydrangeaMirrorTests` | `Tests/NucleicCoreTests` | 1 |
| `Sources/HydrangeaNode` | `Sources/NucleicCore/Node` | 37 |
| `Tests/HydrangeaNodeTests` | `Tests/NucleicHydrangeaTests/Node` | 33 |
| `Sources/HydrangeaRemoteProjection` | The 5 SPM-target sources of `ios/NucleicRemote/NucleicRemote/Views/Transcript` | 5 |
| `Tests/HydrangeaRemoteProjectionTests` | `Tests/NucleicRemoteProjectionTests` | 3 |
| **Total** |  | **328 (currently; checker summary authoritative)** |

The projection source root is the only mapping whose monorepo side is an app-UI directory rather
than a target root: that folder is the iOS app's transcript view directory, and only five of its
files form the `NucleicRemoteProjection` SPM target. The other ten are SwiftUI cards, named as
monorepo-side ignores; that list must stay identical to the `exclude:` list on the root
`Package.swift` projection target, so a new sibling card fails this gate until it is classified.

The protocol source root has two monorepo-side ignores: `PullRequestHandoff.swift` and
`PullRequestReview.swift`, with their two suites ignored in the protocol test root. These are
app-domain pull-request types that sit in `NucleicProtocol` only because the iOS remote links that
module — the same reason `ExitPlanMode` and `PlanReview` do — and none of it is mesh code, so it
does not move to Hydrangea. Naming them keeps any *other* new file in either directory failing the
gate.

The mesh source root has 31 mapped files: 24 files with the common `Sync` root and seven relocated
verbatim Support helpers. Its four monorepo-side ignores are the Phase 1 files that deliberately
did not move: `RemoteIntelligence.swift`, `CredentialProvider.swift`,
`RunnerCredentialVault.swift`, and `RunnerPoolClient.swift`. Its three Hydrangea-side exclusions
are the hand-written or extracted Support shims: `LinuxSecretStore.swift`, `NucleicPaths.swift`,
`NucleicProtocolNamespace.swift`, and `SyncHostBridgeTypes.swift`.
Every file under `Sources/HydrangeaMesh` is therefore mapped or excluded.

The mesh test root maps 19 files. `Tests/NucleicCoreTests` currently has 147
other files, but that broad app-test directory is deliberately outside this mapping rather than
being copied into a brittle 147-name ignore list; the Hydrangea side is still scanned for any
unmapped addition. Two tests split one monorepo `@testable import NucleicCore` into imports of both
`HydrangeaMesh` and `HydrangeaCore`; those exact two-line/one-line pairs are byte-pinned.

The transfer source root maps the twelve engine/DTO/port files. `TransferGit.swift` remains a
monorepo-side ignore because non-transfer callers still require its original, while the standalone
`TransferGitProbe` shim remains in `HydrangeaCore`. The transfer test root maps the four portable
loopback, claim-race, DTO-coding, and real-git repository suites and scans the Hydrangea side for
unmapped additions.

The Node source root maps all thirty-seven implementation and contract files, including six client
implementation files, the durability data-source contract, two files under `Durability/`, and
three files under `Server/`. Its sole package-side exclusion is `Support/LegacyNodePaths.swift`, a
documented compatibility shim. The Node test root maps thirty Swift files and two persistence
fixtures, including the client,
outbound-pairing, correlation, and replication-producer race gates, and scans both sides
exhaustively. The
broader `HydrangeaCoreTests` ↔ `NucleicHydrangeaTests` mapping excludes only the nested `Node/`
subtree from its monorepo scan because that subtree is owned by this narrower mapping; every other
file beneath the broader root retains its previous coverage.

Across the older roots, seven Hydrangea paths/scopes remain deliberately excluded: the three
extraction reimplementations (`GitRunner.swift`, `ConflictDetector.swift`, and the
`TransferGitProbe` implementation in `TransferGit.swift`), the `WireSessionSummary.swift` alias
shim, `Package.swift`, `README.md`, and `docs/**`. Five existing monorepo-only
`NucleicCore/Cast` files are also named as scope ignores because they have not moved; naming them
makes any *new* unmapped file in that directory fail the gate. The ABI fixture corpus is outside
this source/test comparison and remains protected by its independent fixture tests, as §8.2
specifies. The summary's 11 documented exclusions are the seven older scopes, the three mesh
Support shims, and the Node compatibility shim.

When a later phase moves more code, add every new relative path to the appropriate explicit file
tuple (or add a new `TreeMapping`), add relocated files to `EXPLICIT_FILE_MAPPINGS`, remove any
now-moved path from the relevant ignored list, and update the counts in
`EXPECTED_GROUP_COUNTS` and this table. If a new module is renamed, add it only to the affected
root's `module_renames`; never add a global, type, or literal substitution.

This command should be wired into CI as the convergence gate once the monorepo has a general-CI
workflow. None of the current `.gitea/workflows` files is that home.
