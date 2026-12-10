#!/usr/bin/env python3
"""Self-tests for the purity scan's plugin root (run: python3 -B tools/hydrangea-purity/test_check.py)."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from unittest import mock

import check


class PluginRootScanTests(unittest.TestCase):
    def scan(self, files: dict[str, str], include_tests: bool = False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            for relative, source in files.items():
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(source, encoding="utf-8")
            with mock.patch.object(check, "REPO_ROOT", root):
                return check.scan(include_tests)

    def test_design_stem_under_plugins_is_reported(self) -> None:
        hits, count = self.scan(
            {"hydrangea/Plugins/HydrangeaPluginKit/Kit.swift": "let orchestraActive = false\n"}
        )
        self.assertEqual(count, 1)
        self.assertEqual([(hit.stem, hit.token) for hit in hits], [("orchestra", "orchestraActive")])
        self.assertEqual(hits[0].path, "hydrangea/Plugins/HydrangeaPluginKit/Kit.swift")

    def test_brand_word_is_gated_under_plugins_in_identifiers_and_strings(self) -> None:
        hits, _ = self.scan(
            {
                "hydrangea/Plugins/HydrangeaPluginClaude/A.swift": (
                    'let serverName = "mcp__nucleic__host_exec"\nlet NucleicThing = 1\n'
                )
            }
        )
        self.assertEqual(sorted(hit.kind for hit in hits), ["identifier", "string"])
        self.assertTrue(all(hit.stem == "nucleic" for hit in hits))

    def test_brand_word_in_a_comment_is_not_reported(self) -> None:
        hits, _ = self.scan(
            {
                "hydrangea/Plugins/HydrangeaPluginKit/Kit.swift": (
                    "// Nucleic hosts this.\n/* NUCLEIC_HOOK_TOKEN */\n/// nucleic\nlet x = 1\n"
                )
            }
        )
        self.assertEqual(hits, [])

    def test_brand_word_is_not_gated_outside_plugins(self) -> None:
        hits, _ = self.scan(
            {
                "hydrangea/Sources/HydrangeaMesh/Channel.swift": 'let key = "NUCLEIC_CHANNEL"\n',
                "hydrangea/Tests/HydrangeaPluginKitTests/T.swift": "let nucleicFixture = 1\n",
            },
            include_tests=True,
        )
        self.assertEqual(hits, [])

    def test_longer_design_stem_wins_over_the_brand_word(self) -> None:
        hits, _ = self.scan(
            {"hydrangea/Plugins/HydrangeaPluginKit/Kit.swift": "let isNucleicControlled = true\n"}
        )
        self.assertEqual([hit.stem for hit in hits], ["isNucleicControlled"])

    def test_plugin_root_is_production_scope_without_include_tests(self) -> None:
        files = {
            "hydrangea/Plugins/HydrangeaPluginKit/Kit.swift": "let obsidianWatch = 1\n",
            "hydrangea/Tests/HydrangeaPluginKitTests/T.swift": "let obsidianTest = 1\n",
        }
        production, _ = self.scan(files)
        self.assertEqual([hit.token for hit in production], ["obsidianWatch"])
        with_tests, _ = self.scan(files, include_tests=True)
        self.assertEqual(sorted(hit.token for hit in with_tests), ["obsidianTest", "obsidianWatch"])

    def test_missing_plugins_root_is_tolerated(self) -> None:
        hits, count = self.scan({"hydrangea/Sources/HydrangeaProtocol/P.swift": "let x = 1\n"})
        self.assertEqual((hits, count), ([], 1))

    def test_brand_word_is_gated_in_the_host_safety_module_and_its_tests(self) -> None:
        hits, _ = self.scan(
            {
                "hydrangea/Sources/HydrangeaHostSafety/M.swift": "let nucleicRoot = 1\n",
                "hydrangea/Tests/HydrangeaHostSafetyTests/T.swift": 'let key = "NUCLEIC_X"\n',
                "hydrangea/Sources/HydrangeaHostSafetyExtra/N.swift": "let nucleicOther = 1\n",
            },
            include_tests=True,
        )
        self.assertEqual(
            sorted((hit.path, hit.stem) for hit in hits),
            [
                ("hydrangea/Sources/HydrangeaHostSafety/M.swift", "nucleic"),
                ("hydrangea/Tests/HydrangeaHostSafetyTests/T.swift", "nucleic"),
            ],
        )


APPROVED = (
    "# comment\n"
    "A1\tenum SpawnSignalMask\t`enum SpawnSignalMask` (Linux only, as today)\n"
    "A2\tfunc SpawnSignalMask.applyEmptyMask(to:)\t`static func applyEmptyMask(to: inout posix_spawnattr_t) -> Int32`\n"
    "A3\tfunc SpawnSignalMask.withEmptyMaskForSpawn(_:)\t"
    "`static func withEmptyMaskForSpawn<T>(_ body: () throws -> T) rethrows -> T`\n"
    "B1\tenum DescriptorFileOpen\t`enum DescriptorFileOpen`\n"
    "D4\t-\ta removal\n"
)

MODULE = (
    "#if os(Linux)\n"
    "import Glibc\n"
    "/// public comment\n"
    "@_spi(HostSafety) public enum SpawnSignalMask {\n"
    "    @_spi(HostSafety) public static func applyEmptyMask(to attributes: inout posix_spawnattr_t) -> Int32 {\n"
    '        let text = "public func inString()"\n'
    "        return 0\n"
    "    }\n"
    "    package static func withEmptyMaskAttributes(_ body: () -> Int32) -> Int32 { body() }\n"
    "    @_spi(HostSafety) public static func withEmptyMaskForSpawn<T>(\n"
    "        _ body: () throws -> T\n"
    "    ) rethrows -> T {\n"
    "        try body()\n"
    "    }\n"
    "}\n"
    "#endif\n"
)

MODULE_PATH = "hydrangea/Sources/HydrangeaHostSafety/SpawnSignalMask.swift"
OTHER_PATH = "hydrangea/Sources/HydrangeaCore/Core.swift"
OTHER = (
    "public struct Runner {\n"
    "    public static var augmenter: Int = 0\n"
    "    var internalOnly = 1\n"
    "    public func run(_ arguments: [String], in directory: String) {}\n"
    "}\n"
    "public extension Runner {\n"
    "    func helper() {}\n"
    "}\n"
    "public enum Mode { case a, b\n"
    "    case c(Int)\n"
    "}\n"
)


class SurfaceModeTests(unittest.TestCase):
    """`check.py --surface`: the module's SPI list, no plain `public` there, the frozen rest."""

    def findings(self, files: dict[str, str], baseline: dict | None = None, approved: str = APPROVED):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            files = {check.APPROVED_RELATIVE: approved, **files}
            for relative, source in files.items():
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(source, encoding="utf-8")
            decls, problems, _ = check.scan_surface(root)
            entries = check.load_approved(root / check.APPROVED_RELATIVE)
            if baseline is None:
                baseline = check.surface_counts(decls)
            failures, notes = check.surface_findings(decls, problems, entries, baseline)
            return failures, notes, decls

    def baseline_of(self, files: dict[str, str]) -> dict:
        _, _, decls = self.findings(files, baseline={})
        return check.surface_counts(decls)

    def test_listed_spi_declarations_pass_and_approved_but_absent_entries_are_fine(self) -> None:
        failures, notes, decls = self.findings({MODULE_PATH: MODULE})
        self.assertEqual(failures, [])
        self.assertEqual(notes, [])
        spi = sorted(decl.approval_key for decl in decls if decl.own_spi)
        self.assertEqual(
            spi,
            [
                "enum SpawnSignalMask",
                "func SpawnSignalMask.applyEmptyMask(to:)",
                "func SpawnSignalMask.withEmptyMaskForSpawn(_:)",
            ],
        )

    def test_an_unlisted_spi_declaration_fails(self) -> None:
        source = MODULE.replace(
            "    package static func",
            "    @_spi(HostSafety) public static func probe() {}\n    package static func",
        )
        failures, _, _ = self.findings({MODULE_PATH: source})
        self.assertEqual(len(failures), 1)
        self.assertIn("func SpawnSignalMask.probe()", failures[0])
        self.assertIn("not in", failures[0])

    def test_a_listed_name_with_another_signature_fails(self) -> None:
        source = MODULE.replace("inout posix_spawnattr_t) -> Int32 {", "inout posix_spawnattr_t) -> Int {")
        failures, _, _ = self.findings({MODULE_PATH: source})
        self.assertEqual(len(failures), 1)
        self.assertIn("differs from approved A2", failures[0])

    def test_a_plain_public_in_the_module_fails(self) -> None:
        source = MODULE.replace("@_spi(HostSafety) public static func withEmptyMaskForSpawn", "public static func withEmptyMaskForSpawn")
        failures, _, _ = self.findings({MODULE_PATH: source})
        self.assertEqual(len(failures), 1)
        self.assertIn("plain `public` in HydrangeaHostSafety", failures[0])

    def test_a_public_member_inside_an_spi_type_still_needs_its_own_attribute(self) -> None:
        source = MODULE.replace("    package static func", "    public static let extra = 1\n    package static func")
        failures, _, _ = self.findings({MODULE_PATH: source})
        self.assertEqual(len(failures), 1)
        self.assertIn("plain `public`", failures[0])

    def test_open_public_extension_abi_attributes_and_reexports_are_refused_in_the_module(self) -> None:
        extra = (
            "@_spi(HostSafety) open class Base {}\n"
            "public extension SpawnSignalMask { static func hidden() {} }\n"
            "@usableFromInline func inlinedHelper() {}\n"
            "@_exported import Foundation\n"
        )
        failures, _, _ = self.findings({MODULE_PATH: MODULE + extra})
        text = "\n".join(failures)
        self.assertIn("`open` in HydrangeaHostSafety", text)
        self.assertIn("public extension in HydrangeaHostSafety", text)
        self.assertIn("`@usableFromInline` in HydrangeaHostSafety", text)
        self.assertIn("`@_exported import` in HydrangeaHostSafety", text)
        self.assertIn("class Base: `@_spi(HostSafety)` declaration not in", text)

    def test_another_spi_group_fails_but_an_spi_import_of_another_package_does_not(self) -> None:
        source = "@_spi(CMS) import X509\n@_spi(Other) public func f() {}\n"
        failures, _, _ = self.findings({OTHER_PATH: source}, baseline={})
        self.assertEqual(len(failures), 1)
        self.assertIn("`@_spi(Other)`", failures[0])

    def test_a_host_safety_spi_declaration_outside_the_module_must_be_listed_too(self) -> None:
        source = "public struct GitRunner {\n    @_spi(HostSafety) public static var hostPolicy: Int? = nil\n}\n"
        failures, _, _ = self.findings({OTHER_PATH: source}, baseline={"HydrangeaCore": {"struct GitRunner": 1}})
        self.assertEqual(len(failures), 1)
        self.assertIn("var GitRunner.hostPolicy: `@_spi(HostSafety)` declaration not in", failures[0])
        # An approval without a target is for HydrangeaHostSafety: it does not approve a declaration
        # of another target, whatever its name.
        untargeted = APPROVED + "D3\tproperty GitRunner.hostPolicy\t`static var hostPolicy`\n"
        failures, _, _ = self.findings(
            {OTHER_PATH: source}, baseline={"HydrangeaCore": {"struct GitRunner": 1}}, approved=untargeted
        )
        self.assertEqual(len(failures), 1)
        self.assertIn("for target HydrangeaCore", failures[0])
        approved = APPROVED + "D3\tHydrangeaCore:property GitRunner.hostPolicy\t`static var hostPolicy`\n"
        failures, _, _ = self.findings(
            {OTHER_PATH: source}, baseline={"HydrangeaCore": {"struct GitRunner": 1}}, approved=approved
        )
        self.assertEqual(failures, [])
        # ... and the targeted approval does not approve the same name in another target.
        elsewhere = "hydrangea/Sources/HydrangeaMesh/Mesh.swift"
        failures, _, _ = self.findings(
            {elsewhere: source}, baseline={"HydrangeaMesh": {"struct GitRunner": 1}}, approved=approved
        )
        self.assertEqual(len(failures), 1)
        self.assertIn("for target HydrangeaMesh", failures[0])

    # P3-A: the members of an SPI type outside the module, and approvals tied to a target.

    def test_the_reviews_probe_an_approved_name_declared_elsewhere_with_free_members_fails(self) -> None:
        probe = (
            "@_spi(HostSafety) public enum SpawnSignalMask {\n"
            "  public static func evil() {}\n"
            "  public static var x = 1\n"
            "}\n"
        )
        failures, _, _ = self.findings(
            {MODULE_PATH: MODULE, "hydrangea/Sources/HydrangeaCore/Probe.swift": probe}, baseline={}
        )
        text = "\n".join(failures)
        # The type itself: approved for HydrangeaHostSafety, not for HydrangeaCore.
        self.assertIn("enum SpawnSignalMask: `@_spi(HostSafety)` declaration not in", text)
        self.assertIn("for target HydrangeaCore", text)
        # Each free member: a plain `public` inside an SPI scope.
        self.assertIn("func SpawnSignalMask.evil(): plain `public` member of an `@_spi(HostSafety)` scope", text)
        self.assertIn("var SpawnSignalMask.x: plain `public` member of an `@_spi(HostSafety)` scope", text)
        self.assertEqual(len(failures), 3)

    def test_members_of_an_spi_type_outside_the_module_need_their_own_attribute_and_key(self) -> None:
        approved = (
            APPROVED
            + "D3\tHydrangeaCore:property GitRunner.hostPolicy\t`static var hostPolicy`\n"
            + "D9\tHydrangeaCore:func GitRunner.reset()\t`static func reset()`\n"
        )
        source = (
            "@_spi(HostSafety) public struct GitRunner {\n"
            "    @_spi(HostSafety) public static var hostPolicy: Int? = nil\n"
            "    @_spi(HostSafety) public static func reset() {}\n"
            "    package static func helper() {}\n"
            "    static func internalOnly() {}\n"
            "}\n"
        )
        failures, _, _ = self.findings({OTHER_PATH: source}, baseline={}, approved=approved)
        self.assertEqual(len(failures), 1)  # the type itself is not approved: its members are
        self.assertIn("struct GitRunner: `@_spi(HostSafety)` declaration not in", failures[0])
        failures, _, _ = self.findings(
            {OTHER_PATH: source}, baseline={},
            approved=approved + "D8\tHydrangeaCore:struct GitRunner\t`struct GitRunner`\n",
        )
        self.assertEqual(failures, [])

    def test_an_approval_key_with_a_malformed_target_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "SPI-APPROVED.txt"
            path.write_text("A1\t:enum X\tx\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                check.load_approved(path)

    # P3-C: a scan that read nothing proves nothing.

    def test_an_empty_scan_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            approved = root / check.APPROVED_RELATIVE
            approved.parent.mkdir(parents=True)
            approved.write_text(APPROVED, encoding="utf-8")
            decls, problems, count = check.scan_surface(root)
            self.assertEqual((decls, problems, count), ([], [], 0))
            entries = check.load_approved(approved)
            failures, _ = check.surface_findings(
                decls, problems, entries, {"HydrangeaCore": {"struct Runner": 1}}, files=count
            )
            self.assertEqual(len(failures), 2)
            self.assertIn("no Swift file was scanned", failures[0])
            self.assertIn("no public surface", failures[1])

    def test_an_empty_surface_against_a_baseline_that_has_one_fails_even_when_files_exist(self) -> None:
        failures, _, _ = self.findings({OTHER_PATH: "struct Hidden {}\n"}, baseline={"HydrangeaCore": {"struct Runner": 1}})
        self.assertEqual(len(failures), 1)
        self.assertIn("no public surface", failures[0])

    def test_the_command_fails_on_an_empty_tree(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            baseline = root / "baseline.json"
            baseline.write_text('{"version": 1, "targets": {"HydrangeaCore": {"struct Runner": 1}}}\n', encoding="utf-8")
            approved = root / check.APPROVED_RELATIVE
            approved.parent.mkdir(parents=True)
            approved.write_text(APPROVED, encoding="utf-8")
            args = mock.Mock(generate_baseline=None, surface_baseline=baseline, symbol_graph=None)
            with mock.patch.object(check, "REPO_ROOT", root), mock.patch("builtins.print"):
                self.assertEqual(check.surface_main(args), 1)
            args.generate_baseline = str(root / "out.json")
            with mock.patch.object(check, "REPO_ROOT", root), mock.patch("builtins.print"), mock.patch.object(
                check.sys, "stderr"
            ):
                self.assertEqual(check.surface_main(args), 2)
            self.assertFalse((root / "out.json").exists())

    def test_the_real_tree_passes_with_the_committed_approved_list_and_baseline(self) -> None:
        decls, problems, count = check.scan_surface(check.REPO_ROOT)
        approved = check.load_approved(check.REPO_ROOT / check.APPROVED_RELATIVE)
        baseline = check.load_surface_baseline(check.DEFAULT_SURFACE_BASELINE)
        failures, _ = check.surface_findings(decls, problems, approved, baseline, files=count)
        self.assertEqual(failures, [])
        self.assertGreater(count, 600)
        self.assertEqual(
            sorted(decl.approval_key for decl in decls if check.HOST_SAFETY_GROUP in decl.own_spi),
            ["enum SpawnSignalMask", "func SpawnSignalMask.applyEmptyMask(to:)",
             "func SpawnSignalMask.withEmptyMaskForSpawn(_:)"],
        )

    # P3-D: a single-line string literal that runs across a newline hides the code after it.

    def test_a_regex_literal_with_an_odd_quote_cannot_hide_a_declaration(self) -> None:
        source = 'let r = /"/\npublic func hidden() {}\nlet s = "x"\n'
        failures, _, decls = self.findings({OTHER_PATH: source}, baseline={})
        self.assertGreaterEqual(len(failures), 1)
        self.assertIn("single-line string literal runs across a newline", failures[0])
        self.assertIn(f"{OTHER_PATH}:1:", failures[0])
        # The probe with the declaration alone after it, and one quote only: still refused.
        failures, _, _ = self.findings({OTHER_PATH: 'let r = /"/\npublic func hidden() {}\n'}, baseline={})
        self.assertEqual(len(failures), 1)
        self.assertIn("single-line string literal runs across a newline", failures[0])

    def test_multiline_and_raw_strings_are_not_mistaken_for_it(self) -> None:
        source = (
            'let a = """\n    public func inString() {}\n    """\n'
            'let b = #"""\n    "quoted" // public\n    """#\n'
            'let c = "one line, \\"escaped\\""\n'
            "public func real() {}\n"
        )
        failures, _, decls = self.findings({OTHER_PATH: source}, baseline={"HydrangeaCore": {"func real()": 1}})
        self.assertEqual(failures, [])
        self.assertEqual([decl.approval_key for decl in decls], ["func real()"])

    def test_a_new_plain_public_elsewhere_fails_against_the_baseline(self) -> None:
        baseline = self.baseline_of({OTHER_PATH: OTHER})
        self.assertEqual(
            baseline["HydrangeaCore"],
            {
                "case Mode.a": 1,
                "case Mode.b": 1,
                "case Mode.c": 1,
                "enum Mode": 1,
                "func Runner.helper()": 1,
                "func Runner.run(_:in:)": 1,
                "struct Runner": 1,
                "var Runner.augmenter": 1,
            },
        )
        failures, notes, _ = self.findings({OTHER_PATH: OTHER}, baseline=baseline)
        self.assertEqual((failures, notes), ([], []))
        for addition in (
            OTHER.replace("    var internalOnly", "    public var added = 2\n    var internalOnly"),
            OTHER.replace("    func helper() {}", "    func helper() {}\n    func implicitlyPublic() {}"),
            OTHER.replace("    case c(Int)", "    case c(Int)\n    case d"),
            OTHER + "public func run(_ other: Int) {}\n",
            OTHER + "struct Hidden { public func leaks() {} }\n",
            OTHER + "@usableFromInline func inlined() {}\n",
            OTHER + "@_exported import Foundation\n",
        ):
            failures, _, _ = self.findings({OTHER_PATH: addition}, baseline=baseline)
            self.assertEqual(len(failures), 1, addition)
            self.assertIn("against the baseline", failures[0])

    def test_a_removed_public_is_a_note_not_a_failure(self) -> None:
        baseline = self.baseline_of({OTHER_PATH: OTHER})
        failures, notes, _ = self.findings(
            {OTHER_PATH: OTHER.replace("    public static var augmenter: Int = 0\n", "")}, baseline=baseline
        )
        self.assertEqual(failures, [])
        self.assertEqual(len(notes), 1)
        self.assertIn("shrank", notes[0])

    def test_fail_closed_on_an_unattributed_public_and_on_unbalanced_braces(self) -> None:
        failures, _, _ = self.findings({OTHER_PATH: "func f() {\n    public let x = 1\n}\n"}, baseline={})
        self.assertEqual(len(failures), 1)
        self.assertIn("unattributed `public`", failures[0])
        failures, _, _ = self.findings({OTHER_PATH: "public struct S {\n"}, baseline={"HydrangeaCore": {"struct S": 1}})
        self.assertEqual(len(failures), 1)
        self.assertIn("unbalanced braces", failures[0])

    def test_scanner_forms_that_must_not_lose_or_invent_declarations(self) -> None:
        source = (
            "@MainActor\n@_spi(HostSafety)\npublic final class A {\n"
            '    public static let a = "x", b = 2\n'
            "    public private(set) var c: Int { get { 1 } }\n"
            "    public nonisolated(unsafe) static var d = { 3 }()\n"
            "    public static func == (lhs: A, rhs: A) -> Bool { true }\n"
            "    public subscript(index: Int) -> Int { index }\n"
            "    func open(_ path: String) { let mode = privacy(.public); _ = mode }\n"
            "}\n"
            "#if os(Linux)\npublic func g(x: Int) {\n#else\npublic func g(y: Int) {\n#endif\n}\n"
            "public protocol P {\n    func req()\n    var v: Int { get }\n}\n"
        )
        _, _, decls = self.findings({OTHER_PATH: source}, baseline={})
        keys = sorted(decl.baseline_key for decl in decls if decl.surface and not (decl.own_spi or decl.inherited_spi))
        self.assertEqual(
            keys,
            [
                "func P.req()",
                "func g(x:)",
                "func g(y:)",
                "protocol P",
                "var P.v",
            ],
        )
        members = sorted(decl.approval_key for decl in decls if decl.inherited_spi)
        self.assertEqual(
            members,
            [
                "func A.==(_:_:)",
                "property A.a",
                "property A.b",
                "property A.c",
                "property A.d",
                "subscript A.subscript(_:)",
            ],
        )

    def test_the_approved_file_rejects_malformed_keys(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "SPI-APPROVED.txt"
            path.write_text("A1\tenum Spawn Signal\tx\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                check.load_approved(path)
            path.write_text("A1 enum X x\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                check.load_approved(path)


if __name__ == "__main__":
    unittest.main()
