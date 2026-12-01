import Foundation
import Testing

@testable import NucleicCore

// Round 6l, writer 6l-WB (the app's one model of how the Mac's disk folds names, `HostPathBytes.apfsFoldKey`; review
// finding RK1-1 in `h3-6k-review-1.md`; measured facts `h3-int-6f-facts4.md` A4 and A6, `h3-int-6e-facts3.md` §A):
// - dotless i (U+0131) keeps its own key: APFS keeps `i`/`ı` and `I`/`ı` as TWO names (Unicode lists that mapping only as a
//   Turkic special, which the kernel does not apply). Round 6k merged them; `ProjectCloner.compare` asks the key whether a
//   folder is inside the app's control folder, and a user's repository under a look-alike path spelled with `ı` must not
//   count (Delete Project removes an app-owned folder);
// - two canonical decompositions the kernel applies and Foundation's NFD lacks (U+105C9 and U+105E4, Unicode 16) are
//   applied by the app's own table `kernelOnlyDecomposition`, before the fold, so each spelling has one key.
// Every name is written as explicit scalars (`\u{…}`), never as a pasted glyph, so no editor or compiler normalisation can
// change a test's meaning. Failure messages print scalars as hex, never paths. The tests are pure: no folder, no file, no
// process; the paths are strings handed to the comparison with an identity resolver, never opened.
// What the fold relies on, on every platform: Foundation's `decomposedStringWithCanonicalMapping` (already used by the
// fold) and the standard library's per-scalar `lowercaseMapping`/`uppercaseMapping`. The Todhri letters have no case, so
// their keys do not depend on the library's Unicode version; the pair tests assume nothing about whether Foundation's
// decomposition already knows the two letters (see `theKernelOnlyDecompositionsGiveOneKey`).

#if DEBUG && !os(Windows)
@Suite("Host git fold, round 6l", .hostGitTestTrust)
struct HostGitFoldRoundSixLTests {
    /// The scalars of `text` as `U+XXXX` (for failure messages: no glyph, no path).
    private static func hex(_ text: String) -> String {
        text.unicodeScalars.map { scalar -> String in
            let digits = String(scalar.value, radix: 16, uppercase: true)
            return "U+" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits
        }.joined(separator: " ")
    }

    private static func key(_ text: String) -> HostPathBytes.PathKey {
        HostPathBytes.apfsFoldKey(text)
    }

    // MARK: Item 1, dotless i

    /// Dotless i is its own key: different from `i` and from capital `I` (APFS: two names each, measured), kept as its own
    /// bytes; U+0130 (capital I with dot above) is one name with `i` + U+0307 (measured: ONE name) and stays apart from
    /// `I`.
    /// Revert that fails it (row l-dotless-i): HostPathBytes.swift `apfsFoldKey`, the arm
    /// `} else if scalar.value == 0x0131 { bytes.append(contentsOf: [0xC4, 0xB1]) ` removed (the dotless i goes through the
    /// full fold again, `ı` → `I` → `i`): the first three lines, the bytes line and the in-a-name line fail.
    @Test func dotlessIKeepsItsOwnKey() {
        #expect(Self.key("i") != Self.key("\u{131}"), "i / dotless i")
        #expect(Self.key("I") != Self.key("\u{131}"), "capital I / dotless i")
        #expect(Self.key("\u{131}") != Self.key("\u{130}"), "dotless i / dotted capital I")
        // Its own bytes: the UTF-8 of U+0131, not an `i`.
        #expect(Self.key("\u{131}").bytes == [0xC4, 0xB1])
        #expect(Self.key("\u{131}").bytes == Array("\u{131}".utf8))
        // In a longer name, in another case around it, on either side.
        #expect(Self.key("nucle\u{131}c") != Self.key("NUCLEIC"))
        #expect(Self.key("NUCLE\u{131}C") != Self.key("nucleic"))
        #expect(Self.key("pre-\u{131}-post") != Self.key("PRE-I-POST"))
        // The same letter is the same key, whatever the case around it.
        #expect(Self.key("nucle\u{131}c") == Self.key("NUCLE\u{131}C"))
        // U+0130 is ONE name with `i` + U+0307 (measured), in either case; and apart from `I` and from `i`.
        #expect(Self.key("\u{130}") == Self.key("i\u{307}"), "U+0130 / i U+0307")
        #expect(Self.key("\u{130}") == Self.key("I\u{307}"), "U+0130 / I U+0307")
        #expect(Self.key("\u{130}") != Self.key("I"), "U+0130 / I")
        #expect(Self.key("\u{130}") != Self.key("i"), "U+0130 / i")
        // Next to a combining mark the dotless i stays itself (the mark does not turn it into an `i`).
        #expect(Self.key("\u{131}\u{307}") != Self.key("i\u{307}"))
        #expect(Self.key("\u{131}\u{307}") != Self.key("\u{130}"))
        // The ASCII keys are unchanged.
        #expect(Self.key("Index").bytes == Array("index".utf8))
    }

