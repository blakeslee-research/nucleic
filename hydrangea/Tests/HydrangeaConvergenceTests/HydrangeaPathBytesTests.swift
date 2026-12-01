import Foundation
import Testing
import HydrangeaProtocol

/// h3-sdk-fix-4-p1: the package's byte-exact path helpers (`HydrangeaPathBytes`, HydrangeaProtocol) against every row of
/// the experiment table of `h3-review-10-bytes.md` (section 1). Each row's input is one the `Character`-level API gets
/// wrong; the helper must answer as the kernel does (bytes, cut at 0x2F) or, for `fold`, as a default macOS volume
/// compares names. All of these fail on the code before this round: the helper did not exist.
@Suite("HydrangeaPathBytes: paths as the kernel sees them (H3)")
struct HydrangeaPathBytesTests {
    // MARK: 1a: a `/` hidden in a grapheme cluster, both forms

    /// After the slash: Extend (U+0301, U+0300), a variation selector (U+FE0F), a skin tone (U+1F3FB), ZWJ (U+200D),
    /// a SpacingMark (U+093F). Before the slash: Prepend (U+0600, U+0D4E, U+110BD). ZWJ before `/` and Hangul: the
    /// rows where `split` already agreed. Every one is TWO components at bytes.
    @Test func everyHiddenSlashIsACut() {
        let rows: [String] = [
            "l/\u{301}x", "l/\u{300}x", "l/\u{FE0F}x", "l/\u{1F3FB}x", "l/\u{200D}x", "l/\u{93F}x",
            "l\u{600}/x", "l\u{D4E}/x", "l\u{110BD}/x", "l\u{200D}/x", "\u{1100}/\u{1161}",
        ]
        for path in rows {
            #expect(HydrangeaPathBytes.components(path).count == 2, "\(path.debugDescription)")
            #expect(HydrangeaPathBytes.nonEmptyComponents(path).count == 2, "\(path.debugDescription)")
            #expect(!HydrangeaPathBytes.isComponent(path), "\(path.debugDescription)")
        }
        // The two forms the review names, with what `Character` splitting would have said.
        #expect("l/\u{301}x".split(separator: "/").count == 1)
        #expect(HydrangeaPathBytes.components("l/\u{301}x") == ["l", "\u{301}x"])
        #expect("l\u{600}/x".split(separator: "/").count == 1)
        #expect(HydrangeaPathBytes.components("l\u{600}/x") == ["l\u{600}", "x"])
        #expect(HydrangeaPathBytes.lastComponent("a/\u{301}x") == "\u{301}x")
        #expect(HydrangeaPathBytes.parent("r/a\u{600}/x") == "r/a\u{600}")
        #expect(HydrangeaPathBytes.ancestors("a\u{600}/b/\u{301}c") == ["a\u{600}", "a\u{600}/b"])
    }

    /// Empty pieces are kept by `components`, dropped by `nonEmptyComponents`.
    @Test func emptyPiecesAreKeptOrDroppedOnPurpose() {
        #expect(HydrangeaPathBytes.components("a//b/") == ["a", "", "b", ""])
        #expect(HydrangeaPathBytes.nonEmptyComponents("/a//b/") == ["a", "b"])
        #expect(HydrangeaPathBytes.components(Array("a/b".utf8)) == [Array("a".utf8), Array("b".utf8)])
        #expect(HydrangeaPathBytes.parent("/a") == "/")
        #expect(HydrangeaPathBytes.parent("a") == nil)
        #expect(HydrangeaPathBytes.lastComponent("a/b/") == "b")
    }

    // MARK: 1a: prefixes, containment

    /// `"/r/\u{301}x".hasPrefix("/r/")` is false for `String`; the kernel puts it inside `/r`. Across normal forms
    /// `hasPrefix` says inside; bytes say not. A sibling sharing the root's first letters is not inside.
    @Test func insideIsDecidedOnBytes() {
        #expect(!"/r/\u{301}x".hasPrefix("/r/"))
        #expect(HydrangeaPathBytes.isInside("/r/\u{301}x", "/r"))
        #expect(HydrangeaPathBytes.isStrictlyInside("/r/\u{301}x", "/r"))
        #expect(HydrangeaPathBytes.isInside("/r\u{600}/x", "/r\u{600}"))
        #expect("/r/e\u{301}".hasPrefix("/r/\u{E9}"))
        #expect(!HydrangeaPathBytes.isInside("/r/e\u{301}", "/r/\u{E9}"))
        #expect(!HydrangeaPathBytes.isInside("/r/\u{E9}/x", "/r/e\u{301}"))
        #expect(!HydrangeaPathBytes.isInside("/rx", "/r"))
        #expect(HydrangeaPathBytes.isInside("/r", "/r"))
        #expect(!HydrangeaPathBytes.isStrictlyInside("/r", "/r"))
        #expect(HydrangeaPathBytes.isInside("/anything", "/"))
        #expect(HydrangeaPathBytes.relative("/r/\u{301}x/y", below: "/r") == "\u{301}x/y")
        #expect(HydrangeaPathBytes.relative("/r", below: "/r") == "")
        #expect(HydrangeaPathBytes.relative("/rx", below: "/r") == nil)
    }

