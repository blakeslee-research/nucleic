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
# hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md H3-D274 (owner decision, 2026-12-08): the shared
# host-safety leaf serves any host, so it is gated like the workspace targets (the embedding host's
# names, paths and texts arrive as values). Exact directory names, in Sources and Tests alike.
BRAND_GATED_TARGETS = ("HydrangeaHostSafety", "HydrangeaHostSafetyTests")
# OPT-0.11 (owner decision X-5, 2026-12-08): the brand word is gated in the vault family (every target
# named HydrangeaVault*, its tests included, so later slices are gated from their first file) and in
# the mesh (exact names). Today's legitimate hits in HydrangeaMesh and HydrangeaVault are classified
# rows of baseline.json; a new one prints as UNCLASSIFIED.
BRAND_GATED_TARGET_PREFIXES = (WORKSPACE_TARGET_PREFIX, "HydrangeaVault")
BRAND_GATED_TARGETS = BRAND_GATED_TARGETS + ("HydrangeaMesh", "HydrangeaMeshTests")


def _is_brand_gated(relative_path: str) -> bool:
    if relative_path == PLUGIN_ROOT or relative_path.startswith(PLUGIN_ROOT + "/"):
        return True
    for parent in WORKSPACE_PARENT_ROOTS:
        if relative_path.startswith(parent + "/"):
            target = relative_path[len(parent) + 1 :].split("/", 1)[0]
            return target.startswith(BRAND_GATED_TARGET_PREFIXES) or target in BRAND_GATED_TARGETS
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


def _skip_interpolation(source: str, index: int) -> int:
    """`index` is just past the `(` of a `\\(`: the offset past the matching `)`. A string inside the
    interpolation is read as a string, so its quotes, escaped or not, close nothing outside it."""
    depth = 1
    while index < len(source):
        char = source[index]
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return index + 1
        elif char in '"#':
            opened = _string_open(source, index)
            if opened is not None:
                hashes, multiline = opened
                index = _string_end(source, index, hashes, multiline)[1]
                continue
        index += 1
    return len(source)


def _string_end(source: str, offset: int, hashes: int, multiline: bool) -> tuple[int, int]:
    quote_count = 3 if multiline else 1
    content_start = offset + hashes + quote_count
    delimiter = ('"' * quote_count) + ('#' * hashes)
    escape = "\\" + ("#" * hashes)
    index = content_start
    while index < len(source):
        if source.startswith(escape + "(", index):
            index = _skip_interpolation(source, index + len(escape) + 1)
            continue
        if source.startswith(escape, index):
            index += len(escape) + 1  # an escaped character, a quote or a backslash among them
            continue
        if source.startswith(delimiter, index):
            return index, index + len(delimiter)
        index += 1
    return len(source), len(source)


_IDENTIFIER_CHAR_RE = re.compile(r"[A-Za-z0-9_]")


def _regex_literal(source: str, index: int) -> tuple[int, int, int] | None | str:
    """A regex literal opening at `index`: (content start, content end, end), None when the text there
    is no regex literal, or an error text when it is one the scanner cannot read to its end.

    Extended `#/.../#` (any number of `#`, one line or many) and bare `/.../` in prefix position: a `/`
    that is not left-bound (after whitespace, an opener, a comma, a semicolon, a colon or the start of
    the file) and not followed by whitespace, as Swift reads it. `//` and `/*` are comments and are
    taken before this runs; `/=` after an operand is the assignment operator."""
    char = source[index]
    if char == "#":
        if index and _IDENTIFIER_CHAR_RE.match(source[index - 1]):
            return None
        hashes = 0
        while source.startswith("#", index + hashes):
            hashes += 1
        opener = index + hashes
        if opener >= len(source) or source[opener] != "/":
            return None
        start = opener + 1
        closer = "/" + "#" * hashes
        multiline = start < len(source) and source[start] in "\r\n"
        end = source.find(closer, start)
        newline = min((i for i in (source.find("\n", start), source.find("\r", start)) if i >= 0), default=-1)
        if end < 0 or (not multiline and 0 <= newline < end):
            return "an extended regex literal (`#/`) that does not close on its line, or at all"
        return start, end, end + len(closer)
    if char != "/":
        return None
    following = source[index + 1] if index + 1 < len(source) else ""
    if following in ("", " ", "\t", "\r", "\n", "/", "*"):
        return None
    before = source[index - 1] if index else "\n"
    if not (before.isspace() or before in "([{,;:"):
        return None
    head = source[:index].rstrip()
    if re.search(r"(?<![A-Za-z0-9_])(func|operator)$", head):
        return None  # an operator declaration: `static func /(...)`
    if following == "=" and head and (head[-1] in ")]}" or _IDENTIFIER_CHAR_RE.match(head[-1])):
        return None  # `x /= 2`
    cursor = index + 1
    classes = 0
    while cursor < len(source) and source[cursor] not in "\r\n":
        current = source[cursor]
        if current == "\\":
            cursor += 2
            continue
        if current == "[":
            classes += 1
        elif current == "]" and classes:
            classes -= 1
        elif current == "/" and not classes:
            return index + 1, cursor, cursor + 1
        cursor += 1
    return "a `/` in prefix position that opens no regex literal on its line (the scanner cannot tell it from an operator)"


def lex_swift(source: str) -> tuple[list[Lexeme], str]:
    """Return identifier/string lexemes and text with comments/strings blanked."""
    lexemes, masked, _ = lex_swift_checked(source)
    return lexemes, masked


def lex_swift_checked(source: str) -> tuple[list[Lexeme], str, list[tuple[int, str]]]:
    """`lex_swift` and the (offset, reason) of every regex literal it could not read to its end: the code
    after one is not known, so a caller that must see all of it fails on these. A regex literal is
    lexed as a string lexeme (its content is text), so a quote in it opens nothing."""
    lexemes: list[Lexeme] = []
    trouble: list[tuple[int, str]] = []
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

        regex = _regex_literal(source, index)
        if isinstance(regex, str):
            trouble.append((index, regex))
        elif regex is not None:
            content_start, content_end, end = regex
            lexemes.append(Lexeme("string", content_start, content_end, source[content_start:content_end]))
            _blank(masked, index, end)
            index = end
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
    return lexemes, "".join(masked), trouble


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


