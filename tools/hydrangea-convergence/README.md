# Hydrangea convergence gate

This tool enforces the parallel-period drift policy in
[`hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §8.2](../../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md):

> **`hydrangea/` is authoritative for moved code, immediately.**
>
> **Normalized full-tree diff is the convergence gate.**

`check.py` compares every explicitly mapped shared source and test file with its live monorepo
copy. It applies §2.1's inverse target rename only to Swift import declarations and
module-qualified references; comments, strings, type names, wire discriminators, storage paths,
and other literals are never normalized. Missing files, content differences, and new files under
a covered tree that are not in the allowlist are all drift.

`ProtocolABIFixtureTests.swift` has two unavoidable, exact structural differences: its comment
names its renamed test target, and its source-lookup string points into the renamed protocol
directory. The manifest byte-pins both expected line pairs. They are masked only when each side
matches its expected line exactly; every other byte in the file is compared normally. This is not
a general path-literal normalization rule.

Run it from anywhere in the checkout:

```sh
python3 tools/hydrangea-convergence/check.py
```

A converged tree exits zero after printing a `PASS` line for each of the 135 mapped files and a
summary. Drift exits nonzero and includes a normalized unified diff for every affected file.

## Manifest

The manifest is deliberately embedded near the top of `check.py`; it is not inferred from the
two trees at runtime. Its current shared mappings are:

| Hydrangea | Monorepo | Files |
| --- | --- | ---: |
| `Sources/HydrangeaProtocol` | `Sources/NucleicProtocol` | 69 |
| `Sources/HydrangeaTailnet` | `Sources/NucleicTailnet` | 4 |
| `Tests/HydrangeaProtocolTests` | `Tests/NucleicProtocolTests` | 32 |
| `Sources/HydrangeaCore` | `Sources/NucleicCore/Hydrangea` | 14 |
| `Sources/HydrangeaCore/Support/{SecretFile,PortableLogging,WindowsFileIO,FilePermissions}.swift` | Their named `Sources/NucleicCore` and `Sources/NucleicCore/Windows` origins | 4 |
| `Tests/HydrangeaCoreTests` | `Tests/NucleicHydrangeaTests` | 10 |
| `Sources/HydrangeaContinuity/{MeshDispatchQueue,HydrangeaSessionMirror}.swift` | Their `Sources/NucleicCore/Cast` origins | 2 |
| **Total** |  | **135** |

Seven Hydrangea paths/scopes are deliberately excluded: the three extraction reimplementations
(`GitRunner.swift`, `ConflictDetector.swift`, and the `TransferGitProbe` implementation in
`TransferGit.swift`), the `WireSessionSummary.swift` alias shim, `Package.swift`, `README.md`, and
`docs/**`. Five existing monorepo-only `NucleicCore/Cast` files are also named as scope ignores
because they have not moved; naming them makes any *new* unmapped file in that directory fail the
gate. The ABI fixture corpus is outside this source/test comparison and remains protected by its
independent fixture tests, as §8.2 specifies.

When a later phase moves more code, add every new relative path to the appropriate explicit file
tuple (or add a new `TreeMapping`), add relocated files to `EXPLICIT_FILE_MAPPINGS`, remove any
now-moved path from the relevant ignored list, and update the counts in
`EXPECTED_GROUP_COUNTS` and this table. If a new module is renamed, extend
`INVERSE_MODULE_RENAMES`; never add type or literal substitutions.

This command should be wired into CI as the convergence gate once the monorepo has a general-CI
workflow. None of the current `.gitea/workflows` files is that home.
