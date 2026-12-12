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
are never spelled by a plugin. Elsewhere the word is a stem only in the targets listed below.
Comments are excluded as usual, so prose may still say "Nucleic".

There is no baseline allowance under `hydrangea/Plugins`: `baseline.json` carries no row for it, so any
hit there prints as `UNCLASSIFIED` and fails `--strict-baseline` and `--mode fail`. The production
baseline is unchanged by the root (178 hits, 8 of them `UNCLASSIFIED`, as before the root was added).

The shared host-safety leaf (`HydrangeaHostSafety`, decision H3-D274 of
[`HYDRANGEA_HOST_GIT_HARDENING_PLAN.md`](../../hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md)) and
its test target `HydrangeaHostSafetyTests` are brand-gated the same way, by exact directory name.

The brand word is gated as well (OPT-0.11, owner decision X-5) in every target whose directory name
starts with `HydrangeaVault` (`HydrangeaVault`, `HydrangeaVaultTools`, `HydrangeaVaultExecutorConformance`
and their `*Tests`, and any later `HydrangeaVault*` slice from its first file) and, by exact name, in
`HydrangeaMesh` and `HydrangeaMeshTests` (a sibling such as `HydrangeaMeshExtra` is not gated). Unlike the
plugin root these targets do carry baseline rows: the 70 hits of the brand word they contained when the
gate was added (UserDefaults and keychain keys, environment variable names, the Bonjour service type,
the release-channel flags, log labels, the default relay URL, `NucleicPaths`) are rows of
`baseline.json` classified `ABI-PERMANENT` (32, names that a peer, the operating system or stored data
depend on) or `MIGRATE` (38, product branding that should become host-supplied data, including the
file-private `nucleic_SecKeychain*` wrappers, the keychain entitlement-probe label and an unused default
parameter in `KeychainOwnedAccess.swift`), each with its reason. With the older rows the whole baseline
holds 162 `ABI-PERMANENT`, 84 `MIGRATE` and 2 `DUAL-EMIT` rows. A new hit prints as
`UNCLASSIFIED` and fails `--strict-baseline`, `--mode fail` and the portability check below. The
workspace targets (`HydrangeaWorkspace*`) and the host-safety leaf keep no rows.

## The local portability check (`scripts/check-portability.sh`)

`make check-portability` (or `scripts/check-portability.sh`) is the one command that runs, on a
person's own machine, the builds and checks that nobody remembers to run (owner decision X-5; there is no
CI workflow). Each step has its own time limit and prints one `PASS`, `FAIL` or `SKIPPED` line; the exit
status is 1 when a step FAILS and also when NO step passed (every step `SKIPPED`: a check that checked
nothing is not a pass; the `SKIPPED` lines stay in the summary) and 2 for a usage error. `--list`
describes the steps, `--only a,b` and `--skip a,b` pick a subset
(`make check-portability ARGS="--only purity,surface"`; an unknown, empty or all-excluding selection is
an error), `--keep` keeps the scratch folder, `--install-sdk` (or `PORTABILITY_INSTALL_SDK=1`) allows the
first-time download of the `musl` step. Steps: `musl` (the static `nucleicd`, Linux with Swift 6.3.3,
`curl unzip clang ar tar` only), `ios` (the unsigned `xcodebuild` compile of
`ios/NucleicRemote`, macOS with Xcode only), `purity`, `surface`, `convergence` and `parity`
(`scripts/check-resolved-parity.py`, report only: it lists the pins that differ between the root and the
hydrangea `Package.resolved`; `make check-resolved-parity ARGS=--strict` makes drift an error).

The `purity` step runs this tool in its default (warn) mode, which is green on HEAD, and compares the
result with the committed baseline: it FAILS on a NEW hit (an `UNCLASSIFIED` hit that is not one of the
8 known ones that predate the baseline; they are listed one by one, with a reason each, in the function
`known_unclassified` of the script, and compared as a set of path, stem, kind, declaration and token, not
as a count, so a new hit that replaces a fixed old one is seen), on a summary line it cannot read, and on
a stale baseline row; a listed hit that no longer occurs prints a note to remove it from the list. It does not run `--mode fail`, which is red on HEAD because of the existing debt (the
`MIGRATE` rows and those 8 unclassified hits). A step whose tool is missing is `SKIPPED` with the reason
(no Linux, no Xcode, `python3` missing or blocked). Build steps work on a copy of the working tree in a
scratch folder (`$TMPDIR` or `PORTABILITY_SCRATCH`) that is removed afterwards; logs stay in one folder
that is printed. The one thing that outlives a run is the `musl` step's Static Linux SDK (and the static
SQLite built into its sysroot) in `~/.swiftpm/swift-sdks`, where SwiftPM always installs it; it is reused
by the next run. Nothing is downloaded or installed unless asked: without the SDK and without
`--install-sdk` the `musl` step is `SKIPPED` and says what it would download (about 300 MB from
download.swift.org and about 3 MB from sqlite.org) and where it would put it. No step touches the app's
data.

## Surface mode (`--surface`)

A second, independent gate on the public surface of `hydrangea/Sources` (H3-D274, H3-D282):