# --------------------------------------------------------------------------------------------------
# --surface: the public-surface gate (H3-D274, H3-D282; opt-2.6 plan §2.2).
#
# 1. In HydrangeaHostSafety every declaration that carries `public` must also carry its own
#    `@_spi(HostSafety)`; `open`, `public extension`, ABI-exposing attributes and `@_exported import`
#    are refused there outright.
# 2. Every declaration carrying `@_spi(HostSafety)`, anywhere in hydrangea/Sources, matches an entry
#    of SPI-APPROVED.txt (an entry may be approved but not yet written; never the other way round).
#    `@_spi` with any other group name on a declaration is refused (an `@_spi(G) import` of another
#    package is a consumer import, not a declaration, and is ignored).
# 3. The rest of hydrangea/Sources is frozen against surface-baseline.json: a key whose count grows
#    (a new public declaration, a new overload, a new `@usableFromInline`, a new `@_exported import`)
#    fails; a shrinking count is reported, not failed.
# 4. Fail closed: a `public` token the scanner cannot attach to a declaration fails, and so does a
#    file whose braces do not balance (the attribution of its declarations is not trustworthy).
#
# The scanner is brace-aware over check.py's own lexer (comments and strings blanked). It reads
# every `#if` branch (over-approximating, the safe direction) and restores the scope stack at each
# `#elseif`/`#else`, so a header written differently per branch keeps the braces balanced. The
# compiler's symbol graph is the authority for the module (--symbol-graph); the scan is the gate
# that runs everywhere without a build.

SURFACE_ROOT = "hydrangea/Sources"
HOST_SAFETY_TARGET = "HydrangeaHostSafety"
HOST_SAFETY_GROUP = "HostSafety"
APPROVED_RELATIVE = f"{SURFACE_ROOT}/{HOST_SAFETY_TARGET}/SPI-APPROVED.txt"
DEFAULT_SURFACE_BASELINE = Path(__file__).with_name("surface-baseline.json")

_ACCESS = ("public", "open", "package", "internal", "fileprivate", "private")
_MODIFIERS = frozenset(
    _ACCESS
    + (
        "static", "final", "override", "required", "convenience", "mutating", "nonmutating", "lazy",
        "weak", "unowned", "dynamic", "indirect", "nonisolated", "prefix", "postfix", "infix",
        "distributed", "optional", "consuming", "borrowing",
    )
)
_TYPE_KEYWORDS = frozenset(("struct", "class", "enum", "protocol", "actor", "extension"))
_MEMBER_KEYWORDS = frozenset(
    ("func", "init", "deinit", "subscript", "var", "let", "case", "typealias", "associatedtype",
     "macro", "operator", "precedencegroup")
)
_DECL_KEYWORDS = _TYPE_KEYWORDS | _MEMBER_KEYWORDS | {"import"}
# Attributes that publish an implementation into clients (ABI): refused in the module, frozen elsewhere.
_ABI_ATTRIBUTES = ("usableFromInline", "inlinable", "_alwaysEmitIntoClient")
_CONTINUATION = frozenset(("->", ",", ":", "&", "=", ".", "where", "(", "[", "<"))
_SURFACE_TOKEN_RE = re.compile(r"`[A-Za-z_][A-Za-z0-9_]*`|[A-Za-z_][A-Za-z0-9_]*|[0-9][A-Za-z0-9_.]*|->|\S")


@dataclass(frozen=True)
class _Tok:
    text: str
    start: int
    end: int
    line: int
    escaped: bool


@dataclass(frozen=True)
class _Scope:
    kind: str  # file | type | extension | opaque
    path: tuple[str, ...]
    type_kind: str = ""
    members_public: bool = False  # implicit members are public (public extension/protocol, enum cases)
    spi: frozenset[str] = frozenset()


@dataclass(frozen=True)
class SurfaceDecl:
    path: str
    line: int
    target: str
    kind: str
    qualified: str
    labels: str
    access: str | None  # the explicit access modifier, if any
    surface: bool  # explicitly or implicitly public/open
    own_spi: tuple[str, ...]
    inherited_spi: tuple[str, ...]
    attributes: tuple[str, ...]
    signature: str
    note: str = ""
    extended: str = ""  # the extended type, when the declaration sits (at any depth) in an extension

    @property
    def approval_key(self) -> str:
        kind = "property" if self.kind in ("var", "let") else self.kind
        return f"{kind} {self.qualified}{self.labels}"

    @property
    def baseline_key(self) -> str:
        if self.kind == "exported-import":
            return f"@_exported import {self.qualified}"
        key = f"{self.kind} {self.qualified}{self.labels}"
        abi = [name for name in _ABI_ATTRIBUTES if name in self.attributes]
        return (f"@{abi[0]} " + key) if abi and not self.surface else key


@dataclass(frozen=True)
class SurfaceProblem:
    path: str
    line: int
    reason: str


def _surface_tokens(masked: str) -> list[_Tok]:
    tokens = []
    line = 1
    last = 0
    for match in _SURFACE_TOKEN_RE.finditer(masked):
        line += masked.count("\n", last, match.start())
        last = match.start()
        text = match.group(0)
        escaped = text.startswith("`")
        tokens.append(_Tok(text[1:-1] if escaped else text, match.start(), match.end(), line, escaped))
    return tokens


def _skip_balanced(tokens: list[_Tok], index: int) -> int:
    pairs = {"(": ")", "[": "]"}
    opener = tokens[index].text
    closer = pairs[opener]
    depth = 0
    while index < len(tokens):
        text = tokens[index].text
        if text == opener:
            depth += 1
        elif text == closer:
            depth -= 1
            if depth == 0:
                return index + 1
        elif text in ("{", "}"):
            return index  # never cross a brace: an unclosed paren must not swallow a scope
        index += 1
    return index


