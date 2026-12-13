#!/usr/bin/env python3
"""Check that the pairs still twinned between Hydrangea and the monorepo have not drifted."""

from __future__ import annotations

import argparse
import difflib
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable


# The SDK Phase 8 cutover (hydrangea/docs/HYDRANGEA_CUTOVER_RUNBOOK.md) deleted every monorepo
# copy of moved code: the root package now path-depends on hydrangea/, so those trees have nothing
# left to drift from. What remains twinned is listed here, each with the phase that retires it.
# This is intentionally an allowlist, not a runtime-discovered mapping.

# Phase 12 (iOS phone profile): the iOS app compiles these five pure-model sources directly from
# its transcript view directory. (The root package's NucleicRemoteProjection target, which built
# them for host tests, was removed in OPT-0.10; the package's own tests cover them now.)
PROJECTION_FILES = (
    "IncrementalTranscriptProjection.swift",
    "ToolPresentation.swift",
    "TranscriptDisplayRows.swift",
    "TranscriptProjection.swift",
    "TranscriptProjectionABI.swift",
)

# Both trees import HydrangeaProtocol now. The rename below matters only if a twinned file names
# the projection module; since OPT-0.10 removed the root NucleicRemoteProjection target it is a
# no-op on the five source files above.
PROJECTION_RENAMES = (("HydrangeaRemoteProjection", "NucleicRemoteProjection"),)


@dataclass(frozen=True)
class TreeMapping:
    label: str
    hydrangea_root: str
    monorepo_root: str
    files: tuple[str, ...]
    hydrangea_ignored: tuple[str, ...] = ()
    monorepo_ignored: tuple[str, ...] = ()
    module_renames: tuple[tuple[str, str], ...] = ()
    scan_monorepo_root: bool = True
    # Compare every file under both roots byte for byte, with no normalizer, and report any file
    # present on only one side. `files` stays empty: the two trees are the manifest.
    raw_directory: bool = False


TREE_MAPPINGS = (
    TreeMapping(
        "projection sources",
        "hydrangea/Sources/HydrangeaRemoteProjection",
        "ios/NucleicRemote/NucleicRemote/Views/Transcript",
        PROJECTION_FILES,
        # The only mapping whose monorepo root is an app-UI directory rather than a target
        # root: the folder is the iOS app's transcript view directory, and only these five
        # pure-model sources are twinned with the package target. A new sibling card in that
        # folder fails this gate until it is classified here (the root Package.swift
        # `exclude:` list that this ignore list used to mirror went with its target, OPT-0.10).
        monorepo_ignored=(
            "AskUserQuestionResultCard.swift",
            "ExitPlanModeCard.swift",
            "GitCommitCard.swift",
            "HostCommandSummary.swift",
            "HostExecCard.swift",
            "MarkdownText.swift",
            "PullRequestHandoffCard.swift",
            "PullRequestReviewCard.swift",
            "SandboxToolDisplay.swift",
            "ToolGroupRow.swift",
        ),
        module_renames=PROJECTION_RENAMES,
    ),
    # The root package's test copy of the projection suite was retired by OPT-0.10: the root
    # NucleicRemoteProjection target is gone, and the suite runs once, as the SDK's
    # HydrangeaRemoteProjectionTests.
    # Phase 13 (Windows / HydrangeaProtocolC): the SDK corpus is canonical; the root copy is a
    # byte-identical twin because NucleicProtocolCTests and the Windows C# suites find it by its
    # repo-root path.
    TreeMapping(
        "abi fixtures",
        "hydrangea/fixtures/protocol-abi",
        "fixtures/protocol-abi",
        (),
        raw_directory=True,
    ),
)

# Shared helpers whose locations do not have a common tree root. None remain: the app-retained
# KeychainOwnedAccess/LinuxSecretStore/Windows helpers now import the SDK modules their SDK twins
# live inside, so the pairs can no longer match modulo a module rename (runbook §6.2 made this
# group optional).
EXPLICIT_FILE_MAPPINGS: tuple[tuple[str, str, str, tuple[tuple[str, str], ...]], ...] = ()

# Auditable exclusions: package material outside every covered root.
DELIBERATE_EXCLUSIONS = (
    "hydrangea/Package.swift",
    "hydrangea/README.md",
    "hydrangea/docs/**",
)

EXPECTED_GROUP_COUNTS = {
    "projection sources": 5,
    "abi fixtures": 0,
}


