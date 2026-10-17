#!/usr/bin/env python3
"""Find Nucleic product vocabulary compiled into the standalone Hydrangea SDK."""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Iterable


REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_BASELINE = Path(__file__).with_name("baseline.json")

# HYDRANGEA_SDK_DESIGN.md §10.9. Matching is case-insensitive, which makes the two
# documented autoship spellings one lexical stem. Longer stems win when they overlap.
DESIGN_STEMS = (
    "nvrsion",
    "autoship",
    "autoShip",
    "shipBranch",
    "orchestra",
    "nucleicControlled",
    "isNucleicControlled",
    "routedLevel",
    "routedPurpose",
    "knowledgeGraph",
    "obsidian",
    "misroute",
    "buildRun",
    "pullRequestSuggestion",
    "contextSwitch",
)


def _unique_stems() -> tuple[str, ...]:
    by_folded: dict[str, str] = {}
    for stem in DESIGN_STEMS:
        by_folded.setdefault(stem.casefold(), stem)
    return tuple(sorted(by_folded.values(), key=lambda value: (-len(value), value.casefold())))


MATCH_STEMS = _unique_stems()

# hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md §3.3 (owner decision, 2026-10-09). Agent plugins live under
# hydrangea/Plugins and must work in a host that has no Nucleic process, so beyond the design stems
# they may not spell the brand word: the MCP server name, the interceptor environment names, the
# install paths and the user-facing denials all arrive as host-supplied data. The word is gated for
# this root only; HydrangeaMesh legitimately reads `NUCLEIC_CHANNEL`. Plugins get zero classified rows,
# so a hit here is never baseline-able in practice (the baseline carries none).
PLUGIN_ROOT = "hydrangea/Plugins"
PLUGIN_BRAND_STEMS = ("nucleic",)

# hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §1.9 (owner decision, 2026-10-14). The workspace
# engines move into the SDK as targets named HydrangeaWorkspace* (HydrangeaWorkspaces, its
# Darwin/Linux/Windows/MDM siblings, HydrangeaWorkspaceRuntime) and must serve a host with no Nucleic
# process, so the brand word is gated there too: names, guest paths, environment keys and image pins
# arrive as host-supplied values. Matched on the directory name, so targets added by later slices are
# gated from their first file, in both hydrangea/Sources and hydrangea/Tests.
WORKSPACE_PARENT_ROOTS = ("hydrangea/Sources", "hydrangea/Tests")
WORKSPACE_TARGET_PREFIX = "HydrangeaWorkspace"


def _is_brand_gated(relative_path: str) -> bool:
    if relative_path == PLUGIN_ROOT or relative_path.startswith(PLUGIN_ROOT + "/"):
        return True
    for parent in WORKSPACE_PARENT_ROOTS:
        if relative_path.startswith(parent + "/"):
            target = relative_path[len(parent) + 1 :].split("/", 1)[0]
            return target.startswith(WORKSPACE_TARGET_PREFIX)
    return False


def _stems_for(relative_path: str) -> tuple[str, ...]:
    if _is_brand_gated(relative_path):
        by_folded = {stem.casefold(): stem for stem in MATCH_STEMS}
        for stem in PLUGIN_BRAND_STEMS:
            by_folded.setdefault(stem.casefold(), stem)
        return tuple(sorted(by_folded.values(), key=lambda value: (-len(value), value.casefold())))
    return MATCH_STEMS


CLASSIFICATIONS = ("ABI-PERMANENT", "DUAL-EMIT", "MIGRATE", "UNCLASSIFIED")


@dataclass(frozen=True)
class Lexeme:
    kind: str
    start: int
    end: int
    text: str


@dataclass(frozen=True)
class Hit:
    path: str
    line: int
    column: int
    stem: str
    kind: str
    token: str
    declaration: str
    ordinal: int = 0

    @property
    def key(self) -> str:
        # JSON encoding avoids an escaping convention for Swift string contents.
        parts = [self.path, self.declaration, self.kind, self.token, self.stem, self.ordinal]
        return json.dumps(parts, ensure_ascii=False, separators=(",", ":"))


def _blank(masked: list[str], start: int, end: int) -> None:
    for index in range(start, end):
        if masked[index] not in "\r\n":
            masked[index] = " "