def _word(token: _Tok) -> bool:
    return token.escaped or bool(re.match(r"[A-Za-z_]", token.text))


def _keyword(tokens: list[_Tok], index: int, words: Iterable[str]) -> bool:
    if index >= len(tokens):
        return False
    token = tokens[index]
    if token.escaped or token.text not in words:
        return False
    return not (index > 0 and tokens[index - 1].text == "." and tokens[index - 1].end == token.start)


def _starts_new_line_declaration(tokens: list[_Tok], index: int) -> bool:
    token = tokens[index]
    if index == 0 or token.line == tokens[index - 1].line:
        return False
    if tokens[index - 1].text in _CONTINUATION:
        return False
    return token.text in ("@", "}", "#") or (not token.escaped and token.text in (_DECL_KEYWORDS | _MODIFIERS))


def _parameter_labels(tokens: list[_Tok], index: int, subscript: bool) -> str:
    """`(a b: T, _ c: U)` at `index` -> `(a:_:)`; empty when there is no parameter clause."""
    if index >= len(tokens) or tokens[index].text != "(":
        return ""
    end = _skip_balanced(tokens, index)
    labels: list[str] = []
    segment: list[_Tok] = []
    depth = 0
    for token in tokens[index + 1 : end - 1] + [_Tok(",", 0, 0, 0, False)]:
        if token.text in ("(", "[", "<") and not token.escaped:
            depth += 1
        elif token.text in (")", "]", ">") and not token.escaped:
            depth -= 1
        if token.text == "," and depth == 0 and not token.escaped:
            head = []
            for item in segment:
                if item.text == ":" and not item.escaped:
                    break
                head.append(item)
            names = [item.text for item in head if _word(item)]
            if names:
                labels.append(names[0] if (len(names) > 1 or not subscript) else "_")
            segment = []
            continue
        segment.append(token)
    return "(" + "".join(f"{label}:" for label in labels) + ")"


def normalize_signature(text: str) -> str:
    """One spelling per signature: internal parameter names dropped, spacing canonical."""
    text = re.sub(r"\s+", " ", text.strip())
    open_index = text.find("(")
    if open_index >= 0:
        depth = 0
        close_index = -1
        for index in range(open_index, len(text)):
            if text[index] == "(":
                depth += 1
            elif text[index] == ")":
                depth -= 1
                if depth == 0:
                    close_index = index
                    break
        if close_index > 0:
            params, depth, current = [], 0, ""
            for char in text[open_index + 1 : close_index]:
                if char in "([<":
                    depth += 1
                elif char in ")]>":
                    depth -= 1
                if char == "," and depth == 0:
                    params.append(current)
                    current = ""
                else:
                    current += char
            if current.strip():
                params.append(current)
            rewritten = []
            for param in params:
                head, colon, rest = param.partition(":")
                names = head.split()
                if colon and len(names) == 2:
                    head = names[0]
                rewritten.append(head.strip() + colon + rest)
            text = text[: open_index + 1] + ",".join(rewritten) + text[close_index:]
    text = re.sub(r"\s*([(),:<>\[\]{}&=?!]|->)\s*", r"\1", text)
    return text.strip()


