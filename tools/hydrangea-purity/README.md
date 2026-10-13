# Hydrangea purity gate

This checker implements the Swift-source boundary in
[`HYDRANGEA_SDK_DESIGN.md` §10.9](../../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md):
Nucleic product vocabulary may not quietly become part of the standalone Hydrangea SDK. It scans
identifiers and string-literal contents in every `*.swift` file under `hydrangea/Sources` and
`hydrangea/Plugins`, except the test-only `HydrangeaTestSupport` fixtures target, which is scanned
with `hydrangea/Tests` under `--include-tests` (plugin tests live there as `HydrangeaPlugin*Tests`).
Line comments, nested block comments, and documentation comments are excluded. Matching is
case-insensitive. When stems overlap, the longest match wins; the design's `autoship` and
`autoShip` spellings therefore form one matcher.

## Plugin root (`hydrangea/Plugins`)

Agent plugins (Claude, Codex, Grok, ACP) and their shared `HydrangeaPluginKit` live under
`hydrangea/Plugins`
([`HYDRANGEA_PLUGINS_A2_PLAN.md`](../../hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md) §3.3). That root
is scanned with the design stems **plus the brand word `nucleic`**, which is a gated stem for this
root only: a plugin must work in a host with no Nucleic process, so the MCP server name, the
interceptor environment names, install paths and user-facing denials arrive as host-supplied data and
are never spelled by a plugin. Elsewhere the word is not a stem (`HydrangeaMesh` legitimately reads
`NUCLEIC_CHANNEL`). Comments are excluded as usual, so prose may still say "Nucleic".

There is no baseline allowance under `hydrangea/Plugins`: `baseline.json` carries no row for it, so any
hit there prints as `UNCLASSIFIED` and fails `--strict-baseline` and `--mode fail`. The production
baseline is unchanged by the root (178 hits, 8 of them `UNCLASSIFIED`, as before the root was added).

The scan's own behavior is covered by a stdlib self-test:

```sh
python3 -B tools/hydrangea-purity/test_check.py
```

Run the Phase 1 warning gate from anywhere in the checkout:

```sh
python3 tools/hydrangea-purity/check.py
```

Useful variants are:

```sh
# Make an unclassified source hit fail even while the gate is warning-only.
python3 tools/hydrangea-purity/check.py --mode warn --strict-baseline

# Phase 3 enforcement: MIGRATE and UNCLASSIFIED hits fail.
python3 tools/hydrangea-purity/check.py --mode fail

# Phase 7 enforcement: DUAL-EMIT hits fail too.
python3 tools/hydrangea-purity/check.py --mode fail --dual-emit-closed

# Audit tests in addition to production sources. Test hits are intentionally not in the
# production baseline, so strict/fail mode requires a separate baseline via --baseline.
python3 tools/hydrangea-purity/check.py --include-tests --mode warn

# Emit a deterministic, all-UNCLASSIFIED review skeleton to stdout or a named file.
python3 tools/hydrangea-purity/check.py --generate-baseline
python3 tools/hydrangea-purity/check.py --generate-baseline /tmp/purity-baseline.json
```

Every hit is printed as `path:line:column`, followed by its classification, matched stem, lexical
kind, enclosing declaration (best-effort), token, and reason. The final `SUMMARY` reports files,
hits, each classification count, and stale baseline entries. Warning mode exits zero unless
`--strict-baseline` finds an unclassified current hit. Fail mode exits nonzero for `MIGRATE`,
`UNCLASSIFIED`, or stale rows, and additionally for `DUAL-EMIT` when `--dual-emit-closed` is set.
A malformed baseline exits 2.

## Baseline format

[`baseline.json`](baseline.json) is generated from the lexical scan and then reviewed item by
item. It is a versioned JSON document with the scan scope, the design's stem list, and an `entries`
array. Each row records:

- `key`: a deterministic JSON-array key containing path, enclosing declaration, token kind/value,
  matched stem, and the occurrence ordinal within that declaration;
- current `path`, `line`, `column`, `declaration`, `kind`, `token`, and `stem` review metadata;
- `classification` and a mandatory one-line `reason`; and
- `retirement`, mandatory for `DUAL-EMIT` and otherwise `null`.

The key deliberately does not depend on line number, so unrelated line movement does not create
baseline churn. A duplicate token in the same declaration still receives its own ordinal. New
source produces an `UNCLASSIFIED` hit; removed source leaves a stale row until the row is reviewed
and deleted.

## Classification rules

- `ABI-PERMANENT` is only for a frozen compatibility carrier: v1 coding storage/keys, raw
  discriminators, decode/encode arms, pinned event prefixes, and versioned Codable DTO fields that
  must remain readable and writable. It does not authorize Hydrangea to interpret the product
  meaning. These rows remain until an intentional protocol-version break retires the ABI.
- `DUAL-EMIT` is only for an active legacy read/write explicitly covered by the one-release
  schedule in §10.12: session `autoShip`, `routedLevel`, `routedPurpose`; project
  `isNucleicControlled`, `nvrsionActive`; and the Orchestra effort sentinel. Every such row cites
  §10.12 / Phase 7 in `retirement`.
- `MIGRATE` is active product semantics without an ABI obligation. This includes product verbs on
  `SyncHostBridge`, host delegates, server adapters and dispatch; app-specific transcript
  projection; and active lock/transfer policy. When uncertain, use `MIGRATE` and state the doubt in
  the reason.

The frozen-wire/active-semantics distinction applies even when both occurrences use the same
spelling. For example, the `ClientMsg` discriminator and codec stay `ABI-PERMANENT`, while a bridge
method that acts on that command is `MIGRATE`; §10.9's method-name test ultimately requires
`SyncHostBridge` and `HydrangeaHostDelegate` to expose no product verb.

## Updating or retiring rows

For a new hit, generate a fresh skeleton, locate the corresponding current row, inspect its code
and compatibility obligation, then add that row to `baseline.json` with a reviewed disposition and
reason. Do not add a path glob or copy an old classification merely because the spelling matches.
Run warning mode with `--strict-baseline` to prove there is no unclassified remainder.

When migration deletes a `MIGRATE` occurrence, delete its now-stale baseline row in the same
change. A `DUAL-EMIT` occurrence and row may be removed only by the §10.12 Phase 7 follow-up after
the supported one-release window. An `ABI-PERMANENT` row must not disappear without the deliberate
protocol-version break that also updates the frozen corpus. Finally run fail mode (and, after the
window closes, `--dual-emit-closed`) so stale rows cannot conceal an incomplete baseline update.
