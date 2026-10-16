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


if __name__ == "__main__":
    unittest.main()