    /// `"/r/.git\u{301}".hasSuffix("/.git")` and friends: the last component by bytes is what it is.
    @Test func lastComponentsAreBytes() {
        #expect(HydrangeaPathBytes.lastComponent("/r/.git\u{301}") == ".git\u{301}")
        #expect(HydrangeaPathBytes.lastComponent("/r/\u{301}.git") == "\u{301}.git")
        #expect(HydrangeaPathBytes.lastComponent("a\u{600}/.git") == ".git")
        #expect(HydrangeaPathBytes.lastComponent("x/\u{301}") == "\u{301}")
    }

    // MARK: 1a: equality and keys

    /// `"\u{E9}" == "e\u{301}"`, one element in a `Set`, found in a `Dictionary`: one name for `String`, two for the
    /// kernel on ext4 and for git. `same` and `PathKey` keep them apart; `equivalentKey` finds the other spelling.
    @Test func canonicallyEquivalentNamesAreTwoKeys() {
        let precomposed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        #expect(precomposed == decomposed)
        #expect(Set([precomposed, decomposed]).count == 1)
        #expect(!HydrangeaPathBytes.same(precomposed, decomposed))
        #expect(HydrangeaPathBytes.PathKey(precomposed) != HydrangeaPathBytes.PathKey(decomposed))
        #expect(Set([HydrangeaPathBytes.PathKey(precomposed), HydrangeaPathBytes.PathKey(decomposed)]).count == 2)
        #expect(HydrangeaPathBytes.PathKey(decomposed).path.utf8.elementsEqual(decomposed.utf8))
        #expect(HydrangeaPathBytes.equivalentKey(decomposed, in: [precomposed, "other"]) == precomposed)
        #expect(HydrangeaPathBytes.equivalentKey(precomposed, in: [precomposed]) == nil)
        #expect(HydrangeaPathBytes.equivalentKey("x", in: [precomposed]) == nil)
        #expect(HydrangeaPathBytes.PathKey("a") < HydrangeaPathBytes.PathKey("b"))
    }

    /// `.` and `..` with a mark are names of their own, for the kernel and here.
    @Test func dotsWithAMarkAreNames() {
        #expect(!HydrangeaPathBytes.isComponent("."))
        #expect(!HydrangeaPathBytes.isComponent(".."))
        #expect(HydrangeaPathBytes.isComponent(".\u{301}"))
        #expect(HydrangeaPathBytes.isComponent("..\u{301}"))
        #expect(!HydrangeaPathBytes.isComponent(""))
        #expect(!HydrangeaPathBytes.isComponent("a/b"))
        #expect(HydrangeaPathBytes.isComponent("caf\u{E9}"))
        #expect(HydrangeaPathBytes.isComponent(Array("ok".utf8)))
    }

    // MARK: The lexical normaliser (review 10, S2-2)

    /// `a/\u{301}b/..` pops ONE kernel component (`\u{301}b`), not two; `../\u{301}q\u{600}/..` climbs once and is
    /// refused at the start; NUL is refused.
    @Test func theLexicalFormCutsAtBytesAndNeverClimbsAboveItsStart() {
        #expect(HydrangeaPathBytes.lexical("/r/a/\u{301}b/../c") == "/r/a/c")
        #expect(HydrangeaPathBytes.lexical("a/\u{301}b/../c") == "a/c")
        #expect(HydrangeaPathBytes.lexical("../\u{301}q\u{600}/..") == nil)
        // Byte cuts: `sessions`, `..`, `\u{301}q\u{600}`, `..`, `x` stays below its start.
        #expect(HydrangeaPathBytes.lexical("sessions/../\u{301}q\u{600}/../x") == "x")
        #expect(HydrangeaPathBytes.lexical("sessions/../../\u{301}q") == nil)
        #expect(HydrangeaPathBytes.lexical("/..") == nil)
        #expect(HydrangeaPathBytes.lexical("/a/./b//c/") == "/a/b/c")
        #expect(HydrangeaPathBytes.lexical("/") == "/")
        #expect(HydrangeaPathBytes.lexical("a/..") == "")
        #expect(HydrangeaPathBytes.lexical("a\u{0}b") == nil)
    }

    // MARK: 1c: NUL, -z output, invalid UTF-8