def normalize_code_chunk(chunk: str, module_renames: dict[str, str]) -> str:
    if not module_renames:
        return chunk
    module_pattern = "|".join(map(re.escape, module_renames))
    import_re = re.compile(
        r"(?m)(^|(?<=\n))([ \t]*(?:(?:@testable|@_exported|@_implementationOnly)[ \t]+)?"
        r"import[ \t]+(?:(?:typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?)"
        rf"({module_pattern})\b"
    )
    qualified_re = re.compile(rf"\b({module_pattern})\b(?=[ \t]*\.)")
    chunk = import_re.sub(
        lambda match: match.group(1)
        + match.group(2)
        + module_renames[match.group(3)],
        chunk,
    )
    return qualified_re.sub(
        lambda match: module_renames[match.group(1)], chunk
    )


def normalize_hydrangea_source(
    source: str, module_rename_pairs: tuple[tuple[str, str], ...]
) -> str:
    """Normalize module references while leaving comments and string literals untouched."""
    module_renames = dict(module_rename_pairs)
    output: list[str] = []
    code_start = 0
    index = 0
    block_comment_depth = 0

    def flush_code(end: int) -> None:
        nonlocal code_start
        output.append(normalize_code_chunk(source[code_start:end], module_renames))

    while index < len(source):
        if block_comment_depth:
            if source.startswith("/*", index):
                block_comment_depth += 1
                output.append("/*")
                index += 2
            elif source.startswith("*/", index):
                block_comment_depth -= 1
                output.append("*/")
                index += 2
                if not block_comment_depth:
                    code_start = index
            else:
                output.append(source[index])
                index += 1
            continue

        if source.startswith("//", index):
            flush_code(index)
            newline = source.find("\n", index)
            if newline == -1:
                output.append(source[index:])
                return "".join(output)
            output.append(source[index : newline + 1])
            index = newline + 1
            code_start = index
            continue

        if source.startswith("/*", index):
            flush_code(index)
            output.append("/*")
            index += 2
            block_comment_depth = 1
            continue

        # Swift strings may be ordinary, multiline, or raw (#"..."#, ##"""..."""##).
        hashes = 0
        while index + hashes < len(source) and source[index + hashes] == "#":
            hashes += 1
        quote_at = index + hashes
        if quote_at < len(source) and source[quote_at] == '"':
            flush_code(index)
            triple = source.startswith('"""', quote_at)
            opener_length = hashes + (3 if triple else 1)
            terminator = ('"""' if triple else '"') + ("#" * hashes)
            cursor = index + opener_length
            while cursor < len(source):
                if hashes == 0 and source[cursor] == "\\":
                    cursor = min(cursor + 2, len(source))
                    continue
                if source.startswith(terminator, cursor):
                    cursor += len(terminator)
                    break
                cursor += 1
            output.append(source[index:cursor])
            index = cursor
            code_start = index
            continue

        index += 1

    if not block_comment_depth:
        flush_code(len(source))
    return "".join(output)


def files_under(root: Path) -> set[str]:
    if not root.is_dir():
        return set()
    return {
        path.relative_to(root).as_posix()
        for path in root.rglob("*")
        if path.is_file()
    }


def unified_diff(
    hydrangea_text: str,
    monorepo_text: str,
    hydrangea_path: str,
    monorepo_path: str,
) -> str:
    return "".join(
        difflib.unified_diff(
            monorepo_text.splitlines(keepends=True),
            hydrangea_text.splitlines(keepends=True),
            fromfile=monorepo_path,
            tofile=f"{hydrangea_path} (normalized)",
        )
    )


def validate_manifest() -> None:
    errors: list[str] = []
    for group in TREE_MAPPINGS:
        expected = EXPECTED_GROUP_COUNTS[group.label]
        if len(group.files) != expected:
            errors.append(
                f"{group.label}: manifest has {len(group.files)} files, expected {expected}"
            )
        if len(set(group.files)) != len(group.files):
            errors.append(f"{group.label}: duplicate relative file in manifest")
        if group.raw_directory and group.files:
            errors.append(f"{group.label}: a raw directory mapping lists no files")
    if errors:
        raise ValueError("invalid convergence manifest:\n  " + "\n  ".join(errors))


def all_mappings() -> Iterable[
    tuple[str, str, str, tuple[tuple[str, str], ...]]
]:
    for group in TREE_MAPPINGS:
        if group.raw_directory:
            continue
        for relative in group.files:
            yield (
                group.label,
                f"{group.hydrangea_root}/{relative}",
                f"{group.monorepo_root}/{relative}",
                group.module_renames,
            )
    yield from EXPLICIT_FILE_MAPPINGS


