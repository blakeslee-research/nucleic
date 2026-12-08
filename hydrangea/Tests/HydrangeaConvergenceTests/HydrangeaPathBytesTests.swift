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

    // MARK: 1a: equality and keys

    // MARK: The lexical normaliser (review 10, S2-2)

    // MARK: 1c: NUL, -z output, invalid UTF-8

    // MARK: 1b: case, as a default macOS volume folds it

    // MARK: Log text

}