def scan_surface_source(source: str, relative: str) -> tuple[list[SurfaceDecl], list[SurfaceProblem]]:
    lexemes, masked, unreadable = lex_swift_checked(source)
    # A blanked string literal must still read as a value: `let x = "..."` ends there, and the next
    # line's declaration must not look like the continuation of a dangling `=`.
    marked = list(masked)
    for lexeme in lexemes:
        if lexeme.kind == "string" and lexeme.start > 0:
            marked[lexeme.start - 1] = '"'
    masked = "".join(marked)
    tokens = _surface_tokens(masked)
    parts = relative.split("/")
    target = parts[2] if len(parts) > 3 and relative.startswith(SURFACE_ROOT + "/") else "<root>"
    decls: list[SurfaceDecl] = []
    problems: list[SurfaceProblem] = [
        SurfaceProblem(relative, source.count("\n", 0, offset) + 1, reason) for offset, reason in unreadable
    ]
    # A single-line string literal that runs across a newline is not Swift. It is what a regex literal
    # this lexer cannot read looks like (an odd number of quotes in it): the code after it would be read
    # as string content and its declarations never seen: refused, never skipped. (A multi-line `#/ ... /#`
    # regex literal, whose opener ends in `/`, legitimately spans lines.)
    for lexeme in lexemes:
        if (
            lexeme.kind == "string" and "\n" in lexeme.text
            and source[lexeme.start - 3 : lexeme.start] != '"""' and source[lexeme.start - 1 : lexeme.start] == '"'
        ):
            problems.append(SurfaceProblem(
                relative, source.count("\n", 0, lexeme.start) + 1,
                "a single-line string literal runs across a newline (an unbalanced quote, or a regex "
                "literal the scanner cannot read): the declarations after it would be hidden"))
    stack: list[_Scope] = [_Scope("file", ())]
    # One entry per open #if: (the stack at the #if, the stack at the end of its first branch).
    directives: list[tuple[list[_Scope], list[_Scope] | None]] = []
    count = len(tokens)
    index = 0

    def problem(token: _Tok, reason: str) -> None:
        problems.append(SurfaceProblem(relative, token.line, reason))

    while index < count:
        token = tokens[index]
        scope = stack[-1]
        if token.text == "#" and not token.escaped and (index == 0 or tokens[index - 1].line < token.line):
            word = tokens[index + 1].text if index + 1 < count and tokens[index + 1].line == token.line else ""
            if word == "if":
                directives.append((list(stack), None))
            elif word in ("elseif", "else") and directives:
                at_if, first_end = directives[-1]
                directives[-1] = (at_if, first_end if first_end is not None else list(stack))
                stack = list(at_if)
            elif word == "endif" and directives:
                at_if, first_end = directives.pop()
                if first_end is not None:
                    stack = first_end
            while index < count and tokens[index].line == token.line:
                index += 1
            continue
        if token.text == "{" and not token.escaped:
            stack.append(_Scope("opaque", scope.path, spi=scope.spi))
            index += 1
            continue
        if token.text == "}" and not token.escaped:
            if len(stack) > 1:
                stack.pop()
            else:
                problem(token, "unbalanced braces: a `}` closes no scope")
            index += 1
            continue
        if scope.kind == "opaque":
            if _keyword(tokens, index, ("public",)):
                problem(token, "unattributed `public` (inside a body, not on a declaration the scanner can attach)")
            elif _keyword(tokens, index, ("open",)) and index + 1 < count and (
                tokens[index + 1].text in (_DECL_KEYWORDS | _MODIFIERS)
            ):
                problem(token, "unattributed `open` (inside a body)")
            index += 1
            continue
        if token.text in ("(", "[") and not token.escaped:
            index = max(_skip_balanced(tokens, index), index + 1)
            continue
        starts = token.text == "@" or _keyword(tokens, index, _MODIFIERS | _DECL_KEYWORDS)
        if not starts:
            index += 1
            continue

        # Attributes and modifiers, then the declaration keyword.
        cursor = index
        attributes: list[str] = []
        own_spi: list[str] = []
        modifiers: list[tuple[str, bool]] = []  # (word, has an argument such as `(set)`)
        while cursor < count:
            current = tokens[cursor]
            if current.text == "@" and not current.escaped and cursor + 1 < count and _word(tokens[cursor + 1]):
                name = tokens[cursor + 1].text
                cursor += 2
                while (
                    cursor + 1 < count and tokens[cursor].text == "." and tokens[cursor].start == tokens[cursor - 1].end
                ):
                    name += "." + tokens[cursor + 1].text
                    cursor += 2
                if cursor < count and tokens[cursor].text == "(" and tokens[cursor].start == tokens[cursor - 1].end:
                    end = _skip_balanced(tokens, cursor)
                    if name == "_spi":
                        own_spi += [item.text for item in tokens[cursor + 1 : end - 1] if _word(item)]
                    cursor = end
                attributes.append(name)
                continue
            if _keyword(tokens, cursor, _MODIFIERS) or (
                _keyword(tokens, cursor, ("class",))
                and cursor + 1 < count
                and (tokens[cursor + 1].text in (_DECL_KEYWORDS | _MODIFIERS) or tokens[cursor + 1].text == "@")
                and not tokens[cursor + 1].escaped
            ):
                has_argument = (
                    cursor + 1 < count
                    and tokens[cursor + 1].text == "("
                    and tokens[cursor + 1].start == current.end
                )
                modifiers.append((current.text, has_argument))
                cursor = _skip_balanced(tokens, cursor + 1) if has_argument else cursor + 1
                continue
            break
        access = next((word for word, has_argument in modifiers if word in _ACCESS and not has_argument), None)
        if not _keyword(tokens, cursor, _DECL_KEYWORDS):
            if access == "public":
                problem(tokens[index], "unattributed `public` (no declaration keyword follows its modifiers)")
            elif access == "open" and len(modifiers) > 1:
                problem(tokens[index], "unattributed `open` (no declaration keyword follows its modifiers)")
            index = cursor if cursor > index else index + 1
            continue

        keyword = tokens[cursor].text
        line = tokens[cursor].line
        inherited = tuple(sorted(scope.spi))
        if keyword == "import":
            end = cursor + 1
            while end < count and tokens[end].line == line:
                end += 1
            module = "".join(item.text for item in tokens[cursor + 1 : end] if item.text not in ("struct", "class", "enum", "func", "var", "let", "protocol", "typealias"))
            if "_exported" in attributes:
                decls.append(
                    SurfaceDecl(relative, line, target, "exported-import", module, "", access, False,
                                tuple(own_spi), inherited, tuple(attributes), "")
                )
            index = end
            continue

        explicit_public = access in ("public", "open")
        implicit_public = False
        if access is None:
            if scope.kind == "extension" and scope.members_public:
                implicit_public = True
            elif scope.kind == "type" and scope.type_kind == "protocol" and scope.members_public:
                implicit_public = True
            elif keyword == "case" and scope.kind == "type" and scope.type_kind == "enum" and scope.members_public:
                implicit_public = True
        surface = explicit_public or implicit_public

        def record(kind: str, name: str, labels: str = "", signature: str = "", note: str = "") -> None:
            if not (surface or own_spi or any(name_ in attributes for name_ in _ABI_ATTRIBUTES)):
                return
            qualified = ".".join(scope.path + (name,)) if kind != "extension" else name
            outer = next((".".join(item.path) for item in stack if item.kind == "extension"), "")
            decls.append(
                SurfaceDecl(relative, line, target, kind, qualified, labels, access, surface,
                            tuple(own_spi), inherited, tuple(attributes), signature, note, outer)
            )

        if keyword in _TYPE_KEYWORDS:
            name_index = cursor + 1
            if keyword == "extension":
                name_parts = []
                while name_index < count and (
                    _word(tokens[name_index]) or tokens[name_index].text == "."
                ) and tokens[name_index].text not in ("where",):
                    name_parts.append(tokens[name_index].text)
                    name_index += 1
                name = "".join(name_parts)
            else:
                name = tokens[name_index].text if name_index < count else "?"
                name_index += 1
            brace = name_index
            while brace < count and tokens[brace].text != "{":
                if tokens[brace].text in ("(", "["):
                    brace = max(_skip_balanced(tokens, brace), brace + 1)
                    continue
                if tokens[brace].text in ("}", ";"):
                    break
                brace += 1
            if brace >= count or tokens[brace].text != "{":
                problem(tokens[cursor], f"`{keyword} {name}` has no body the scanner can find")
                index = brace
                continue
            spi = scope.spi | frozenset(own_spi)
            if keyword == "extension":
                if explicit_public or own_spi or access is not None:
                    decls.append(
                        SurfaceDecl(relative, line, target, "extension", name, "", access, explicit_public,
                                    tuple(own_spi), inherited, tuple(attributes), "")
                    )
                stack.append(_Scope("extension", tuple(name.split(".")), "extension", explicit_public, spi))
            else:
                record(keyword, name)
                members = surface if keyword in ("protocol", "enum") else False
                stack.append(_Scope("type", scope.path + (name,), keyword, members, spi))
            index = brace + 1
            continue

        name_index = cursor + 1
        if keyword in ("func", "macro"):
            start = tokens[name_index] if name_index < count else None
            name = start.text if start else "?"
            name_index += 1
            if start is not None and not _word(start):  # an operator: the run of adjacent punctuation
                while (
                    name_index < count
                    and not _word(tokens[name_index])
                    and tokens[name_index].text not in ("(", "<")
                    and tokens[name_index].start == tokens[name_index - 1].end
                ):
                    name += tokens[name_index].text
                    name_index += 1
        elif keyword in ("init", "deinit", "subscript"):
            name = keyword
            while name_index < count and tokens[name_index].text in ("?", "!") and tokens[name_index].start == tokens[name_index - 1].end:
                name_index += 1
        elif keyword == "case":
            names = []
            probe, depth = cursor + 1, 0
            expect_name = True
            while probe < count:
                current = tokens[probe]
                if probe > cursor + 1 and depth == 0 and _starts_new_line_declaration(tokens, probe):
                    break
                if current.text in ("(", "["):
                    probe = max(_skip_balanced(tokens, probe), probe + 1)
                    expect_name = False
                    continue
                if current.text in ("{", "}", ";"):
                    break
                if current.text == ",":
                    expect_name = True
                elif expect_name and _word(current):
                    names.append(current.text)
                    expect_name = False
                else:
                    expect_name = False
                probe += 1
            for case_name in names:
                record("case", case_name)
            index = probe
            continue
        elif keyword in ("var", "let"):
            names = []
            probe = cursor + 1
            if probe < count and tokens[probe].text == "(":
                end = _skip_balanced(tokens, probe)
                names = [item.text for item in tokens[probe + 1 : end - 1] if _word(item)]
                probe = end
            elif probe < count:
                names = [tokens[probe].text]
                probe += 1
            depth = 0
            while probe < count:
                current = tokens[probe]
                if current.text in ("{", "}", ";") or (depth == 0 and _starts_new_line_declaration(tokens, probe)):
                    break
                if current.text in ("(", "["):
                    probe = max(_skip_balanced(tokens, probe), probe + 1)
                    continue
                if (
                    current.text == ","
                    and probe + 2 < count
                    and _word(tokens[probe + 1])
                    and tokens[probe + 2].text in (":", "=")
                ):
                    names.append(tokens[probe + 1].text)
                probe += 1
            for binding in names:
                record(keyword, binding)
            index = probe
            continue
        else:  # typealias, associatedtype, operator, precedencegroup
            name = tokens[name_index].text if name_index < count else "?"
            name_index += 1

        labels = ""
        signature = ""
        if keyword in ("func", "init", "subscript", "macro"):
            probe = name_index
            if probe < count and tokens[probe].text == "<":
                depth = 0
                while probe < count:
                    if tokens[probe].text == "<":
                        depth += 1
                    elif tokens[probe].text == ">":
                        depth -= 1
                        if depth == 0:
                            probe += 1
                            break
                    elif tokens[probe].text in ("{", "}", "("):
                        break
                    probe += 1
            # Subscript and operator parameters take no argument label unless one is spelled.
            labels = _parameter_labels(tokens, probe, keyword == "subscript" or not re.match(r"[A-Za-z_]", name))
            # The header text: the non-access modifiers, the keyword, up to the body or the next declaration.
            end = probe
            while end < count:
                current = tokens[end]
                if current.text in ("{", "}", ";") or (end > probe and _starts_new_line_declaration(tokens, end)):
                    break
                if current.text in ("(", "["):
                    end = max(_skip_balanced(tokens, end), end + 1)
                    continue
                end += 1
            words = [word for word, has_argument in modifiers if word not in _ACCESS]
            header_end = tokens[end - 1].end if end > cursor else tokens[cursor].end
            signature = normalize_signature(" ".join(words + [masked[tokens[cursor].start : header_end]]))
        record(keyword, name, labels, signature)
        index = name_index

    if len(stack) != 1:
        problems.append(SurfaceProblem(relative, tokens[-1].line if tokens else 1,
                                       f"unbalanced braces: {len(stack) - 1} scope(s) still open at the end of the file"))
    return decls, problems