def _string_open(source: str, offset: int) -> tuple[int, bool] | None:
    index = offset
    while index < len(source) and source[index] == "#":
        index += 1
    hashes = index - offset
    if index >= len(source) or source[index] != '"':
        return None
    multiline = source.startswith('"""', index)
    return hashes, multiline


def _string_end(source: str, offset: int, hashes: int, multiline: bool) -> tuple[int, int]:
    quote_count = 3 if multiline else 1
    content_start = offset + hashes + quote_count
    delimiter = ('"' * quote_count) + ('#' * hashes)
    index = content_start
    while index < len(source):
        if source.startswith(delimiter, index):
            if hashes or multiline:
                return index, index + len(delimiter)
            backslashes = 0
            probe = index - 1
            while probe >= content_start and source[probe] == "\\":
                backslashes += 1
                probe -= 1
            if backslashes % 2 == 0:
                return index, index + 1
        index += 1
    return len(source), len(source)


def lex_swift(source: str) -> tuple[list[Lexeme], str]:
    """Return identifier/string lexemes and text with comments/strings blanked."""
    lexemes: list[Lexeme] = []
    masked = list(source)
    index = 0
    while index < len(source):
        if source.startswith("//", index):
            end = source.find("\n", index + 2)
            if end < 0:
                end = len(source)
            _blank(masked, index, end)
            index = end
            continue
        if source.startswith("/*", index):
            start = index
            index += 2
            depth = 1
            while index < len(source) and depth:
                if source.startswith("/*", index):
                    depth += 1
                    index += 2
                elif source.startswith("*/", index):
                    depth -= 1
                    index += 2
                else:
                    index += 1
            _blank(masked, start, index)
            continue

        opened = _string_open(source, index)
        if opened is not None:
            hashes, multiline = opened
            content_start = index + hashes + (3 if multiline else 1)
            content_end, end = _string_end(source, index, hashes, multiline)
            lexemes.append(Lexeme("string", content_start, content_end, source[content_start:content_end]))
            _blank(masked, index, end)
            index = end
            continue

        match = re.match(r"[A-Za-z_][A-Za-z0-9_]*", source[index:])
        if match:
            end = index + len(match.group(0))
            lexemes.append(Lexeme("identifier", index, end, match.group(0)))
            index = end
            continue
        index += 1
    return lexemes, "".join(masked)


DECLARATION_RE = re.compile(
    r"\b(?:(?:actor|class|struct|enum|protocol|extension|func|typealias|associatedtype)\s+"
    r"([A-Za-z_][A-Za-z0-9_.]*)|((?:init|deinit|subscript))\b)"
)
LINE_VALUE_RE = re.compile(r"\b(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)")


def _declaration_candidates(masked: str) -> list[tuple[int, int, str]]:
    candidates = []
    for match in DECLARATION_RE.finditer(masked):
        candidates.append((match.start(), match.end(), match.group(1) or match.group(2)))
    return candidates


def declaration_for(masked: str, offset: int, candidates: list[tuple[int, int, str]]) -> str:
    line_start = masked.rfind("\n", 0, offset) + 1
    line_end = masked.find("\n", offset)
    if line_end < 0:
        line_end = len(masked)
    line = masked[line_start:line_end]

    case_offset = re.search(r"\bcase\b", line)
    if case_offset and case_offset.start() < offset - line_start:
        word_start = offset
        while word_start > line_start and (masked[word_start - 1].isalnum() or masked[word_start - 1] == "_"):
            word_start -= 1
        word_end = offset
        while word_end < line_end and (masked[word_end].isalnum() or masked[word_end] == "_"):
            word_end += 1
        if word_start < word_end:
            return masked[word_start:word_end]
        first_case = re.search(r"\bcase\s+\.?([A-Za-z_][A-Za-z0-9_]*)", line)
        if first_case:
            return first_case.group(1)
    value_match = LINE_VALUE_RE.search(line)
    if value_match:
        return value_match.group(1)
    line_declarations = [name for start, _, name in candidates if line_start <= start < line_end]
    if line_declarations:
        return line_declarations[-1]

    # Find named brace scopes that contain the hit. A brace without a declaration is a
    # closure/control-flow body and inherits its parent's declaration.
    stack: list[str] = []
    last_boundary = 0
    candidate_index = 0
    pending: list[tuple[int, int, str]] = []
    for index, char in enumerate(masked[: offset + 1]):
        while candidate_index < len(candidates) and candidates[candidate_index][0] <= index:
            pending.append(candidates[candidate_index])
            candidate_index += 1
        if char == "{":
            eligible = [item for item in pending if item[0] >= last_boundary]
            stack.append(eligible[-1][2] if eligible else (stack[-1] if stack else "<file>"))
            pending.clear()
            last_boundary = index + 1
        elif char == "}":
            if stack:
                stack.pop()
            pending.clear()
            last_boundary = index + 1
        elif char == ";":
            pending.clear()
            last_boundary = index + 1

    # A hit in a multiline declaration header occurs before its opening brace.
    nearby = [item for item in pending if offset - item[1] <= 2000]
    if nearby:
        return nearby[-1][2]
    return stack[-1] if stack else "<file>"