def check_raw_directory(group: TreeMapping, repo_root: Path) -> tuple[int, int, int]:
    """Byte-compare two whole trees. Returns (passed, drifted, missing-or-extra)."""
    hydrangea_root = repo_root / group.hydrangea_root
    monorepo_root = repo_root / group.monorepo_root
    hydrangea_files = files_under(hydrangea_root)
    monorepo_files = files_under(monorepo_root)
    passed = drifted = unpaired = 0
    if not hydrangea_files or not monorepo_files:
        print(
            f"DRIFT [{group.label}] {group.hydrangea_root} <-> {group.monorepo_root} "
            "(one side is missing or empty)"
        )
        return 0, 1, 1
    for relative in sorted(hydrangea_files | monorepo_files):
        hydrangea_relative = f"{group.hydrangea_root}/{relative}"
        monorepo_relative = f"{group.monorepo_root}/{relative}"
        if relative not in monorepo_files or relative not in hydrangea_files:
            drifted += 1
            unpaired += 1
            present = hydrangea_relative if relative in hydrangea_files else monorepo_relative
            print(f"DRIFT [{group.label}] {present} (no counterpart on the other side)")
            continue
        if (hydrangea_root / relative).read_bytes() == (monorepo_root / relative).read_bytes():
            passed += 1
        else:
            drifted += 1
            print(f"DRIFT [{group.label}] {hydrangea_relative} <-> {monorepo_relative} (bytes differ)")
    print(
        f"{'PASS ' if not drifted else 'DRIFT'} [{group.label}] {group.hydrangea_root} <-> "
        f"{group.monorepo_root} ({passed} of {len(hydrangea_files | monorepo_files)} files "
        "byte-identical)"
    )
    return passed, drifted, unpaired


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Check the pairs still twinned between hydrangea/ and the monorepo."
    )
    parser.add_argument(
        "--root",
        type=Path,
        help="repository root (normally detected from this script's location)",
    )
    args = parser.parse_args()
    repo_root = (args.root or Path(__file__).resolve().parents[2]).resolve()

    try:
        validate_manifest()
    except ValueError as error:
        print(f"DRIFT manifest: {error}")
        return 2

    passed = 0
    drifted = 0
    missing = 0
    unmapped = 0

    for label, hydrangea_relative, monorepo_relative, module_renames in all_mappings():
        hydrangea_path = repo_root / hydrangea_relative
        monorepo_path = repo_root / monorepo_relative
        absent = [
            relative
            for relative, path in (
                (hydrangea_relative, hydrangea_path),
                (monorepo_relative, monorepo_path),
            )
            if not path.is_file()
        ]
        if absent:
            drifted += 1
            missing += 1
            print(
                f"DRIFT [{label}] {hydrangea_relative} <-> {monorepo_relative} "
                f"(missing: {', '.join(absent)})"
            )
            continue

        normalized_hydrangea_text = normalize_hydrangea_source(
            hydrangea_path.read_text(encoding="utf-8"), module_renames
        )
        monorepo_text = monorepo_path.read_text(encoding="utf-8")
        if normalized_hydrangea_text == monorepo_text:
            passed += 1
            print(f"PASS  [{label}] {hydrangea_relative} <-> {monorepo_relative}")
        else:
            drifted += 1
            print(f"DRIFT [{label}] {hydrangea_relative} <-> {monorepo_relative}")
            print(
                unified_diff(
                    normalized_hydrangea_text,
                    monorepo_text,
                    hydrangea_relative,
                    monorepo_relative,
                ),
                end="",
            )

    for group in TREE_MAPPINGS:
        if not group.raw_directory:
            continue
        group_passed, group_drifted, group_unpaired = check_raw_directory(group, repo_root)
        passed += group_passed
        drifted += group_drifted
        unmapped += group_unpaired

    # Detect additions and unexpected files in either covered source tree. This uses the
    # explicit allowlists above, never the other tree's runtime contents, so even a file added
    # to both copies fails until the manifest is deliberately extended.
    for group in TREE_MAPPINGS:
        if group.raw_directory:
            continue
        expected = set(group.files)
        for side, root_relative, ignored in (
            ("Hydrangea", group.hydrangea_root, set(group.hydrangea_ignored)),
            ("monorepo", group.monorepo_root, set(group.monorepo_ignored)),
        ):
            if side == "monorepo" and not group.scan_monorepo_root:
                continue
            root = repo_root / root_relative
            if not root.is_dir():
                # Mapped files already reported the missing tree; avoid duplicate noise.
                continue
            unexpected = files_under(root) - expected - ignored
            for relative in sorted(unexpected):
                drifted += 1
                unmapped += 1
                actual_relative = f"{root_relative}/{relative}"
                other_root = (
                    group.monorepo_root if side == "Hydrangea" else group.hydrangea_root
                )
                print(
                    f"DRIFT [{group.label}] {actual_relative} "
                    f"(unmapped {side} file; expected counterpart {other_root}/{relative})"
                )

    total = passed + drifted
    print(
        "SUMMARY "
        f"{passed} PASS, {drifted} DRIFT, {total} checked "
        f"({missing} missing, {unmapped} unmapped); "
        f"{len(DELIBERATE_EXCLUSIONS)} documented exclusions"
    )
    return 1 if drifted else 0


if __name__ == "__main__":
    sys.exit(main())