def split_approval_key(key: str) -> tuple[str, str, str]:
    """(target, kind, rest) of an approval key. A key names the target its declaration lives in with
    an optional `<Target>:` prefix glued to the kind; without one the target is HydrangeaHostSafety."""
    head, _, rest = key.partition(" ")
    target, colon, kind = head.rpartition(":")
    if not colon:
        return HOST_SAFETY_TARGET, head, rest
    return target, kind, rest


@dataclass(frozen=True)
class ApprovedEntry:
    ident: str
    keys: tuple[str, ...]
    text: str

    @property
    def signature(self) -> str | None:
        """The one full signature an entry spells, compared with the code's; None for the rest."""
        spans = re.findall(r"`([^`]+)`", self.text)
        if len(self.keys) != 1 or len(spans) != 1:
            return None
        _, kind, _ = split_approval_key(self.keys[0])
        if kind not in ("func", "init", "subscript") or "(" not in spans[0]:
            return None
        return normalize_signature(spans[0])


_APPROVED_KINDS = frozenset(
    ("type", "enum", "struct", "class", "actor", "protocol", "typealias", "func", "init", "subscript",
     "property", "case", "associatedtype")
)


def load_approved(path: Path) -> list[ApprovedEntry]:
    """`<id> TAB <key>[; <key>...] TAB <the approved declaration, verbatim>`; `#` starts a comment line."""
    entries = []
    for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        fields = raw.split("\t")
        if len(fields) != 3:
            raise ValueError(f"{path}:{number}: expected 3 tab-separated fields, found {len(fields)}")
        # `-`: an approved item that is not a declaration (a removal), so nothing can match it.
        keys = () if fields[1].strip() == "-" else tuple(key.strip() for key in fields[1].split(";") if key.strip())
        for key in keys:
            target, kind, rest = split_approval_key(key)
            if not target or kind not in _APPROVED_KINDS or not rest or " " in rest:
                raise ValueError(f"{path}:{number}: malformed key {key!r}")
        entries.append(ApprovedEntry(fields[0].strip(), keys, fields[2].strip()))
    return entries


