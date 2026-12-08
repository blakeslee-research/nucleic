import Foundation
import Testing

@testable import NucleicCore

// H3 fix round 6d: the byte-exact path helpers (`HostPathBytes`), against every row of review 10's experiment tables
// (`.orchestra-notes/h3-review-10-bytes.md`, sections 1a to 1d). Pure: no file system. Each test names the row it pins and
// what a `Character`-level operation got wrong there.

@Suite("Host path bytes")
struct HostPathBytesTests {
    // MARK: 1a, a slash hidden AFTER it (the next name starts with an Extend, ZWJ or SpacingMark code point)

    @Test(arguments: ["\u{301}", "\u{300}", "\u{FE0F}", "\u{1F3FB}", "\u{200D}", "\u{93F}", "\u{36F}", "\u{345}"])
    func slashHiddenAfterIsStillACut(mark: String) {
        let path = "l/" + mark + "x"
        // `String.split(separator: "/")` gives one piece for every one of these (1a).
        #expect(HostPathBytes.components(path) == ["l", mark + "x"])
        #expect(!HostPathBytes.isComponent(path))
        #expect(HostPathBytes.isComponent(mark + "x"))
        #expect(HostPathBytes.lastComponent("/r/" + path) == mark + "x")
        #expect(HostPathBytes.parent("/r/" + path) == "/r/l")
    }

    // MARK: 1a, a slash hidden BEFORE it (the previous name ends with a Prepend code point)

    // MARK: isComponent

    // MARK: 1d, the end-to-end escape of S1-1, and its variants

    // MARK: lexical (1c: `standardizingPath`, `URL.standardized`, `appendingPathComponent`)

    @Test func lexicalRefusesToClimbAboveTheStartAndRefusesNUL() {
        #expect(HostPathBytes.lexical("/..") == nil)
        #expect(HostPathBytes.lexical("/r/../..") == nil)
        #expect(HostPathBytes.lexical("..") == nil)
        #expect(HostPathBytes.lexical("a/../..") == nil)
        #expect(HostPathBytes.lexical("") == nil)
        #expect(HostPathBytes.lexical("/r/a\u{0}/b") == nil)
        #expect(HostPathBytes.lexicalComponents("/..") == nil)
        #expect(HostPathBytes.lexicalComponents("a\u{0}") == nil)
    }

    // MARK: isInside (1a: `hasPrefix` rows)

    @Test func insideByBytes() {
        // `"/r/\u{301}x".hasPrefix("/r/")` is false; the kernel puts it inside `/r`.
        #expect(HostPathBytes.isInside("/r/\u{301}x", root: "/r"))
        #expect(HostPathBytes.isInside("/r/\u{36F}evil", root: "/r"))
        #expect(HostPathBytes.isInside("/r/x\u{D4E}/y", root: "/r"))
        #expect(HostPathBytes.isInside("/r\u{600}/x", root: "/r\u{600}"))
        #expect(!HostPathBytes.isInside("/r\u{600}/x", root: "/r"))
        // `hasPrefix` says inside across normal forms; on ext4 and for git they are two names.
        #expect(!HostPathBytes.isInside("/r/e\u{301}", root: "/r/\u{E9}"))
        #expect(!HostPathBytes.isInside("/r/\u{E9}/x", root: "/r/e\u{301}"))
        #expect(HostPathBytes.isInside("/r/\u{E9}/x", root: "/r/\u{E9}"))
        // Whole components.
        #expect(!HostPathBytes.isInside("/rx", root: "/r"))
        #expect(HostPathBytes.isInside("/r", root: "/r"))
        #expect(HostPathBytes.isInside("/anything", root: "/"))
        #expect(HostPathBytes.isInside("/", root: "/"))
        #expect(!HostPathBytes.isInside("relative", root: "/"))
        // Strict.
        #expect(!HostPathBytes.isStrictlyInside("/r", root: "/r"))
        #expect(HostPathBytes.isStrictlyInside("/r/\u{301}x", root: "/r"))
        #expect(HostPathBytes.isStrictlyInside("/a", root: "/"))
        #expect(!HostPathBytes.isStrictlyInside("/", root: "/"))
    }

    // MARK: same and PathKey (1a: `==`, `Set`, `Dictionary` merge NFC and NFD)

    // MARK: Operands and NUL

    // MARK: Kernel bytes (1c: `fileSystemRepresentation` and `URL.path` decompose on Darwin)

    // MARK: 1b, protected names as APFS folds them

    // MARK: git's `-z` output (review 10, S2-10 and 1c's invalid UTF-8 rows)

    // MARK: Ordinary non-ASCII names work as they always did

}