def _stem_matches(text: str, stems: tuple[str, ...] = MATCH_STEMS) -> Iterable[tuple[int, str]]:
    folded = text.casefold()
    index = 0
    while index < len(folded):
        matched = next((stem for stem in stems if folded.startswith(stem.casefold(), index)), None)
        if matched is None:
            index += 1
            continue
        yield index, matched
        index += len(matched)


def scan_file(path: Path) -> list[Hit]:
    source = path.read_text(encoding="utf-8")
    lexemes, masked = lex_swift(source)
    candidates = _declaration_candidates(masked)
    relative = path.relative_to(REPO_ROOT).as_posix()
    hits = []
    stems = _stems_for(relative)
    for lexeme in lexemes:
        for inner_offset, stem in _stem_matches(lexeme.text, stems):
            offset = lexeme.start + inner_offset
            line = source.count("\n", 0, offset) + 1
            line_start = source.rfind("\n", 0, offset) + 1
            column = offset - line_start + 1
            hits.append(
                Hit(
                    path=relative,
                    line=line,
                    column=column,
                    stem=stem,
                    kind=lexeme.kind,
                    token=lexeme.text,
                    declaration=declaration_for(masked, offset, candidates),
                )
            )
    return hits


def scan(include_tests: bool) -> tuple[list[Hit], int]:
    # hydrangea/Plugins (agent plugins and their shared kit) is production code. Its tests live under
    # hydrangea/Tests (HydrangeaPlugin*Tests) and are scanned with the rest of that root.
    roots = [REPO_ROOT / "hydrangea/Sources", REPO_ROOT / PLUGIN_ROOT]
    if include_tests:
        roots.append(REPO_ROOT / "hydrangea/Tests")
    # Test-only library targets under hydrangea/Sources (fixtures no production target links) are
    # test code: scanned only with --include-tests, like hydrangea/Tests.
    TEST_ONLY_SOURCE_DIRS = ("hydrangea/Sources/HydrangeaTestSupport",)
    excluded = () if include_tests else tuple(REPO_ROOT / d for d in TEST_ONLY_SOURCE_DIRS)
    paths = sorted(
        path
        for root in roots
        for path in root.rglob("*.swift")
        if not any(path.is_relative_to(directory) for directory in excluded)
    )
    hits = sorted(
        (hit for path in paths for hit in scan_file(path)),
        key=lambda hit: (hit.path, hit.line, hit.column, hit.stem.casefold()),
    )
    ordinals: defaultdict[tuple[str, str, str, str, str], int] = defaultdict(int)
    numbered = []
    for hit in hits:
        group = (hit.path, hit.declaration, hit.kind, hit.token, hit.stem)
        ordinals[group] += 1
        numbered.append(replace(hit, ordinal=ordinals[group]))
    return numbered, len(paths)


def skeleton(hits: list[Hit], include_tests: bool) -> dict[str, object]:
    return {
        "version": 1,
        "scope": (
            "hydrangea/Sources + hydrangea/Plugins + hydrangea/Tests"
            if include_tests
            else "hydrangea/Sources + hydrangea/Plugins"
        ),
        "stems": list(DESIGN_STEMS),
        "entries": [
            {
                "key": hit.key,
                "path": hit.path,
                "line": hit.line,
                "column": hit.column,
                "declaration": hit.declaration,
                "kind": hit.kind,
                "token": hit.token,
                "stem": hit.stem,
                "classification": "UNCLASSIFIED",
                "reason": "",
                "retirement": None,
            }
            for hit in hits
        ],
    }