    /// `"abc\u{0}def"`: seven `Character`s, three bytes for `withCString`. The NUL test is on bytes.
    @Test func aNulIsSeen() {
        #expect(HydrangeaPathBytes.containsNUL("abc\u{0}def"))
        #expect(!HydrangeaPathBytes.containsNUL("abc"))
        #expect(!HydrangeaPathBytes.isComponent("a\u{0}b"))
        #expect(HydrangeaPathBytes.startsWithDash("-\u{301}x"))
        #expect(!HydrangeaPathBytes.startsWithDash("x-"))
    }

    /// git's `-z` output cut at NUL bytes: a name starting with a combining mark is not merged into the NUL before it
    /// (review 10 S2-10), and a name that is not UTF-8 comes back as its BYTES (never U+FFFD); `string` says it is
    /// not UTF-8, and two such names stay two.
    @Test func zOutputIsCutAtNulBytesAndInvalidNamesStayBytes() {
        let output = Array("a\u{0}\u{301}b\u{0}".utf8) + [0x61, 0xFF] + [0x00] + [0x61, 0xFE] + [0x00]
        let pieces = HydrangeaPathBytes.split(output)
        #expect(pieces.count == 4)
        #expect(pieces[0] == Array("a".utf8))
        #expect(pieces[1] == Array("\u{301}b".utf8))
        #expect(pieces[2] == [0x61, 0xFF])
        #expect(pieces[3] == [0x61, 0xFE])
        #expect(HydrangeaPathBytes.string(pieces[1]) == "\u{301}b")
        #expect(HydrangeaPathBytes.string(pieces[2]) == nil)
        #expect(HydrangeaPathBytes.string(pieces[3]) == nil)
        #expect(pieces[2] != pieces[3])
        // What `String(decoding:)` would have done: two names, one string.
        #expect(String(decoding: pieces[2], as: UTF8.self) == String(decoding: pieces[3], as: UTF8.self))
        // A literal U+FFFD in a valid name is a name like any other.
        #expect(HydrangeaPathBytes.string(Array("a\u{FFFD}".utf8)) == "a\u{FFFD}")
        #expect(HydrangeaPathBytes.split(Array("x\u{0}\u{0}y".utf8)) == [Array("x".utf8), Array("y".utf8)])
    }

    // MARK: 1b: case, as a default macOS volume folds it

    /// APFS takes `hookſ` for `hooks` and the Kelvin sign for `k`, which `lowercased()` misses (ſ) or catches (K);
    /// a precomposed and a decomposed letter are one entry; HFS+ ignores its code points. The Turkic dotted and
    /// dotless i are NOT `i` (APFS keeps them apart), and `fold` does not merge them with it either.
    @Test func foldMatchesWhatAFoldingVolumeTakesForTheSameName() {
        #expect("HOOK\u{17F}".lowercased() != "hooks")
        #expect(HydrangeaPathBytes.sameFolded("HOOK\u{17F}", "hooks"))
        #expect(HydrangeaPathBytes.sameFolded("\u{212A}", "k"))
        #expect(HydrangeaPathBytes.sameFolded("My\u{212A}it", "mykit"))
        #expect(HydrangeaPathBytes.sameFolded(".GIT", ".git"))
        #expect(HydrangeaPathBytes.sameFolded("caf\u{E9}", "CAFE\u{301}"))
        #expect(HydrangeaPathBytes.sameFolded(".g\u{200C}it", ".git"))
        #expect(!HydrangeaPathBytes.sameFolded(".g\u{131}t", ".git"))
        #expect(!HydrangeaPathBytes.sameFolded("objects", "object"))
        // Ordinary non-ASCII names work as names.
        #expect(HydrangeaPathBytes.sameFolded("Пример", "пример"))
        #expect(HydrangeaPathBytes.isComponent("Пример"))
        #expect(HydrangeaPathBytes.components("日本/語") == ["日本", "語"])
    }

    // MARK: Log text

    /// A peer's or an agent's text in a log line: control and format characters escaped (a newline cannot forge a
    /// line, ESC cannot drive a terminal), bounded, and the overflow counted.
    @Test func printableEscapesAndBounds() {
        #expect(HydrangeaPathBytes.printable("a\nb") == "a\\u{A}b")
        #expect(HydrangeaPathBytes.printable("\u{1B}[2J") == "\\u{1B}[2J")
        #expect(HydrangeaPathBytes.printable("x\u{202E}y") == "x\\u{202E}y")
        #expect(HydrangeaPathBytes.printable("a\\b") == "a\\\\b")
        #expect(HydrangeaPathBytes.printable("caf\u{E9}/ok.txt") == "caf\u{E9}/ok.txt")
        let long = String(repeating: "x", count: 130)
        #expect(HydrangeaPathBytes.printable(long, limit: 120) == String(repeating: "x", count: 120) + "…(+10 more)")
        #expect(!HydrangeaPathBytes.printable(String(repeating: "\n", count: 500)).contains("\n"))
    }
}