    /// The danger RK1-1 found: a user's folder spelled with a dotless i where the app's control folder has an `i` is NOT
    /// inside the control folder (the question `ProjectCloner.compare` asks the key, whose "yes" lets Delete Project remove
    /// the folder), and the other way round; the same spelling, and other letter cases of it, still are inside. Also through
    /// the trust snapshot's containment question.
    /// Revert that fails it (row l-dotless-i): the same arm of `apfsFoldKey` removed: the look-alike rows say "inside".
    @Test func aFolderWithADotlessILookAlikeIsNotInsideTheControlFolder() {
        let base = "/Users/u-6l/.nucleic/control"
        let lookAlike = "/Users/u-6l/.nucle\u{131}c/control"
        func inside(_ path: String, _ controlBase: String) -> Bool {
            ProjectControlCache.evaluate(path: path, controlBase: controlBase, resolve: { $0 })
        }
        // The look-alike below the real control folder's name: not inside, at the folder or below it.
        #expect(!inside(lookAlike, base), "look-alike folder")
        #expect(!inside(lookAlike + "/X", base), "below the look-alike")
        #expect(!inside("/Users/u-6l/.NUCLE\u{131}C/Control/X", base), "look-alike in another letter case")
        // The other way round: a base spelled with the dotless i does not hold the real name.
        #expect(!inside(base + "/X", lookAlike), "real name below a look-alike base")
        // The same spelling, and the same folder in other letter cases, are inside.
        #expect(inside(base + "/X", base))
        #expect(inside("/Users/u-6l/.NUCLEIC/Control/X", base))
        #expect(inside(lookAlike + "/X", lookAlike))
        #expect(inside("/Users/u-6l/.NUCLE\u{131}C/Control/X", lookAlike))
        // Through the snapshot's own question (the root index folds with the same key).
        let snapshot = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6l/.nucleic/control"], exemptCommonDirectories: [])
        #expect(snapshot.isInsideAgentWritableRoot("/Users/u-6l/.NUCLEIC/control/X"))
        #expect(!snapshot.isInsideAgentWritableRoot("/Users/u-6l/.nucle\u{131}c/control/X"))
    }

    // MARK: Item 2, decompositions the kernel applies and Foundation lacks

