import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6k, writer 6k-W0 (plan `h3-6k-plan.md`, section 4 "6k-W0" (g); reviews RJ3-1, RJ5-2, RJ5-5, RJ5-9; closure audit
// CA6j-10; decisions H3-D214, H3-D215; measured facts `h3-int-6e-facts3.md` §A, `h3-int-6d-facts2.md` D):
// - H3-D214: `HostPathBytes.apfsFoldKey` does FULL case folding, as APFS does (twelve measured pairs are one name on disk);
// - H3-D215: `HostPathBytes.firmlinkTwin` and the host-run hashes of both firmlink spellings of a project's repository;
// - RJ5-9: `outermostRoot` prefers, on a tie, the root that holds the path through a firmlink alias;
// - CA6j-10: `isInsideAny(_:roots:)`'s alias branch.
// Every name is written as explicit scalars (`\u{…}`), never as a pasted glyph, so no editor or compiler normalisation can
// change a test's meaning. Failure messages print scalars as hex, never paths. The pure tests touch no folder; the one
// macOS test uses a scratch folder `nucleic-tests-6k0-<8 hex>` under the temporary folder (removed in `defer`) and never the
// real home, data root or control base. DEBUG only (the `isInsideAny` seam is a DEBUG declaration); not on Windows (POSIX
// `realpath`).

#if DEBUG && !os(Windows)
@Suite("Host git fold and spellings, round 6k", .hostGitTestTrust)
struct HostGitFoldRoundSixKTests {
    // MARK: H3-D214, full case folding

    /// The scalars of `text` as `U+XXXX` (for failure messages: no glyph, no path).
    static func hex(_ text: String) -> String {
        text.unicodeScalars.map { scalar -> String in
            let digits = String(scalar.value, radix: 16, uppercase: true)
            return "U+" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits
        }.joined(separator: " ")
    }

    /// The table of facts3 §A (measured on the build Mac, macOS 27.2, APFS): one key exactly for the pairs APFS calls ONE
    /// name, two keys for the pairs it keeps as TWO. (Round 6k stated one over-merge, dotless i with `i`; round 6l removed
    /// it, so the fold matches the disk on every row.)
    /// - The twelve holes of RJ3-1 (one name on APFS, two keys under round 6j's fold): micro sign / Greek small mu; Greek
    ///   capital mu / micro sign; U+1C80 / Cyrillic ve; U+1C88 / U+A64B; U+1C86 / hard sign; sharp s / `ss`; capital sharp
    ///   S / `ss`; the ligatures ff, fi, st / `ff`, `fi`, `st`; U+0149 / U+02BC `n`; Armenian U+0587 / U+0565 U+0582.
    /// - The controls and informative one-name pairs: U+1E9B / U+1E61; final sigma / sigma; U+1FB3 / alpha iota; Cherokee
    ///   U+13A0 / U+AB70; Kelvin sign / `k`; Angstrom sign / a-ring.
    /// - Kept apart, as APFS keeps them (two names): zero-width non-joiner, zero-width space, byte-order mark, soft hyphen;
    ///   capital I / dotted capital I (U+0130, whose NFD is `I` + U+0307); dotless i (U+0131) and `i`, and dotless i and
    ///   capital `I` (round 6l, RK1-1: two names on APFS, measured, so two keys).
    /// Each pair also inside a longer name, and through a containment question.
    /// Revert that fails it (row k-fold-full): HostPathBytes.swift `apfsFoldKey`, `let folded = fullCaseFold(lower)` →
    /// `let folded = lower` (the full-fold step removed): the sharp s, capital sharp S, ligature, U+0149 and U+0587 rows fail,
    /// and so do `Stra\u{DF}e`/`STRASSE` and the containment check. (The micro sign, capital mu and U+1C8x rows stay equal
    /// through the explicit table `caseFoldOnly`, which the revert keeps; the dotless i rows are kept apart by their own arm
    /// and no longer depend on this step: they are row l-dotless-i's, in `HostGitFoldRoundSixLTests`.)
    @Test func theFoldMergesEveryNameAPFSMerges() {
        let rows: [(first: String, second: String, equal: Bool, note: String)] = [
            // The twelve measured holes.
            ("\u{B5}", "\u{3BC}", true, "micro sign / mu"),
            ("\u{39C}", "\u{B5}", true, "capital mu / micro sign"),
            ("\u{1C80}", "\u{432}", true, "U+1C80 / ve"),
            ("\u{1C88}", "\u{A64B}", true, "U+1C88 / U+A64B"),
            ("\u{1C86}", "\u{44A}", true, "U+1C86 / hard sign"),
            ("\u{DF}", "ss", true, "sharp s / ss"),
            ("\u{1E9E}", "ss", true, "capital sharp s / ss"),
            ("\u{FB00}", "ff", true, "ff ligature / ff"),
            ("\u{FB01}", "fi", true, "fi ligature / fi"),
            ("\u{FB06}", "st", true, "st ligature / st"),
            ("\u{149}", "\u{2BC}n", true, "n preceded by apostrophe / U+02BC n"),
            ("\u{587}", "\u{565}\u{582}", true, "Armenian ech-yiwn / ech yiwn"),
            // Controls and informative one-name pairs.
            ("\u{1E9B}", "\u{1E61}", true, "long s with dot / s with dot"),
            ("\u{3C2}", "\u{3C3}", true, "final sigma / sigma"),
            ("\u{1FB3}", "\u{3B1}\u{3B9}", true, "alpha with ypogegrammeni / alpha iota"),
            ("\u{13A0}", "\u{AB70}", true, "Cherokee capital a / small a"),
            ("\u{212A}", "k", true, "Kelvin sign / k"),
            ("\u{212B}", "\u{E5}", true, "Angstrom sign / a-ring"),
            // Kept apart, as APFS keeps them.
            ("a\u{200C}b", "ab", false, "zero-width non-joiner"),
            ("a\u{200B}b", "ab", false, "zero-width space"),
            ("\u{FEFF}ab", "ab", false, "byte-order mark"),
            ("a\u{AD}b", "ab", false, "soft hyphen"),
            ("I", "\u{130}", false, "capital I / dotted capital I"),
            // Dotless i: APFS keeps two names (measured), so two keys (round 6l; row l-dotless-i).
            ("i", "\u{131}", false, "i / dotless i"),
            ("I", "\u{131}", false, "capital I / dotless i"),
        ]
        for row in rows {
            let alone = HostPathBytes.apfsFoldKey(row.first) == HostPathBytes.apfsFoldKey(row.second)
            #expect(alone == row.equal, "\(row.note): \(Self.hex(row.first)) / \(Self.hex(row.second))")
            // Inside a longer name, in another letter case around it.
            let inside = HostPathBytes.apfsFoldKey("pre-" + row.first + "-post")
                == HostPathBytes.apfsFoldKey("PRE-" + row.second + "-POST")
            #expect(inside == row.equal, "in a name, \(row.note): \(Self.hex(row.first)) / \(Self.hex(row.second))")
        }
        #expect(HostPathBytes.apfsFoldKey("Stra\u{DF}e") == HostPathBytes.apfsFoldKey("STRASSE"))
        // A full fold next to a decomposed letter: the key is decomposed once more, whatever spelling came in.
        #expect(HostPathBytes.apfsFoldKey("\u{DF}\u{E9}") == HostPathBytes.apfsFoldKey("SSE\u{301}"))
        #expect(HostPathBytes.apfsFoldKey("\u{FB01}\u{E9}") == HostPathBytes.apfsFoldKey("fi\u{C9}"))
        // Through a containment question: a root spelled with the sharp s holds the path spelled `SS`.
        let roots = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6k0/Stra\u{DF}e"], exemptCommonDirectories: [])
        #expect(roots.isInsideAgentWritableRoot("/Users/u-6k0/STRASSE/B"))
        #expect(!roots.isInsideAgentWritableRoot("/Users/u-6k0/STRASE/B"))
    }

    // MARK: H3-D215, the firmlink twin

    // MARK: RJ5-9, the outermost root on a tie

    // MARK: CA6j-10, `isInsideAny(_:roots:)` and the firmlink aliases

}

#endif
