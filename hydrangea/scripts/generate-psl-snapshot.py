#!/usr/bin/env python3
"""Regenerate hydrangea/Sources/HydrangeaPublicSuffixData/PublicSuffixListSnapshot.swift.

Downloads https://publicsuffix.org/list/public_suffix_list.dat (or reads --input),
keeps only the rules and the two section markers, converts internationalized
rules to A-labels (punycode, IDNA 2008, via the `idna` package) and writes one
Swift file holding the list as a single multi-line string literal.

Deterministic: the same input list and the same --retrieved-on date produce the
same bytes. Rules keep the upstream order.

Usage:
    python3 hydrangea/scripts/generate-psl-snapshot.py
    python3 hydrangea/scripts/generate-psl-snapshot.py --input list.dat --retrieved-on 2026-11-10
    python3 hydrangea/scripts/generate-psl-snapshot.py --output /tmp/Snapshot.swift

Requires: Python 3.8+ and `pip install idna`.
"""

import argparse
import datetime
import os
import re
import sys
import urllib.request

try:
    import idna
except ImportError:
    sys.stderr.write(
        "error: the 'idna' package is required to convert internationalized rules to A-labels.\n"
        "       Install it with: pip install idna\n"
        "       (Python's built-in 'idna' codec implements IDNA 2003 and is not a substitute.)\n"
    )
    sys.exit(2)

SOURCE_URL = "https://publicsuffix.org/list/public_suffix_list.dat"
ICANN_BEGIN = "// ===BEGIN ICANN DOMAINS==="
ICANN_END = "// ===END ICANN DOMAINS==="
PRIVATE_BEGIN = "// ===BEGIN PRIVATE DOMAINS==="
PRIVATE_END = "// ===END PRIVATE DOMAINS==="
MARKERS = (ICANN_BEGIN, ICANN_END, PRIVATE_BEGIN, PRIVATE_END)
ASCII_RULE = re.compile(r"^(!|\*\.)?[a-z0-9_-]+(\.[a-z0-9_-]+)*$")

DEFAULT_OUTPUT = os.path.join(
    os.path.dirname(os.path.abspath(__file__)),
    "..",
    "Sources",
    "HydrangeaPublicSuffixData",
    "PublicSuffixListSnapshot.swift",
)


def fail(message):
    sys.stderr.write("error: " + message + "\n")
    sys.exit(1)


def download():
    request = urllib.request.Request(SOURCE_URL, headers={"User-Agent": "psl-snapshot-generator"})
    with urllib.request.urlopen(request, timeout=60) as response:
        if response.status != 200:
            fail("download returned HTTP %d" % response.status)
        return response.read().decode("utf-8")


def to_ascii_label(label):
    if label == "*":
        return label
    if all(ord(c) < 128 for c in label):
        return label.lower()
    try:
        return idna.encode(label.lower(), uts46=False).decode("ascii")
    except idna.IDNAError:
        try:
            return idna.encode(label, uts46=True).decode("ascii")
        except idna.IDNAError as error:
            fail("cannot convert label %r to an A-label: %s" % (label, error))


def convert_rule(rule):
    prefix = ""
    body = rule
    if body.startswith("!"):
        prefix, body = "!", body[1:]
    labels = [to_ascii_label(label) for label in body.split(".")]
    return prefix + ".".join(labels)


def header_value(lines, key):
    for line in lines:
        if line.startswith("// " + key + ":"):
            return line.split(":", 1)[1].strip()
    fail("the list has no '// %s:' header line" % key)


def convert(text):
    lines = text.splitlines()
    version = header_value(lines, "VERSION")
    commit = header_value(lines, "COMMIT")
    out = []
    seen = set()
    counts = {"icann": 0, "private": 0}
    section = None
    for raw in lines:
        line = raw.strip()
        if not line:
            continue
        if line in MARKERS:
            out.append(line)
            if line == ICANN_BEGIN:
                section = "icann"
            elif line == PRIVATE_BEGIN:
                section = "private"
            else:
                section = None
            continue
        if line.startswith("//"):
            continue
        rule = line.split()[0]
        converted = convert_rule(rule)
        if not ASCII_RULE.match(converted):
            fail("rule %r converted to an unexpected form %r" % (rule, converted))
        if section is None:
            fail("rule %r appears outside a marked section" % rule)
        if converted in seen:
            fail("duplicate rule %r" % converted)
        seen.add(converted)
        out.append(converted)
        counts[section] += 1
    if [m for m in out if m in MARKERS] != list(MARKERS):
        fail("the section markers are missing or out of order")
    if counts["icann"] < 1000 or counts["private"] < 100:
        fail("implausibly few rules: %r" % counts)
    return version, commit, counts, out


HEADER = """\
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// GENERATED FILE. Do not edit by hand: regenerate it with
// `python3 hydrangea/scripts/generate-psl-snapshot.py`.
//
// This file is a derivative of the Public Suffix List, which is licensed under
// the Mozilla Public License 2.0 (full text in the LICENSE file in this directory).
// It is deliberately kept apart from all other code in this repository so that it
// can be published on its own.
//
// Source:         {url}
// Retrieved on:   {retrieved}
// List version:   {version}
// List commit:    {commit}
// Rules:          {icann} ICANN, {private} private
//
// Changes from the upstream file: comments and blank lines are removed except the
// four section markers; internationalized rules are converted to A-labels
// (IDNA 2008 punycode). Rule order is unchanged.

"""


def render(version, commit, counts, rules, retrieved):
    parts = [
        HEADER.format(
            url=SOURCE_URL,
            retrieved=retrieved,
            version=version,
            commit=commit,
            icann=counts["icann"],
            private=counts["private"],
        ),
        'public let publicSuffixListSnapshot: String = """\n',
        "\n".join(rules),
        '\n"""\n',
    ]
    return "".join(parts)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--input", help="read this local copy of the list instead of downloading it")
    parser.add_argument("--output", default=DEFAULT_OUTPUT, help="the Swift file to write")
    parser.add_argument(
        "--retrieved-on",
        default=None,
        help="YYYY-MM-DD recorded in the header (default: today, UTC)",
    )
    args = parser.parse_args()

    retrieved = args.retrieved_on or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    if not re.match(r"^\d{4}-\d{2}-\d{2}$", retrieved):
        fail("--retrieved-on must be YYYY-MM-DD")

    if args.input:
        with open(args.input, "r", encoding="utf-8") as handle:
            text = handle.read()
    else:
        text = download()

    version, commit, counts, rules = convert(text)
    output = render(version, commit, counts, rules, retrieved)
    path = os.path.abspath(args.output)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(output)
    sys.stdout.write(
        "wrote %s: version %s, %d ICANN and %d private rules, %d bytes\n"
        % (path, version, counts["icann"], counts["private"], len(output.encode("utf-8")))
    )


if __name__ == "__main__":
    main()