```sh
python3 tools/hydrangea-purity/check.py --surface
# Also check the compiler's view of the module (symbol graphs made with -include-spi-symbols):
python3 tools/hydrangea-purity/check.py --surface --symbol-graph <dir with HydrangeaHostSafety.symbols.json>
# Regenerate the frozen surface (review the diff; it must not grow without the owner's approval):
python3 tools/hydrangea-purity/check.py --surface --generate-baseline tools/hydrangea-purity/surface-baseline.json
```

It fails when:

1. a declaration in `HydrangeaHostSafety` carries `public` without its own `@_spi(HostSafety)` (a
   member of an SPI type needs its own attribute too), or the module contains `open`, a `public`
   extension, `@usableFromInline`, `@inlinable`, `@_alwaysEmitIntoClient` or `@_exported import`;
2. a declaration anywhere in `hydrangea/Sources` carries `@_spi(HostSafety)` and matches no entry of
   `hydrangea/Sources/HydrangeaHostSafety/SPI-APPROVED.txt`, or carries `@_spi` with another group
   name (an `@_spi(G) import` of another package is a consumer import and is not checked). An entry
   matches by kind, qualified name and argument labels (`func SpawnSignalMask.applyEmptyMask(to:)`);
   where the approved text spells exactly one full signature, the normalized signature (parameter
   names dropped, spacing canonical) must be equal too. Several entries may hold one key (a declaration
   spelled once per platform branch, as B14 and B14w): the declaration passes when any of them spells an
   equal signature (or none), and the failure names every candidate. A key may start with `<Target>:` glued to the
   kind (`HydrangeaCore:property GitRunner.hostPolicy`); without it the target is
   `HydrangeaHostSafety`. The target must be a folder under `hydrangea/Sources`, and the keys of one
   entry may name only one target. The cases of an enum and the requirements of a protocol that
   carries `@_spi(HostSafety)`, in any target, have no attribute of their own and each needs its own
   key under its type (`case HostGitConfinementClass.local`, `func HostGitHostPolicy.record(_:)`);
   the approved text of the entry holding that key must also name the member. A type whose approved
   text does not name its members therefore approves none of them: they wait for a key, written
   when the owner approves the member list. An approved entry that no code declares yet is fine;
3. outside the module, a key of [`surface-baseline.json`](surface-baseline.json) grows: a new public
   or open declaration (explicit, or implicit as a member of a `public extension` or a public
   protocol, or a case of a public enum), a new overload of an existing name, a `public` member of a
   non-public type (counted by its token, conservatively), a new `@usableFromInline`/`@inlinable`
   declaration or a new `@_exported import`. Keys are per target, `<kind> <Qualified.name>(labels:)`,
   with a count, so line movement causes no churn; a shrinking count prints a `NOTE` only;
4. a `public` or `open` member (spelled, or implied by a `public extension`) sits in an `extension`
   of an `@_spi(HostSafety)` type, in any target: the extended type is resolved by its qualified
   name against the SPI types of every target, so such a member must carry its own
   `@_spi(HostSafety)` and its own key (the SPI import that reaches the type reaches the member);
5. the scanner cannot attach a `public` token to a declaration (for example `public` inside a body),
   or a file's braces do not balance, or the lexer meets a regex literal or a string it cannot read to
   its end. It fails closed rather than guess.

The scanner is brace-aware over this tool's lexer (comments and strings blanked). Every `#if` branch
is read (over-approximating), and the scope stack is restored at each `#elseif`/`#else`, so a header
spelled differently per branch keeps the braces balanced. On `hydrangea/Sources` it attaches every
`public` token to a declaration on the same line. The compiler's symbol graph stays the authority for
the module: `--symbol-graph` reports any non-SPI symbol and any SPI symbol with no approved entry.

The lexer reads extended regex literals (`#/ ... /#`, any number of `#`) and bare `/ ... /` regex
literals in prefix position (after whitespace or an opener, not followed by whitespace; `x /= 2`, `a / b` and
`func /` stay operators) so a quote inside one opens no string, and reads a string interpolation with
its nested strings (`"\(s.replacing(of: "\"", with: "'"))"`). A `/` in prefix position that closes
on no line, an unclosed `#/`, and a single-line string that runs across a newline are reported as
problems, never skipped.

### What `--surface` does NOT check

It is a growth gate on names, not an API-compatibility check. Do not read a pass as "the public API
did not change":

- The baseline freezes each declaration's kind, qualified name and argument labels. A changed
  parameter or return type, a changed property type, a new conformance or superclass, a changed
  generic constraint, `public` becoming `open` (or the reverse) all pass. Only the module's approved
  functions with a fully spelled signature (A2, A3, B7 to B17) are compared by signature.
- A removal or a shrinking count prints a `NOTE` and passes: nothing here tells a client that
  something it uses is gone.
- `hydrangea/Plugins`, the plugin SDK (`HydrangeaPluginKit`) included, is outside this mode; only
  `hydrangea/Sources` is scanned (the other mode covers `Plugins` for product vocabulary only).
- Two types of one name in two targets are not told apart when an extension is resolved (which can
  only refuse more). The lexer is not the compiler's: it reads the regex forms above, and a form it
  cannot place fails closed, but it has not been checked against every spelling Swift accepts.

The baseline is generated from a clean tree (`HEAD` plus the change under review, never a working
tree with other people's uncommitted files). Regenerate it whenever an approved change moves the
surface, and review that its diff only shrinks or carries the approved additions.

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