def _approval_matches(key: str, decl: SurfaceDecl) -> bool:
    """Whether the approval `key` approves `decl`: the same target, kind, qualified name and labels."""
    target, kind, rest = split_approval_key(key)
    if target != decl.target:
        return False
    if kind == "type":
        return decl.kind in ("enum", "struct", "class", "actor", "protocol", "typealias") and rest == decl.qualified
    return f"{kind} {rest}" == decl.approval_key


def scan_surface(root: Path) -> tuple[list[SurfaceDecl], list[SurfaceProblem], int]:
    base = root / SURFACE_ROOT
    paths = sorted(base.rglob("*.swift")) if base.is_dir() else []
    decls: list[SurfaceDecl] = []
    problems: list[SurfaceProblem] = []
    for path in paths:
        found, trouble = scan_surface_source(path.read_text(encoding="utf-8"), path.relative_to(root).as_posix())
        decls += found
        problems += trouble
    return decls, problems, len(paths)


def _names_member(text: str, name: str) -> bool:
    return re.search(r"(?<![A-Za-z0-9_])" + re.escape(name) + r"(?![A-Za-z0-9_])", text) is not None


def implicit_member_failure(decl: SurfaceDecl, approved: list[ApprovedEntry]) -> str | None:
    """Why an enum case or a protocol requirement of an SPI type is not approved, or None when it is: an
    entry holds a key for it (`case Type.name`, `func Type.name(labels:)`, ...) and that entry's approved
    text names it. A type whose text does not enumerate its members approves none of them."""
    holders = [entry for entry in approved for key in entry.keys if _approval_matches(key, decl)]
    if not holders:
        return (
            f"`{decl.kind}` member of an `@_spi({HOST_SAFETY_GROUP})` type, not in {APPROVED_RELATIVE} for target "
            f"{decl.target} (every case and every requirement needs its own key under its type: `{decl.approval_key}`)"
        )
    name = decl.qualified.rsplit(".", 1)[-1]
    if not any(_names_member(entry.text, name) for entry in holders):
        return (
            f"`{decl.approval_key}` has a key in {holders[0].ident}, but the approved text of {holders[0].ident} "
            f"does not name `{name}`"
        )
    return None


def surface_targets(root: Path) -> frozenset[str]:
    """The targets of the package: the folders under hydrangea/Sources."""
    base = root / SURFACE_ROOT
    return frozenset(item.name for item in base.iterdir() if item.is_dir()) if base.is_dir() else frozenset()


_SPI_TYPE_KINDS = ("enum", "struct", "class", "actor", "protocol")


def resolve_spi_extensions(decls: list[SurfaceDecl]) -> list[SurfaceDecl]:
    """Declarations inside an `extension` of an `@_spi(HostSafety)` type, in ANY target, carry the SPI
    scope of that type: the extension's `public` members are reached through the same SPI import, so
    the member rule applies to them. The extended type is resolved by its qualified name against every
    SPI type of every target (a leading module name is dropped); two types of one name in two targets
    are not told apart, which can only refuse more."""
    targets = {decl.target for decl in decls}
    spi_types = {
        decl.qualified
        for decl in decls
        if decl.kind in _SPI_TYPE_KINDS and HOST_SAFETY_GROUP in decl.own_spi + decl.inherited_spi
    }
    resolved = []
    for decl in decls:
        if decl.extended and decl.kind != "extension" and HOST_SAFETY_GROUP not in decl.inherited_spi:
            parts = decl.extended.split(".")
            if len(parts) > 1 and parts[0] in targets:
                parts = parts[1:]
            if ".".join(parts) in spi_types:
                decl = replace(decl, inherited_spi=tuple(sorted(set(decl.inherited_spi) | {HOST_SAFETY_GROUP})))
        resolved.append(decl)
    return resolved


def surface_counts(decls: list[SurfaceDecl]) -> dict[str, dict[str, int]]:
    """The frozen surface outside the module: per target, key -> occurrences."""
    counts: dict[str, Counter[str]] = defaultdict(Counter)
    for decl in decls:
        if decl.target == HOST_SAFETY_TARGET or decl.own_spi or decl.inherited_spi:
            continue
        if decl.kind == "extension":
            continue  # its members are counted (implicitly public ones too)
        counts[decl.target][decl.baseline_key] += 1
    return {target: dict(sorted(counter.items())) for target, counter in sorted(counts.items())}


