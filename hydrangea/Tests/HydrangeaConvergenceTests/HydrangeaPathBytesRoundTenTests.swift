import Foundation
import Testing

@testable import HydrangeaProtocol

/// h3-sdk-fix-10 (TW-S6i-3b, H3-D236): the two decompositions the macOS kernel applies and Foundation's NFD lacks
/// (facts4 A4: U+105C9 -> U+105D2 U+0307 and U+105E4 -> U+105DA U+0307), as the name fold of the package
/// (`HydrangeaPathBytes.fold`) now takes them. Every name with the two letters is built from scalar values, never pasted.
@Suite("Host git (SDK): round ten, the name fold", .serialized)
struct HydrangeaPathBytesRoundTenTests {
    /// A string of the given scalar values.
    private static func r10Text(_ values: [UInt32]) -> String {
        values.reduce(into: "") { $0.unicodeScalars.append(Unicode.Scalar($1)!) }
    }

    /// Protects the `case 0x105C9` and `case 0x105E4` lines of `HydrangeaPathBytes.kernelOnlyDecomposition` and their
    /// use in `fold`: the letter and its decomposed spelling fold to one text, alone, inside a name, and with another
    /// mark after the letter (U+0323 sorts before U+0307, which Foundation orders only once the replacement is made
    /// BEFORE its NFD). Fails with the `case 0x105C9` line deleted (the first pair differs on a Foundation whose NFD
    /// lacks the letter: the macOS build; the table pin below fails on every platform).
    @Test(.timeLimit(.minutes(1)))
    func theKernelOnlyDecompositionsFoldAlike() {
        let pairs: [(letter: UInt32, parts: [UInt32])] = [
            (0x105C9, [0x105D2, 0x0307]),
            (0x105E4, [0x105DA, 0x0307]),
        ]
        for pair in pairs {
            let whole = Self.r10Text([pair.letter])
            let spelled = Self.r10Text(pair.parts)
            #expect(HydrangeaPathBytes.fold(whole) == HydrangeaPathBytes.fold(spelled), "U+\(String(pair.letter, radix: 16))")
            #expect(HydrangeaPathBytes.sameFolded(whole, spelled))
            // Inside a name, with ASCII before and after (and a case difference the fold takes anyway).
            let inName = "Rep" + whole + ".TXT"
            let inSpelledName = "rep" + spelled + ".txt"
            #expect(HydrangeaPathBytes.fold(inName) == HydrangeaPathBytes.fold(inSpelledName))
            #expect(HydrangeaPathBytes.foldKey("d/" + inName) == HydrangeaPathBytes.foldKey("d/" + inSpelledName))
            // A mark after the letter: the replacement comes before the NFD, so the marks are ordered together.
            let marked = Self.r10Text([pair.letter, 0x0323])
            let markedSpelled = Self.r10Text([pair.parts[0], 0x0323, 0x0307])
            #expect(HydrangeaPathBytes.fold(marked) == HydrangeaPathBytes.fold(markedSpelled))
        }
    }

    /// The letters next to the two (U+105C8, U+105CA, U+105E3, U+105E5) stay distinct from them and from each other,
    /// and a name with no byte of 0xF0 or more folds as before (`E` + U+0301 is `é`, case folds).
    /// Fails with `case 0x105C9:` in `kernelOnlyDecomposition` widened to `case 0x105C8...0x105CA:` (the neighbours
    /// then fold to the same text as the letter).
    @Test(.timeLimit(.minutes(1)))
    func theNeighboursOfTheTwoLettersKeepDistinctFolds() {
        let letters: [UInt32] = [0x105C8, 0x105C9, 0x105CA, 0x105E3, 0x105E4, 0x105E5]
        let folds = letters.map { HydrangeaPathBytes.fold(Self.r10Text([$0])) }
        #expect(Set(folds).count == letters.count, "\(folds.map { $0.unicodeScalars.map(\.value) })")
        #expect(HydrangeaPathBytes.fold(Self.r10Text([0x105C8])) != HydrangeaPathBytes.fold(Self.r10Text([0x105D2, 0x0307])))
        #expect(HydrangeaPathBytes.fold(Self.r10Text([0x105CA])) != HydrangeaPathBytes.fold(Self.r10Text([0x105D2, 0x0307])))
        // Names with no four-byte scalar fold as they did.
        #expect(HydrangeaPathBytes.fold(Self.r10Text([0x45, 0x301])) == HydrangeaPathBytes.fold(Self.r10Text([0xE9])))
        #expect(HydrangeaPathBytes.fold("README.MD") == "readme.md")
    }

    /// Pins the table of `kernelOnlyDecomposition`: exactly the two scalars of the measurement, with their decomposed
    /// spellings, and no other scalar of Unicode. A scalar added later is a deliberate edit of this test and of the
    /// measurement it cites. Fails with the `case 0x105C9` line deleted (one entry is missing), on every platform.
    @Test(.timeLimit(.minutes(1)))
    func theKernelOnlyDecompositionTableHoldsExactlyTwoEntries() {
        var found: [UInt32: [UInt32]] = [:]
        for value in UInt32(0)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value), let spelled = HydrangeaPathBytes.kernelOnlyDecomposition(scalar) else {
                continue
            }
            found[value] = spelled.unicodeScalars.map(\.value)
        }
        #expect(found == [0x105C9: [0x105D2, 0x0307], 0x105E4: [0x105DA, 0x0307]])
    }
}
