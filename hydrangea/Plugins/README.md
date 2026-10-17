# hydrangea/Plugins

Agent plugins and the code they share (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md).

| Directory | Target | State |
|---|---|---|
| `HydrangeaPluginKit` | `HydrangeaPluginKit` | landed (P0); primitives arrive in P1 |
| `HydrangeaPluginClaude` | `HydrangeaPluginClaude` | lands with P9d |
| `HydrangeaPluginCodex` | `HydrangeaPluginCodex` | lands with P9a |
| `HydrangeaPluginGrok` | `HydrangeaPluginGrok` | lands with P9b |
| `HydrangeaPluginACP` | `HydrangeaPluginACP` | lands with P9c; serves the five ACP `BackendID`s |

Each is an ordinary `.target(name:path:)` with an explicit `path: "Plugins/<name>"`. The monorepo's
root `Plugins/` folder holds a SwiftPM build-tool plugin, so SwiftPM's default path for a `.plugin`
target never applies here and these must never be declared `.plugin`.

A per-backend target is declared only when its first source file lands, because SwiftPM rejects a
target with no sources and git does not track empty directories.

Plugins depend on `HydrangeaPluginKit`, `HydrangeaRuntime` and `HydrangeaProtocol`, and on nothing
else. `python3 tools/hydrangea-purity/check.py` scans this directory with the product-vocabulary
stems plus the brand word `nucleic`; there is no baseline allowance under `hydrangea/Plugins`.