def surface_findings(
    decls: list[SurfaceDecl], problems: list[SurfaceProblem], approved: list[ApprovedEntry],
    baseline: dict[str, dict[str, int]], files: int | None = None, targets: Iterable[str] | None = None,
) -> tuple[list[str], list[str]]:
    """(failures, notes) of the rules above. `files` is the number of Swift files scanned, when the
    caller knows it: a scan that read nothing proves nothing, so it fails. `targets` are the folders
    under hydrangea/Sources (`surface_targets`): an approval key may name no other target; without it
    only the module and the targets that hold a declaration are known."""
    failures = [f"{item.path}:{item.line}: {item.reason}" for item in problems]
    notes: list[str] = []
    known = (
        frozenset(targets) if targets is not None else frozenset(decl.target for decl in decls) | {HOST_SAFETY_TARGET}
    )
    for entry in approved:
        named = {split_approval_key(key)[0] for key in entry.keys}
        for name in sorted(named - known):
            failures.append(f"{APPROVED_RELATIVE}: {entry.ident}: the key target `{name}` is not a folder under {SURFACE_ROOT}")
        if len(named) > 1:
            failures.append(
                f"{APPROVED_RELATIVE}: {entry.ident}: keys of one entry name {len(named)} targets "
                f"({', '.join(sorted(named))}); an entry approves one declaration (and its members) in one target"
            )
    raw = decls
    decls = resolve_spi_extensions(decls)
    if files == 0:
        failures.append(
            f"no Swift file was scanned under {SURFACE_ROOT} (wrong repository root, or the folder was renamed)"
        )
    for decl in decls:
        where = f"{decl.path}:{decl.line}: {decl.kind} {decl.qualified}{decl.labels}"
        foreign = [group for group in decl.own_spi if group != HOST_SAFETY_GROUP]
        if foreign:
            failures.append(f"{where}: `@_spi({', '.join(foreign)})`: the only SPI group is {HOST_SAFETY_GROUP}")
        in_module = decl.target == HOST_SAFETY_TARGET
        if in_module:
            if decl.kind == "exported-import":
                failures.append(f"{where}: `@_exported import` in {HOST_SAFETY_TARGET}")
                continue
            if decl.access == "open":
                failures.append(f"{where}: `open` in {HOST_SAFETY_TARGET}")
            if decl.kind == "extension" and decl.access in ("public", "open"):
                failures.append(f"{where}: a public extension in {HOST_SAFETY_TARGET} (members must each carry their own attribute)")
            elif decl.access in ("public", "open") and HOST_SAFETY_GROUP not in decl.own_spi:
                failures.append(f"{where}: plain `public` in {HOST_SAFETY_TARGET} (needs its own `@_spi({HOST_SAFETY_GROUP})`)")
            abi = [name for name in _ABI_ATTRIBUTES if name in decl.attributes]
            if abi:
                failures.append(f"{where}: `@{abi[0]}` in {HOST_SAFETY_TARGET}")
        elif (
            HOST_SAFETY_GROUP in decl.inherited_spi
            and decl.surface
            and decl.extended
            and decl.kind != "extension"
            and HOST_SAFETY_GROUP not in decl.own_spi
        ):
            # An extension of an SPI type, in any target: its `public` (or `open`) members, spelled or
            # implied by a `public extension`, are not SPI and are reached by every importer.
            failures.append(
                f"{where}: plain `{decl.access or 'public'}` member of an extension of the `@_spi({HOST_SAFETY_GROUP})` "
                f"type {decl.extended} in {decl.target} (needs its own `@_spi({HOST_SAFETY_GROUP})` and an approval key)"
            )
        elif (
            HOST_SAFETY_GROUP in decl.inherited_spi
            and decl.access in ("public", "open")
            and HOST_SAFETY_GROUP not in decl.own_spi
        ):
            # The same rule as in the module, for a type that carries the SPI in any other target: the
            # app reaches every `public` member of it through `@_spi(HostSafety) import`, so each member
            # needs its own attribute and its own approval key, which names its target.
            failures.append(
                f"{where}: plain `{decl.access}` member of an `@_spi({HOST_SAFETY_GROUP})` scope in "
                f"{decl.target} (needs its own `@_spi({HOST_SAFETY_GROUP})` and an approval key)"
            )
        if (
            HOST_SAFETY_GROUP in decl.inherited_spi and decl.surface and decl.access is None
            and not decl.extended and HOST_SAFETY_GROUP not in decl.own_spi and decl.kind != "extension"
        ):
            # An enum case or a protocol requirement of an SPI type: SPI without an attribute of its own.
            # It needs its own approval key, and the approved text of the entry must name it.
            message = implicit_member_failure(decl, approved)
            if message:
                failures.append(f"{where}: {message}")
        if HOST_SAFETY_GROUP in decl.own_spi and decl.kind != "extension":
            # Several entries may hold one key (a declaration with a spelling per platform branch, e.g. B14 and
            # B14w): the declaration is accepted when ANY of them spells an equal signature, or spells none.
            matching = [entry for entry in approved if any(_approval_matches(key, decl) for key in entry.keys)]
            entry = next(
                (entry for entry in matching if entry.signature is None or entry.signature == decl.signature),
                matching[0] if matching else None,
            )
            if entry is None:
                failures.append(
                    f"{where}: `@_spi({HOST_SAFETY_GROUP})` declaration not in {APPROVED_RELATIVE} "
                    f"for target {decl.target}"
                )
            elif entry.signature is not None and decl.signature != entry.signature:
                if len(matching) == 1:
                    failures.append(
                        f"{where}: signature {decl.signature!r} differs from approved {entry.ident} {entry.signature!r}"
                    )
                else:
                    candidates = "; ".join(f"{other.ident} {other.signature!r}" for other in matching)
                    failures.append(
                        f"{where}: signature {decl.signature!r} differs from every approved entry holding its key: "
                        f"{candidates}"
                    )
        elif HOST_SAFETY_GROUP in decl.own_spi:
            failures.append(f"{where}: an `@_spi({HOST_SAFETY_GROUP})` extension (members must each carry their own attribute)")
    current = surface_counts(raw)
    if not any(current.values()) and any(baseline.values()):
        failures.append(
            f"the scan found no public surface, but the baseline holds "
            f"{sum(sum(keys.values()) for keys in baseline.values())} declarations "
            f"(wrong repository root, or a folder was renamed)"
        )
    for target, keys in current.items():
        frozen = baseline.get(target, {})
        for key, number in keys.items():
            allowed = frozen.get(key, 0)
            if number > allowed:
                failures.append(f"{SURFACE_ROOT}/{target}: new surface `{key}` ({allowed} -> {number}) against the baseline")
    for target, keys in baseline.items():
        for key, number in keys.items():
            now = current.get(target, {}).get(key, 0)
            if now < number:
                notes.append(f"{SURFACE_ROOT}/{target}: `{key}` shrank ({number} -> {now}); regenerate the baseline")
    return failures, notes


def load_surface_baseline(path: Path) -> dict[str, dict[str, int]]:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"cannot read surface baseline {path}: {error}") from error
    if document.get("version") != 1 or not isinstance(document.get("targets"), dict):
        raise ValueError(f"{path}: expected surface baseline version 1 with a targets object")
    return document["targets"]


