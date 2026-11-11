# HydrangeaPublicSuffixData

This directory is one SwiftPM target that holds a snapshot of the
[Public Suffix List](https://publicsuffix.org/) and nothing else. It has no
dependencies and no logic: one public constant, `publicSuffixListSnapshot`,
holds the rules as a single multi-line string. The parser and the
`registrableDomain` logic live in a different target, `HydrangeaVault`, which
depends on this one.

## Licence

The Public Suffix List is licensed under the
[Mozilla Public License 2.0](https://mozilla.org/MPL/2.0/); the full text is in
`LICENSE` in this directory. `PublicSuffixListSnapshot.swift` is a derivative of
that list and stays under MPL-2.0.

The directory is kept separate from every other source so that it can be
published on its own, in its own repository, without exposing any other code.
Nothing else in this repository is covered by the MPL.

## Source

- URL: `https://publicsuffix.org/list/public_suffix_list.dat`
- The retrieval date, the list's own `VERSION` and `COMMIT` lines, and the rule
  counts are in the header of `PublicSuffixListSnapshot.swift`.
- Changes from the upstream file: comments and blank lines are removed except
  the four section markers (`// ===BEGIN ICANN DOMAINS===` and its three
  siblings); internationalized rules are converted to A-labels (IDNA 2008
  punycode). Rule order is unchanged.

## Regenerating

```sh
pip install idna
python3 hydrangea/scripts/generate-psl-snapshot.py
```

The script downloads the list, converts it and rewrites
`PublicSuffixListSnapshot.swift`. The same input list and the same
`--retrieved-on` date produce the same bytes. Use `--input <file>` to convert a
local copy instead of downloading. Do not edit the snapshot by hand.

## Package.swift

`LICENSE` and `README.md` are not Swift sources. Exclude them from the target:

```swift
.target(
    name: "HydrangeaPublicSuffixData",
    path: "Sources/HydrangeaPublicSuffixData",
    exclude: ["LICENSE", "README.md"]
)
```