def load_baseline(path: Path) -> dict[str, dict[str, object]]:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"cannot read baseline {path}: {error}") from error
    if document.get("version") != 1 or not isinstance(document.get("entries"), list):
        raise ValueError(f"{path}: expected baseline version 1 with an entries array")
    entries: dict[str, dict[str, object]] = {}
    for index, entry in enumerate(document["entries"], 1):
        if not isinstance(entry, dict) or not isinstance(entry.get("key"), str):
            raise ValueError(f"{path}: entry {index} has no string key")
        key = entry["key"]
        if key in entries:
            raise ValueError(f"{path}: duplicate key in entry {index}: {key}")
        classification = entry.get("classification")
        if classification not in CLASSIFICATIONS:
            raise ValueError(f"{path}: entry {index} has invalid classification {classification!r}")
        reason = entry.get("reason")
        if classification != "UNCLASSIFIED" and (not isinstance(reason, str) or not reason.strip()):
            raise ValueError(f"{path}: classified entry {index} requires a one-line reason")
        if isinstance(reason, str) and "\n" in reason:
            raise ValueError(f"{path}: entry {index} reason must be one line")
        if classification == "DUAL-EMIT" and not entry.get("retirement"):
            raise ValueError(f"{path}: DUAL-EMIT entry {index} requires a retirement reference")
        entries[key] = entry
    return entries


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--include-tests", action="store_true", help="also scan hydrangea/Tests")
    parser.add_argument("--mode", choices=("warn", "fail"), default="warn")
    parser.add_argument("--strict-baseline", action="store_true", help="fail warn mode on unclassified hits")
    parser.add_argument("--dual-emit-closed", action="store_true", help="fail on DUAL-EMIT hits in fail mode")
    parser.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE)
    parser.add_argument(
        "--generate-baseline",
        nargs="?",
        const="-",
        metavar="PATH",
        help="emit an all-UNCLASSIFIED skeleton to stdout, or write it to PATH",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    hits, file_count = scan(args.include_tests)
    if args.generate_baseline is not None:
        rendered = json.dumps(skeleton(hits, args.include_tests), indent=2, ensure_ascii=False) + "\n"
        if args.generate_baseline == "-":
            sys.stdout.write(rendered)
        else:
            output = Path(args.generate_baseline)
            output.write_text(rendered, encoding="utf-8")
            print(f"WROTE {output}: {len(hits)} hits")
        return 0

    try:
        baseline = load_baseline(args.baseline)
    except ValueError as error:
        print(f"ERROR {error}", file=sys.stderr)
        return 2

    counts: Counter[str] = Counter()
    current_keys = {hit.key for hit in hits}
    for hit in hits:
        entry = baseline.get(hit.key)
        classification = str(entry["classification"]) if entry else "UNCLASSIFIED"
        counts[classification] += 1
        reason = str(entry.get("reason", "")) if entry else "not present in baseline"
        suffix = f" — {reason}" if reason else ""
        print(
            f"{hit.path}:{hit.line}:{hit.column}: {classification} "
            f"stem={hit.stem} kind={hit.kind} declaration={hit.declaration} token={hit.token!r}{suffix}"
        )

    stale = [entry for key, entry in baseline.items() if key not in current_keys]
    for entry in sorted(stale, key=lambda item: (str(item.get("path", "")), int(item.get("line", 0)))):
        print(
            f"STALE {entry.get('path', '<unknown>')}:{entry.get('line', '?')}: "
            f"{entry['classification']} declaration={entry.get('declaration', '<unknown>')} "
            f"stem={entry.get('stem', '<unknown>')}"
        )

    print(
        f"SUMMARY files={file_count} hits={len(hits)} "
        + " ".join(f"{name}={counts[name]}" for name in CLASSIFICATIONS)
        + f" stale={len(stale)}"
    )

    if args.mode == "warn":
        if args.strict_baseline and counts["UNCLASSIFIED"]:
            print("FAIL warn mode found unclassified hits under --strict-baseline")
            return 1
        print("PASS warn mode")
        return 0

    violations = counts["MIGRATE"] + counts["UNCLASSIFIED"] + len(stale)
    if args.dual_emit_closed:
        violations += counts["DUAL-EMIT"]
    if violations:
        details = [f"MIGRATE={counts['MIGRATE']}", f"UNCLASSIFIED={counts['UNCLASSIFIED']}"]
        if args.dual_emit_closed:
            details.append(f"DUAL-EMIT={counts['DUAL-EMIT']}")
        details.append(f"stale={len(stale)}")
        print("FAIL fail mode violations: " + " ".join(details))
        return 1
    print("PASS fail mode")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
