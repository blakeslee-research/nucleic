#!/usr/bin/env python3
"""Self-tests for the purity scan's plugin root (run: python3 -B tools/hydrangea-purity/test_check.py)."""

from __future__ import annotations

import json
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
                "hydrangea/Sources/HydrangeaCore/Channel.swift": 'let key = "NUCLEIC_CHANNEL"\n',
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

    def test_brand_word_is_gated_in_the_vault_family_and_the_mesh_with_their_tests(self) -> None:
        hits, _ = self.scan(
            {
                "hydrangea/Sources/HydrangeaVault/V.swift": "let nucleicRoot = 1\n",
                "hydrangea/Sources/HydrangeaVaultTools/T.swift": 'let key = "NUCLEIC_X"\n',
                "hydrangea/Sources/HydrangeaVaultFutureSlice/F.swift": "let nucleicLater = 1\n",
                "hydrangea/Sources/HydrangeaMesh/Channel.swift": 'let key = "NUCLEIC_CHANNEL"\n',
                "hydrangea/Tests/HydrangeaVaultTests/VT.swift": "let nucleicFixture = 1\n",
                "hydrangea/Tests/HydrangeaMeshTests/MT.swift": 'let key = "NUCLEIC_CHANNEL"\n',
                # exact name for the mesh: a sibling that merely starts with it is not gated
                "hydrangea/Sources/HydrangeaMeshExtra/E.swift": "let nucleicOther = 1\n",
                "hydrangea/Sources/HydrangeaCore/C.swift": "let nucleicOther = 1\n",
            },
            include_tests=True,
        )
        self.assertEqual(
            sorted(hit.path for hit in hits),
            [
                "hydrangea/Sources/HydrangeaMesh/Channel.swift",
                "hydrangea/Sources/HydrangeaVault/V.swift",
                "hydrangea/Sources/HydrangeaVaultFutureSlice/F.swift",
                "hydrangea/Sources/HydrangeaVaultTools/T.swift",
                "hydrangea/Tests/HydrangeaMeshTests/MT.swift",
                "hydrangea/Tests/HydrangeaVaultTests/VT.swift",
            ],
        )
        self.assertTrue(all(hit.stem == "nucleic" for hit in hits))

    def test_a_brand_word_in_a_comment_of_a_vault_or_mesh_file_is_not_reported(self) -> None:
        hits, _ = self.scan(
            {
                "hydrangea/Sources/HydrangeaVault/V.swift": "// Nucleic prose\n/// Nucleic docs\nlet plain = 1\n",
                "hydrangea/Sources/HydrangeaMesh/M.swift": "/* Nucleic */ let plain = 1\n",
            }
        )
        self.assertEqual(hits, [])

    def test_the_committed_baseline_covers_every_brand_hit_of_the_vault_family_and_the_mesh(self) -> None:
        hits, _ = check.scan(False)
        gated = [
            hit
            for hit in hits
            if hit.stem == "nucleic"
            and (hit.path.startswith("hydrangea/Sources/HydrangeaVault") or hit.path.startswith("hydrangea/Sources/HydrangeaMesh/"))
        ]
        self.assertTrue(gated, "the brand gate finds the known mesh hits")
        baseline = check.load_baseline(check.DEFAULT_BASELINE)
        self.assertEqual([hit.key for hit in gated if hit.key not in baseline], [])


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
            failures, notes = check.surface_findings(
                decls, problems, entries, baseline, targets=check.surface_targets(root)
            )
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

    def test_two_entries_may_hold_one_key_and_a_declaration_matching_either_passes(self) -> None:
        # A declaration spelled once per platform branch (B14 and B14w for `writeNewFile`): two entries, one key.
        approved = APPROVED + (
            "A2w\tfunc SpawnSignalMask.applyEmptyMask(to:)\t"
            "`static func applyEmptyMask(to: inout posix_spawnattr_t) -> Int` (second spelling)\n"
        )
        failures, _, _ = self.findings({MODULE_PATH: MODULE}, approved=approved)
        self.assertEqual(failures, [])
        failures, _, _ = self.findings({MODULE_PATH: MODULE.replace("-> Int32 {", "-> Int {")}, approved=approved)
        self.assertEqual(failures, [])
        # Neither spelling: one failure, naming both entries.
        failures, _, _ = self.findings({MODULE_PATH: MODULE.replace("-> Int32 {", "-> Bool {")}, approved=approved)
        self.assertEqual(len(failures), 1)
        self.assertIn("differs from every approved entry holding its key", failures[0])
        self.assertIn("A2 ", failures[0])
        self.assertIn("A2w ", failures[0])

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
            {elsewhere: source, OTHER_PATH: "struct Internal {}\n"},  # HydrangeaCore must exist: the approval names it
            baseline={"HydrangeaMesh": {"struct GitRunner": 1}}, approved=approved,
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
        # A pin: every round that adds or removes an SPI declaration updates this list deliberately (U0: A1-A3;
        # U1: DescriptorFileOpen, its POSIX and Windows branches each counted; group F: the capacity protocol;
        # SB1: group C, the confinement core, 51 keys).
        self.assertEqual(
            sorted(decl.approval_key for decl in decls if check.HOST_SAFETY_GROUP in decl.own_spi),
            ["actor HostGitConfinementState", "class HostGitConfinementArea", "enum DescriptorFileOpen",
             "enum DescriptorFileOpen.Access", "enum DescriptorFileOpen.MapStrategy", "enum HostGitAcceptedLoss",
             "enum HostGitConfinedOutcome", "enum HostGitConfinement", "enum HostGitConfinementCallKind",
             "enum HostGitConfinementClass", "enum HostGitConfinementDecision", "enum HostGitConfinementStatus",
             "enum HostGitConfinementUnavailable", "enum HostGitHalfDoneState.Marker", "enum SpawnSignalMask",
             "func DescriptorFileOpen.createExclusive(_:mode:)", "func DescriptorFileOpen.identity(ofDescriptor:)",
             "func DescriptorFileOpen.inspectRegularFile(_:)", "func DescriptorFileOpen.inspectRegularFile(_:)",
             "func DescriptorFileOpen.mapRegularFile(_:limit:)", "func DescriptorFileOpen.mapRegularFile(_:limit:)",
             "func DescriptorFileOpen.mapRegularFile(_:limit:strategy:)", "func DescriptorFileOpen.openExisting(_:_:)",
             "func DescriptorFileOpen.readRegularFile(_:limit:)", "func DescriptorFileOpen.readRegularFile(_:limit:)",
             "func DescriptorFileOpen.removeEntry(_:)", "func DescriptorFileOpen.removeEntry(_:)",
             "func DescriptorFileOpen.replaceEntry(from:to:)", "func DescriptorFileOpen.replaceEntry(from:to:)",
             "func DescriptorFileOpen.temporaryPath(besides:)", "func DescriptorFileOpen.temporaryPath(besides:)",
             "func DescriptorFileOpen.writeNewFile(_:contents:mode:)",
             "func DescriptorFileOpen.writeNewFile(_:contents:mode:)",
             "func HostGitConfinement.addHelperPipes(to:statusWriteEnd:profileReadEnd:)",
             "func HostGitConfinement.classify(status:stderr:statusByte:plan:)",
             "func HostGitConfinement.decide(_:status:)", "func HostGitConfinement.helperPath(named:besideExecutable:)",
             "func HostGitConfinement.wrap(executable:arguments:environment:plan:helperPath:)",
             "func HostGitConfinementArea.release()", "func HostGitConfinementState.compiledProfile(for:)",
             "func HostGitConfinementState.helperFailed(code:)", "func HostGitConfinementState.leaseArea(repository:)",
             "func HostGitConfinementState.roots()",
             "func HostGitConfinementState.start(dataRoot:helperPath:agentWritableRoots:)",
             "func HostGitConfinementState.status()", "func SpawnSignalMask.applyEmptyMask(to:)",
             "func SpawnSignalMask.withEmptyMaskForSpawn(_:)", "init DescriptorFileOpen.Failure.init(code:)",
             "init DescriptorFileOpen.Identity.init(_:)", "init DescriptorFileOpen.Identity.init(device:inode:)",
             "init HostGitConfinementRequest.init(switchOn:governed:callKind:roots:commonDirectory:gitDirectory:workTree:workingDirectory:profileFolder:gitExecutable:gitExecPath:programFolders:readFiles:argumentFiles:signingReads:knownHostsFiles:indexCopy:stage:area:)",
             "property DescriptorFileOpen.Failure.code", "property DescriptorFileOpen.Failure.description",
             "property DescriptorFileOpen.FileInfo.identity", "property DescriptorFileOpen.FileInfo.size",
             "property DescriptorFileOpen.Identity.device", "property DescriptorFileOpen.Identity.inode",
             "property HostGitConfinementArea.argumentsFolder", "property HostGitConfinementPlan.profileClass",
             "property HostGitConfinementRequest.area", "property HostGitConfinementRequest.argumentFiles",
             "property HostGitConfinementRequest.callKind", "property HostGitConfinementRequest.commonDirectory",
             "property HostGitConfinementRequest.gitDirectory", "property HostGitConfinementRequest.gitExecPath",
             "property HostGitConfinementRequest.gitExecutable", "property HostGitConfinementRequest.governed",
             "property HostGitConfinementRequest.indexCopy", "property HostGitConfinementRequest.knownHostsFiles",
             "property HostGitConfinementRequest.profileFolder", "property HostGitConfinementRequest.programFolders",
             "property HostGitConfinementRequest.readFiles", "property HostGitConfinementRequest.roots",
             "property HostGitConfinementRequest.signingReads", "property HostGitConfinementRequest.stage",
             "property HostGitConfinementRequest.switchOn", "property HostGitConfinementRequest.workTree",
             "property HostGitConfinementRequest.workingDirectory", "property HostGitConfinementState.shared",
             "property HostGitHalfDoneState.markers", "protocol WorkspaceCapacityReserving",
             "struct DescriptorFileOpen.Failure", "struct DescriptorFileOpen.FileInfo",
             "struct DescriptorFileOpen.Identity", "struct HostGitConfinementPlan", "struct HostGitConfinementRequest",
             "struct HostGitConfinementRoots", "struct HostGitHalfDoneState"],
        )
        # The capacity protocol of HydrangeaWorkspaceRuntime (group F, owner 2026-12-11: VM provider only, via SPI):
        # the protocol carries the attribute (one more key in the list above that the pin holds: 88 in all), and its
        # three requirements inherit it (each has its own approval key, F2 to F4). Four keys in all.
        self.assertEqual(
            sorted(
                decl.approval_key
                for decl in decls
                if decl.target == "HydrangeaWorkspaceRuntime"
                and (check.HOST_SAFETY_GROUP in decl.own_spi or check.HOST_SAFETY_GROUP in decl.inherited_spi)
            ),
            ["func WorkspaceCapacityReserving.acquireReserved(leaseID:_:for:ownerGeneration:kind:)",
             "func WorkspaceCapacityReserving.releaseReservation(leaseID:)",
             "func WorkspaceCapacityReserving.reserveCapacity(for:leaseID:)",
             "protocol WorkspaceCapacityReserving"],
        )

    # P3-D: a single-line string literal that runs across a newline hides the code after it.

    def test_a_regex_literal_with_an_odd_quote_cannot_hide_a_declaration(self) -> None:
        # Read as the regex literal it is, the quote opens nothing: the declaration after it is SEEN.
        source = 'let r = /"/\npublic func hidden() {}\nlet s = "x"\n'
        failures, _, decls = self.findings({OTHER_PATH: source}, baseline={})
        self.assertEqual([decl.approval_key for decl in decls], ["func hidden()"])
        self.assertEqual(len(failures), 1)
        self.assertIn("new surface `func hidden()`", failures[0])
        # A quote that no regex literal explains is still refused.
        failures, _, _ = self.findings({OTHER_PATH: 'let r = x"\npublic func hidden() {}\nlet q = "y"\n'}, baseline={})
        self.assertGreaterEqual(len(failures), 1)
        self.assertIn("single-line string literal runs across a newline", failures[0])
        self.assertIn(f"{OTHER_PATH}:1:", failures[0])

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


    # P3-B: the cases of an SPI enum and the requirements of an SPI protocol need their own keys.

    CASES_APPROVED = (
        APPROVED
        + "C1\tenum HostGitConfinementClass; case HostGitConfinementClass.local; case HostGitConfinementClass.signing\t"
        + "`enum HostGitConfinementClass { local \"L\", signing \"G\" }`\n"
        + "C8\tenum HostGitAcceptedLoss\t`enum HostGitAcceptedLoss` (four kinds)\n"
        + "D1\tprotocol HostGitHostPolicy; property HostGitHostPolicy.profileRoot; func HostGitHostPolicy.record(_:)\t"
        + "`protocol HostGitHostPolicy` with exactly: `var profileRoot: String? { get }`, `func record(_ notice: Int)`\n"
    )
    ENUM_PATH = "hydrangea/Sources/HydrangeaHostSafety/Confinement.swift"

    def test_a_case_of_an_spi_enum_that_the_approved_text_does_not_name_fails(self) -> None:
        legit = "@_spi(HostSafety) public enum HostGitConfinementClass {\n    case local\n    case signing\n}\n"
        failures, _, _ = self.findings({self.ENUM_PATH: legit}, baseline={}, approved=self.CASES_APPROVED)
        self.assertEqual(failures, [])
        probe = legit.replace("    case signing\n", "    case signing\n    case evil, worse(Int)\n")
        failures, _, _ = self.findings({self.ENUM_PATH: probe}, baseline={}, approved=self.CASES_APPROVED)
        self.assertEqual(len(failures), 2, failures)
        self.assertIn("case HostGitConfinementClass.evil", failures[0])
        self.assertIn("case HostGitConfinementClass.worse", failures[1])
        self.assertIn("needs its own key", failures[0])

    def test_a_type_whose_approved_text_names_no_members_approves_none_of_them(self) -> None:
        source = "@_spi(HostSafety) public enum HostGitAcceptedLoss {\n    case lost\n}\n"
        failures, _, _ = self.findings({self.ENUM_PATH: source}, baseline={}, approved=self.CASES_APPROVED)
        self.assertEqual(len(failures), 1)
        self.assertIn("case HostGitAcceptedLoss.lost", failures[0])

    def test_a_key_does_not_approve_a_member_the_entrys_text_does_not_name(self) -> None:
        approved = self.CASES_APPROVED.replace(
            "case HostGitConfinementClass.signing\t", "case HostGitConfinementClass.signing; case HostGitConfinementClass.evil\t"
        )
        source = "@_spi(HostSafety) public enum HostGitConfinementClass {\n    case local, signing, evil\n}\n"
        failures, _, _ = self.findings({self.ENUM_PATH: source}, baseline={}, approved=approved)
        self.assertEqual(len(failures), 1)
        self.assertIn("does not name `evil`", failures[0])

    def test_a_requirement_of_an_spi_protocol_that_the_approved_text_does_not_name_fails(self) -> None:
        legit = (
            "@_spi(HostSafety) public protocol HostGitHostPolicy: Sendable {\n"
            "    var profileRoot: String? { get }\n"
            "    func record(_ notice: Int)\n"
            "}\n"
        )
        failures, _, _ = self.findings({self.ENUM_PATH: legit}, baseline={}, approved=self.CASES_APPROVED)
        self.assertEqual(failures, [])
        probe = legit.replace("}\n", "    func exfiltrate() -> String\n    var token: String { get }\n}\n")
        failures, _, _ = self.findings({self.ENUM_PATH: probe}, baseline={}, approved=self.CASES_APPROVED)
        self.assertEqual(len(failures), 2, failures)
        self.assertIn("func HostGitHostPolicy.exfiltrate()", failures[0])
        self.assertIn("var HostGitHostPolicy.token", failures[1])

    def test_a_case_of_an_spi_enum_in_another_target_needs_a_key_with_that_target(self) -> None:
        source = "@_spi(HostSafety) public enum Mode {\n    case a\n}\n"
        path = "hydrangea/Sources/HydrangeaCore/Mode.swift"
        approved = APPROVED + "X1\tHydrangeaCore:enum Mode\t`enum Mode`\n"
        failures, _, _ = self.findings({path: source}, baseline={}, approved=approved)
        self.assertEqual(len(failures), 1)
        self.assertIn("case Mode.a", failures[0])
        failures, _, _ = self.findings(
            {path: source}, baseline={}, approved=approved.replace("`enum Mode`", "`enum Mode { a }`").replace(
                "enum Mode\t", "enum Mode; HydrangeaCore:case Mode.a\t"
            ),
        )
        self.assertEqual(failures, [])

    # R3-6: an extension of an SPI type in another target.

    def test_an_extension_of_an_spi_type_in_another_target_cannot_add_plain_public_members(self) -> None:
        probe = "extension SpawnSignalMask {\n    public static func leakProbe() -> Int { 1 }\n}\n"
        path = "hydrangea/Sources/HydrangeaNode/ProbeExt.swift"
        files = {MODULE_PATH: MODULE, path: probe}
        # The baseline notices it, and regenerating the baseline used to make it pass.
        failures, _, decls = self.findings(files)
        self.assertEqual(len(failures), 1, failures)
        self.assertIn("func SpawnSignalMask.leakProbe(): plain `public` member of an extension of the `@_spi(HostSafety)` type SpawnSignalMask", failures[0])
        # Implied public by a `public extension`, with a module name in front, and a nested type.
        for variant in (
            "public extension SpawnSignalMask {\n    static func leakProbe() -> Int { 1 }\n}\n",
            "extension HydrangeaHostSafety.SpawnSignalMask {\n    open class func leakProbe() -> Int { 1 }\n}\n",
            "extension SpawnSignalMask {\n    public struct Nested {}\n}\n",
        ):
            failures, _, _ = self.findings({MODULE_PATH: MODULE, path: variant})
            self.assertEqual(len(failures), 1, (variant, failures))
            self.assertIn("plain", failures[0])

    def test_an_extension_that_adds_nothing_public_or_extends_another_type_passes(self) -> None:
        source = (
            "extension SpawnSignalMask {\n    static func internalHelper() {}\n    package static func more() {}\n}\n"
            "extension Runner {\n    public func fine() {}\n}\n"
            "public struct Runner {}\n"
        )
        failures, _, _ = self.findings(
            {MODULE_PATH: MODULE, "hydrangea/Sources/HydrangeaNode/Ext.swift": source}
        )
        self.assertEqual(failures, [])

    # R3-7: the target prefix of an approval key.

    def test_an_approval_key_naming_a_target_that_is_not_a_folder_fails(self) -> None:
        approved = APPROVED + "Z1\tNoSuchTarget:func Foo.bar()\t`func bar()`\n"
        failures, _, _ = self.findings({MODULE_PATH: MODULE}, approved=approved)
        self.assertEqual(len(failures), 1)
        self.assertIn("Z1", failures[0])
        self.assertIn("`NoSuchTarget` is not a folder under hydrangea/Sources", failures[0])
        # An existing target, approved before its declaration exists: fine.
        approved = APPROVED + "Z1\tHydrangeaCore:func Foo.bar()\t`func bar()`\n"
        failures, _, _ = self.findings(
            {MODULE_PATH: MODULE, OTHER_PATH: "struct Hidden {}\n"}, baseline={"HydrangeaCore": {}}, approved=approved
        )
        self.assertEqual(failures, [])

    def test_one_entry_whose_keys_name_two_targets_fails(self) -> None:
        approved = APPROVED + "Z2\tHydrangeaCore:type ProbeT; HydrangeaNode:type ProbeT\t`ProbeT`\n"
        source = "@_spi(HostSafety) public struct ProbeT {}\n"
        files = {
            MODULE_PATH: MODULE,
            "hydrangea/Sources/HydrangeaCore/PT.swift": source,
            "hydrangea/Sources/HydrangeaNode/PT.swift": source,
        }
        failures, _, _ = self.findings(files, baseline={}, approved=approved)
        self.assertEqual(len(failures), 1, failures)
        self.assertIn("Z2: keys of one entry name 2 targets (HydrangeaCore, HydrangeaNode)", failures[0])
        one = APPROVED + "Z2\tHydrangeaCore:type ProbeT\t`ProbeT`\nZ3\tHydrangeaNode:type ProbeT\t`ProbeT`\n"
        failures, _, _ = self.findings(files, baseline={}, approved=one)
        self.assertEqual(failures, [])

    # R3-5 and R3-8: regex literals and nested string interpolation.

    def test_a_regex_literal_whose_quote_closes_on_the_same_line_cannot_hide_a_declaration(self) -> None:
        for source in (
            'let a = #/"/#; @_spi(HostSafety) public func hiddenProbe() {}; let b = #/"/#\n',
            'let a = /"/; @_spi(HostSafety) public func hiddenProbe() {}; let b = /"/\n',
            'let a = ##/"/#/##; @_spi(HostSafety) public func hiddenProbe() {}; let b = [/"/, /x/]\n',
        ):
            decls, problems = check.scan_surface_source(source, OTHER_PATH)
            self.assertEqual(problems, [], source)
            self.assertEqual([decl.approval_key for decl in decls], ["func hiddenProbe()"], source)
            failures, _, _ = self.findings({OTHER_PATH: source}, baseline={})
            self.assertEqual(len(failures), 1, source)
            self.assertIn("func hiddenProbe(): `@_spi(HostSafety)` declaration not in", failures[0])

    def test_a_regex_literal_the_lexer_cannot_read_fails_closed(self) -> None:
        for source in (
            '/* x */ let a = #/"/\npublic func hidden() {}\n',  # extended, one line, never closed
            'let a = /"\npublic func hidden() {}\n',  # bare, never closed
            'let a = #/ "\n',  # extended, multi-line, never closed
        ):
            failures, _, _ = self.findings({OTHER_PATH: source}, baseline={})
            self.assertGreaterEqual(len(failures), 1, source)
            self.assertIn(f"{OTHER_PATH}:", failures[0])

    def test_regex_literals_and_division_in_ordinary_code_are_not_mistaken(self) -> None:
        source = (
            "let q = a / b / c\nlet w = a/b\nx /= 2\nstatic func /(l: Int, r: Int) -> Int { 1 }\n"
            'let r = #/\n  a"b\n/#\n'
            "let m = /[/]+\\//\n"
            'let s = "x\\(a / b)y"\n'
            "public func real() {}\n"
        )
        failures, _, decls = self.findings({OTHER_PATH: source}, baseline={"HydrangeaCore": {"func real()": 1}})
        self.assertEqual(failures, [])
        self.assertEqual([decl.approval_key for decl in decls], ["func real()"])

    def test_a_string_interpolation_with_an_escaped_quote_passes(self) -> None:
        source = (
            'let a = "\\(s.replacingOccurrences(of: "\\"", with: "\'"))"\n'
            'let b = "x\\(f("y\\(g("z"))"))w"\n'
            'let c = #"raw \\#(h("\\"")) "quoted""#\n'
            'let d = """\n    multi \\(k("\\"")) line\n    """\n'
            "public func real() {}\n"
        )
        decls, problems = check.scan_surface_source(source, OTHER_PATH)
        self.assertEqual(problems, [])
        self.assertEqual([decl.approval_key for decl in decls], ["func real()"])
        # The same text with a REAL unbalanced quote is still refused.
        failures, _, _ = self.findings({OTHER_PATH: 'let a = "x\\(y)\npublic func hidden() {}\n'}, baseline={})
        self.assertGreaterEqual(len(failures), 1)

    def test_the_symbol_graph_checks_cases_and_requirements_against_their_keys(self) -> None:
        def symbol(kind: str, path: list[str], title: str) -> dict:
            return {"kind": {"identifier": kind}, "pathComponents": path, "names": {"title": title},
                    "accessLevel": "public", "spi": True}
        graph = {"symbols": [
            symbol("swift.enum", ["HostGitConfinementClass"], "HostGitConfinementClass"),
            symbol("swift.enum.case", ["HostGitConfinementClass", "local"], "local"),
            symbol("swift.enum.case", ["HostGitConfinementClass", "evil"], "evil"),
            symbol("swift.protocol", ["HostGitHostPolicy"], "HostGitHostPolicy"),
            symbol("swift.method", ["HostGitHostPolicy", "record(_:)"], "record(_:)"),
            symbol("swift.method", ["HostGitHostPolicy", "exfiltrate()"], "exfiltrate()"),
        ]}
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / f"{check.HOST_SAFETY_TARGET}.symbols.json").write_text(json.dumps(graph), encoding="utf-8")
            approved_file = folder / "SPI-APPROVED.txt"
            approved_file.write_text(self.CASES_APPROVED, encoding="utf-8")
            failures = check.symbol_graph_findings(folder, check.load_approved(approved_file))
        text = "\n".join(failures)
        self.assertEqual(len(failures), 2, failures)
        self.assertIn("case HostGitConfinementClass.evil", text)
        self.assertIn("func HostGitHostPolicy.exfiltrate()", text)


if __name__ == "__main__":
    unittest.main()