    /// The two measured one-name pairs of the fold sweep (`h3-int-6f-facts4.md` A4): U+105C9 with U+105D2 U+0307, and U+105E4
    /// with U+105DA U+0307, each alone, inside a longer name, with a mark after it (the marks are put in canonical order
    /// whatever the typed order), and through the trust snapshot's containment question. The letters have no case, so their
    /// key is the UTF-8 of the decomposed spelling.
    /// Revert that fails it (row l-fold-decomp): HostPathBytes.swift `apfsFoldKey`, `for scalar in decomposed(name)
    /// .unicodeScalars` back to `for scalar in name.decomposedStringWithCanonicalMapping.unicodeScalars` (the table lookup
    /// removed): fails on a Foundation whose decomposition lacks the two letters (the build Mac, measured: it keeps them
    /// whole). On a Foundation that already knows them the pair tests pass either way, and the revert that fails is the
    /// next test's (the table's entries removed).
    @Test func theKernelOnlyDecompositionsGiveOneKey() {
        let pairs: [(whole: String, parts: String, note: String)] = [
            ("\u{105C9}", "\u{105D2}\u{307}", "Todhri letter EI"),
            ("\u{105E4}", "\u{105DA}\u{307}", "Todhri letter U"),
        ]
        for pair in pairs {
            let note = "\(pair.note): \(Self.hex(pair.whole)) / \(Self.hex(pair.parts))"
            #expect(Self.key(pair.whole) == Self.key(pair.parts), "\(note)")
            #expect(Self.key(pair.whole).bytes == Array(pair.parts.utf8), "bytes, \(note)")
            // Inside a longer name, in another letter case around it.
            #expect(Self.key("pre-" + pair.whole + "-post") == Self.key("PRE-" + pair.parts + "-POST"), "in a name, \(note)")
            // Two letters of the table in one name, and a table letter first or last.
            #expect(Self.key(pair.whole + pair.whole) == Self.key(pair.parts + pair.parts), "twice, \(note)")
            // A mark after the letter: the marks reach one canonical order (U+0323 has class 220, U+0307 class 230).
            #expect(Self.key(pair.whole + "\u{323}") == Self.key(pair.parts + "\u{323}"), "mark after, \(note)")
            #expect(Self.key(pair.whole + "\u{323}") == Self.key(String(pair.parts.unicodeScalars.first!) + "\u{323}\u{307}"),
                    "marks in canonical order, \(note)")
        }
        // The two letters stay apart from each other (their parts differ).
        #expect(Self.key("\u{105C9}") != Self.key("\u{105E4}"))
        // Through a containment question: a root spelled with the whole letter holds the path spelled with its parts, and
        // the other way round; a neighbour's folder does not.
        let whole = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6l/\u{105C9}"], exemptCommonDirectories: [])
        #expect(whole.isInsideAgentWritableRoot("/Users/u-6l/\u{105D2}\u{307}/B"))
        #expect(!whole.isInsideAgentWritableRoot("/Users/u-6l/\u{105D2}/B"))
        #expect(!whole.isInsideAgentWritableRoot("/Users/u-6l/\u{105CA}/B"))
        let parts = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6l/\u{105DA}\u{307}"], exemptCommonDirectories: [])
        #expect(parts.isInsideAgentWritableRoot("/Users/u-6l/\u{105E4}/B"))
    }

    /// The letters next to the two in the Todhri block keep their own keys (their own UTF-8; they have neither case nor
    /// decomposition), pairwise different and different from the keys of the two pairs. A pin on the table itself: exactly
    /// two entries (the sweep's), each with its measured decomposition, and nothing else (the neighbours, dotless i, ASCII).
    /// Revert that fails it (row l-fold-decomp, second form): HostPathBytes.swift `kernelOnlyDecomposition`, either `case`
    /// line removed: the table lines fail (and on the build Mac the pair test too).
    @Test func theNeighboursKeepTheirOwnKeysAndTheTableHoldsTwoEntries() {
        let neighbours: [UInt32] = [0x105C8, 0x105CA, 0x105E3, 0x105E5]
        var keys: [HostPathBytes.PathKey] = []
        for value in neighbours {
            let scalar = Unicode.Scalar(value)!
            let text = String(Character(scalar))
            #expect(Self.key(text).bytes == Array(text.utf8), "U+\(String(value, radix: 16, uppercase: true))")
            #expect(HostPathBytes.kernelOnlyDecomposition(scalar) == nil, "U+\(String(value, radix: 16, uppercase: true))")
            keys.append(Self.key(text))
        }
        keys.append(Self.key("\u{105C9}"))
        keys.append(Self.key("\u{105E4}"))
        #expect(Set(keys).count == keys.count, "the four neighbours and the two pairs: six different keys")
        // The table, line by line.
        #expect(HostPathBytes.kernelOnlyDecomposition(Unicode.Scalar(UInt32(0x105C9))!)?.unicodeScalars.map(\.value) == [0x105D2, 0x0307])
        #expect(HostPathBytes.kernelOnlyDecomposition(Unicode.Scalar(UInt32(0x105E4))!)?.unicodeScalars.map(\.value) == [0x105DA, 0x0307])
        for value: UInt32 in [0x105D2, 0x105DA, 0x131, 0x130, 0x61, 0x41, 0xDF, 0x1F600] {
            #expect(HostPathBytes.kernelOnlyDecomposition(Unicode.Scalar(value)!) == nil,
                    "U+\(String(value, radix: 16, uppercase: true))")
        }
    }

    /// A name with a four-byte scalar that is not in the table, or none at all, gets the key it got before: ASCII, a name with
    /// an emoji, a canonical equivalence, a full fold next to a table letter (the one extra decomposition still follows a
    /// full-fold change).
    /// Revert that fails it: none (a pin that the table's lookup does not disturb the other keys; it holds with and without
    /// the table).
    @Test func otherNamesKeepTheirKeys() {
        #expect(Self.key("Users/U/.GIT").bytes == Array("users/u/.git".utf8))
        #expect(Self.key("a\u{1F600}b").bytes == Array("a\u{1F600}b".utf8))
        #expect(Self.key("\u{C9}") == Self.key("E\u{301}"))
        #expect(Self.key("\u{DF}\u{105C9}") == Self.key("SS\u{105D2}\u{307}"))
        #expect(Self.key("\u{DF}\u{105C9}\u{E9}") == Self.key("ss\u{105D2}\u{307}E\u{301}"))
    }
}
#endif