_SYMBOL_KINDS = {
    "swift.enum": "enum", "swift.struct": "struct", "swift.class": "class", "swift.actor": "actor",
    "swift.protocol": "protocol", "swift.typealias": "typealias", "swift.func": "func",
    "swift.method": "func", "swift.type.method": "func", "swift.func.op": "func", "swift.init": "init",
    "swift.subscript": "subscript", "swift.type.subscript": "subscript", "swift.property": "property",
    "swift.type.property": "property", "swift.var": "property", "swift.enum.case": "case",
    "swift.associatedtype": "associatedtype",
}


def symbol_graph_findings(directory: Path, approved: list[ApprovedEntry]) -> list[str]:
    """The compiler's view of the module (`-include-spi-symbols -skip-synthesized-members`)."""
    graphs = sorted(directory.glob(f"{HOST_SAFETY_TARGET}.symbols.json")) + sorted(
        directory.glob(f"{HOST_SAFETY_TARGET}@*.symbols.json")
    )
    if not graphs:
        return [f"{directory}: no {HOST_SAFETY_TARGET}.symbols.json"]
    failures = []
    for graph in graphs:
        document = json.loads(graph.read_text(encoding="utf-8"))
        symbols = document.get("symbols", [])
        by_path = {tuple(symbol.get("pathComponents", [])): symbol for symbol in symbols}
        for symbol in symbols:
            components = symbol.get("pathComponents", [])
            kind = _SYMBOL_KINDS.get(symbol.get("kind", {}).get("identifier", ""), "?")
            title = symbol.get("names", {}).get("title", components[-1] if components else "?")
            labels = title[title.find("(") :] if "(" in title and kind in ("func", "init", "subscript") else ""
            last = components[-1].split("(")[0] if kind == "case" else components[-1]
            qualified = ".".join(components[:-1] + [title[: title.find("(")] if labels else last])
            access = symbol.get("accessLevel", "")
            name = f"{kind} {qualified}{labels}"
            if not symbol.get("spi", False):
                failures.append(f"{graph.name}: {name}: {access} without `@_spi({HOST_SAFETY_GROUP})`")
                continue
            parent = by_path.get(tuple(components[:-1]))
            parent_kind = _SYMBOL_KINDS.get((parent or {}).get("kind", {}).get("identifier", ""), "")
            implicit = kind == "case" or parent_kind == "protocol"
            probe = SurfaceDecl("", 0, HOST_SAFETY_TARGET, kind, qualified, labels, access, True, (HOST_SAFETY_GROUP,), (), (), "")
            if implicit and parent is not None:
                # A case or a requirement needs its own key under its type, named by the entry's text.
                message = implicit_member_failure(probe, approved)
                if message:
                    failures.append(f"{graph.name}: {name}: {message}")
                continue
            if not any(_approval_matches(key, probe) for entry in approved for key in entry.keys):
                failures.append(f"{graph.name}: {name}: SPI symbol not in {APPROVED_RELATIVE}")
    return failures


def surface_main(args: argparse.Namespace) -> int:
    decls, problems, file_count = scan_surface(REPO_ROOT)
    if args.generate_baseline is not None:
        if file_count == 0:
            print(f"ERROR no Swift file under {REPO_ROOT / SURFACE_ROOT}: refusing to write an empty baseline",
                  file=sys.stderr)
            return 2
        document = {
            "version": 1,
            "scope": f"{SURFACE_ROOT} except {HOST_SAFETY_TARGET} and SPI declarations",
            "note": (
                "Generated by check.py --surface --generate-baseline. Per target, every public/open "
                "declaration (explicit, or implicit in a public extension, protocol or enum) and every "
                "@usableFromInline/@inlinable/@_exported import, keyed without line numbers, with its count."
            ),
            "targets": surface_counts(decls),
        }
        rendered = json.dumps(document, indent=1, ensure_ascii=False, sort_keys=False) + "\n"
        if args.generate_baseline == "-":
            sys.stdout.write(rendered)
        else:
            Path(args.generate_baseline).write_text(rendered, encoding="utf-8")
            total = sum(sum(keys.values()) for keys in document["targets"].values())
            print(f"WROTE {args.generate_baseline}: {total} surface declarations")
        for item in problems:
            print(f"PROBLEM {item.path}:{item.line}: {item.reason}")
        return 1 if problems else 0
    try:
        approved = load_approved(REPO_ROOT / APPROVED_RELATIVE)
        baseline = load_surface_baseline(args.surface_baseline)
    except (OSError, ValueError) as error:
        print(f"ERROR {error}", file=sys.stderr)
        return 2
    failures, notes = surface_findings(
        decls, problems, approved, baseline, files=file_count, targets=surface_targets(REPO_ROOT)
    )
    if args.symbol_graph is not None:
        failures += symbol_graph_findings(args.symbol_graph, approved)
    for line in failures:
        print(f"FAIL {line}")
    for line in notes:
        print(f"NOTE {line}")
    spi = [decl for decl in decls if HOST_SAFETY_GROUP in decl.own_spi]
    present = {entry.ident for entry in approved for decl in spi for key in entry.keys if _approval_matches(key, decl)}
    print(
        f"SURFACE files={file_count} declarations={sum(1 for decl in decls if decl.surface)} "
        f"spi={len(spi)} approved={len(approved)} approved_present={len(present)} "
        f"failures={len(failures)} notes={len(notes)}"
    )
    print("FAIL surface" if failures else "PASS surface")
    return 1 if failures else 0


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--surface",
        action="store_true",
        help="check the public surface of hydrangea/Sources instead of product vocabulary",
    )
    parser.add_argument("--surface-baseline", type=Path, default=DEFAULT_SURFACE_BASELINE)
    parser.add_argument(
        "--symbol-graph",
        type=Path,
        metavar="DIR",
        help="with --surface: also check the module's symbol graph (-include-spi-symbols) in DIR",
    )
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
    if args.surface:
        return surface_main(args)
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
