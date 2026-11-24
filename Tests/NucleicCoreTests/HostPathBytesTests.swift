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

    @Test(arguments: ["\u{600}", "\u{D4E}", "\u{110BD}", "\u{6DD}", "\u{111C2}"])
    func slashHiddenBeforeIsStillACut(prepend: String) {
        let path = "l" + prepend + "/x"
        #expect(HostPathBytes.components(path) == ["l" + prepend, "x"])
        #expect(!HostPathBytes.isComponent(path))
        #expect(HostPathBytes.isComponent("l" + prepend))
        #expect(HostPathBytes.lastComponent("/r/" + path) == "x")
        #expect(HostPathBytes.parent("/r/" + path) == "/r/l" + prepend)
    }

    /// The rows where the String API already cut correctly (a ZWJ before the slash, Hangul jamo around it) cut the same.
    @Test func slashesTheStringAPIAlreadySawAreCutTheSame() {
        #expect(HostPathBytes.components("l\u{200D}/x") == ["l\u{200D}", "x"])
        #expect(HostPathBytes.components("\u{1100}/\u{1161}") == ["\u{1100}", "\u{1161}"])
    }

    @Test func emptyComponentsAndLeadingAndTrailingSlashes() {
        #expect(HostPathBytes.components("/a/\u{301}b//c/") == ["", "a", "\u{301}b", "", "c", ""])
        #expect(HostPathBytes.components("/a/\u{301}b//c/", omittingEmpty: true) == ["a", "\u{301}b", "c"])
        #expect(HostPathBytes.components("") == [""])
        #expect(HostPathBytes.components("", omittingEmpty: true) == [])
        #expect(HostPathBytes.components("/") == ["", ""])
        #expect(HostPathBytes.components(bytes: [0x61, 0x2F, 0xFF]) == [[0x61], [0xFF]])
    }

    // MARK: isComponent

    @Test func oneUsableComponent() {
        for refused in ["", ".", "..", "a/b", "l/\u{301}x", "l\u{600}/x", "l/\u{200D}x", "x\u{0}\u{301}", "a\u{0}", "/"] {
            #expect(!HostPathBytes.isComponent(refused), "\(Array(refused.utf8))")
        }
        // The kernel takes these as names too (1a: `"." == ".\u{301}"` is false, consistent).
        for accepted in [".\u{301}", "..\u{301}", "...", ".git", "caf\u{E9}", "cafe\u{301}", "\u{301}x", "x\u{600}"] {
            #expect(HostPathBytes.isComponent(accepted), "\(Array(accepted.utf8))")
        }
        #expect(!HostPathBytes.isComponent(bytes: [0x2E, 0x2E]))
        #expect(HostPathBytes.isComponent(bytes: [0x61, 0xFF]))
    }

    // MARK: 1d, the end-to-end escape of S1-1, and its variants

    @Test func hiddenParentStepsAreNotPlainRelative() {
        let hidden = "../\u{301}q\u{600}/.."
        // Its bytes, as review 10 gives them.
        #expect(Array(hidden.utf8) == [0x2E, 0x2E, 0x2F, 0xCC, 0x81, 0x71, 0xD8, 0x80, 0x2F, 0x2E, 0x2E])
        let input = "sessions/" + hidden + "/" + hidden + "/" + hidden + "/escaped.jsonl"
        #expect(!HostPathBytes.isPlainRelative(input, minComponents: 2))
        #expect(!HostPathBytes.isPlainRelative("sessions/a\u{600}/../x.jsonl", minComponents: 2))
        #expect(!HostPathBytes.isPlainRelative("sessions/../\u{301}x\u{600}/../y.jsonl", minComponents: 2))
        // Each `hidden` climbs one level in the kernel: three of them below `sessions` end two levels above `.codex`, as
        // review 10 found (`/tmp/h3b/x/escaped.jsonl` for the home `/tmp/h3b/x/home/.codex`).
        #expect(HostPathBytes.lexical("/t/x/home/.codex/" + input) == "/t/x/escaped.jsonl")
        #expect(HostPathBytes.isPlainRelative("sessions/2026/11/19/rollout-1.jsonl", minComponents: 2))
        #expect(!HostPathBytes.isPlainRelative("sessions", minComponents: 2))
        #expect(!HostPathBytes.isPlainRelative("/sessions/x.jsonl"))
        #expect(!HostPathBytes.isPlainRelative("sessions//x.jsonl"))
        #expect(!HostPathBytes.isPlainRelative("sessions/x.jsonl/"))
        #expect(!HostPathBytes.isPlainRelative("sessions/./x.jsonl"))
        #expect(!HostPathBytes.isPlainRelative(""))
    }

    // MARK: lexical (1c: `standardizingPath`, `URL.standardized`, `appendingPathComponent`)

    @Test func lexicalCutsAtBytes() {
        // Linux NSString gives `/r/c` here (cut at clusters); Darwin, URL and the kernel give `/r/a/c`.
        #expect(HostPathBytes.lexical("/r/a/\u{301}b/../c") == "/r/a/c")
        #expect(HostPathBytes.lexical("/r/a\u{600}/../c") == "/r/c")
        #expect(HostPathBytes.lexical("/r/a/../../etc") == "/etc")
        #expect(HostPathBytes.lexical("/r/..") == "/")
        #expect(HostPathBytes.lexical("/") == "/")
        #expect(HostPathBytes.lexical("//a//./b/") == "/a/b")
        #expect(HostPathBytes.lexical("a/./b//") == "a/b")
        #expect(HostPathBytes.lexical("a/..") == ".")
        #expect(HostPathBytes.lexical("./a") == "a")
        #expect(HostPathBytes.lexical("/r/..\u{301}/x") == "/r/..\u{301}/x")
        #expect(HostPathBytes.lexicalComponents("/r/./a/../b") == ["r", "b"])
        #expect(HostPathBytes.lexicalComponents("/") == [])
    }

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

    @Test func componentsBelowARoot() {
        // 1a's `dropFirst` row: cluster counts and UTF-8 counts disagree across normal forms; this compares bytes.
        #expect(HostPathBytes.components(of: "/b/\u{E9}/x", below: "/b") == ["\u{E9}", "x"])
        #expect(HostPathBytes.components(of: "/b/\u{E9}/x", below: "/b/e\u{301}") == nil)
        #expect(HostPathBytes.components(of: "/b/l/\u{301}x", below: "/b") == ["l", "\u{301}x"])
        #expect(HostPathBytes.components(of: "/b", below: "/b") == [])
        #expect(HostPathBytes.components(of: "/a/b", below: "/") == ["a", "b"])
        #expect(HostPathBytes.components(of: "/bx", below: "/b") == nil)
    }

    // MARK: same and PathKey (1a: `==`, `Set`, `Dictionary` merge NFC and NFD)

    @Test func precomposedAndDecomposedAreDifferentKeys() {
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        #expect(composed == decomposed)                       // what `String` says
        #expect(!HostPathBytes.same(composed, decomposed))    // what the bytes say
        #expect(HostPathBytes.same(composed, "caf\u{E9}"))
        #expect(HostPathBytes.same(nil as String?, nil as String?))
        #expect(!HostPathBytes.same("a" as String?, nil as String?))
        let keys: Set<HostPathBytes.PathKey> = [HostPathBytes.PathKey(composed), HostPathBytes.PathKey(decomposed)]
        #expect(keys.count == 2)
        var table: [HostPathBytes.PathKey: Int] = [HostPathBytes.PathKey(composed): 1]
        #expect(table[HostPathBytes.PathKey(decomposed)] == nil)
        table[HostPathBytes.PathKey(decomposed)] = 2
        #expect(table.count == 2)
        #expect(HostPathBytes.PathKey(composed).string == composed)
        #expect(HostPathBytes.PathKey(bytes: [0x61, 0xFF]).string == nil)
        #expect(HostPathBytes.PathKey("a") < HostPathBytes.PathKey("b"))
    }

    // MARK: Operands and NUL

    @Test func dashAndNUL() {
        #expect(HostPathBytes.startsWithDash("-\u{301}x"))
        #expect(HostPathBytes.startsWithDash("--upload-pack=x"))
        #expect(!HostPathBytes.startsWithDash("\u{2212}x"))
        #expect(!HostPathBytes.startsWithDash("x-"))
        #expect(!HostPathBytes.startsWithDash(""))
        // 1c: `"abc\0def"` has 7 characters, and `withCString`'s strlen is 3.
        let withNUL = "abc\u{0}def"
        #expect(HostPathBytes.containsNUL(withNUL))
        #expect(!HostPathBytes.containsNUL("abc"))
        #expect(HostPathBytes.kernelPath(withNUL) == nil)
        #expect(HostPathBytes.withKernelPath(withNUL) { _ in 1 } == nil)
    }

    // MARK: Kernel bytes (1c: `fileSystemRepresentation` and `URL.path` decompose on Darwin)

    @Test func kernelBytesAreTheStringsOwnUTF8() {
        let expected: [CChar] = [0x2F, 0x72, 0x2F, 0xC3, 0xA9, 0x00].map { CChar(bitPattern: $0) }
        #expect(HostPathBytes.kernelPath("/r/\u{E9}") == expected)
        let decomposed: [CChar] = [0x2F, 0x72, 0x2F, 0x65, 0xCC, 0x81, 0x00].map { CChar(bitPattern: $0) }
        #expect(HostPathBytes.kernelPath("/r/e\u{301}") == decomposed)
        // What a C call sees: the bytes up to the first NUL.
        let seen = HostPathBytes.withKernelPath("/r/\u{E9}") { pointer -> [UInt8] in
            var bytes: [UInt8] = []
            var offset = 0
            while pointer[offset] != 0 {
                bytes.append(UInt8(bitPattern: pointer[offset]))
                offset += 1
            }
            return bytes
        }
        #expect(seen == [0x2F, 0x72, 0x2F, 0xC3, 0xA9])
    }

    // MARK: 1b, protected names as APFS folds them

    @Test func protectedNamesFoldAsAPFSDoes() {
        // Same entry on APFS.
        #expect(HostPathBytes.isProtectedName(".GIT", ".git"))
        #expect(HostPathBytes.isProtectedName(".git", ".git"))
        #expect(HostPathBytes.isProtectedName("HOOK\u{17F}", "hooks"))
        #expect(HostPathBytes.isProtectedName("hook\u{17F}", "hooks"))
        #expect(HostPathBytes.isProtectedName("OBJECTS", "objects"))
        #expect(HostPathBytes.isProtectedName("object\u{17F}", "objects"))
        #expect(HostPathBytes.isProtectedName("I", "i"))
        #expect(HostPathBytes.isProtectedName("\u{212A}", "k"))
        #expect(HostPathBytes.isProtectedName("\u{212A}eys", "keys"))
        #expect(HostPathBytes.isProtectedName(".NUCLEIC", ".nucleic"))
        #expect(HostPathBytes.isProtectedName("Config", "config"))
        #expect(HostPathBytes.isProtectedName("worktree\u{17F}", "worktrees"))
        // A different entry on APFS.
        #expect(!HostPathBytes.isProtectedName(".G\u{130}T", ".git"))
        #expect(!HostPathBytes.isProtectedName(".g\u{131}t", ".git"))
        #expect(!HostPathBytes.isProtectedName(".g\u{200C}it", ".git"))
        #expect(!HostPathBytes.isProtectedName(".git\u{FEFF}", ".git"))
        #expect(!HostPathBytes.isProtectedName("objec\u{FB06}", "objects"))
        #expect(!HostPathBytes.isProtectedName("hooks\u{301}", "hooks"))
        #expect(!HostPathBytes.isProtectedName("hook", "hooks"))
        #expect(!HostPathBytes.isProtectedName("hookss", "hooks"))
        #expect(!HostPathBytes.isProtectedName("\u{FF48}ooks", "hooks"))   // fullwidth h
        #expect(!HostPathBytes.isProtectedName(bytes: [0x68, 0xFF], "h"))
        #expect(HostPathBytes.isProtectedName(bytes: Array("HOOKS".utf8), "hooks"))
        // A non-ASCII protected name matches only its own bytes.
        #expect(HostPathBytes.isProtectedName("caf\u{E9}", "caf\u{E9}"))
        #expect(!HostPathBytes.isProtectedName("cafe\u{301}", "caf\u{E9}"))
    }

    @Test func foldKeyMergesWhatAPFSMerges() {
        #expect(HostPathBytes.apfsFoldKey("Projects") == HostPathBytes.apfsFoldKey("project\u{17F}"))
        #expect(HostPathBytes.apfsFoldKey("\u{E9}") == HostPathBytes.apfsFoldKey("E\u{301}"))
        #expect(HostPathBytes.apfsFoldKey("\u{212A}") == HostPathBytes.apfsFoldKey("k"))
        #expect(HostPathBytes.apfsFoldKey("/Users/U/.GIT") == HostPathBytes.apfsFoldKey("/users/u/.git"))
        #expect(HostPathBytes.apfsFoldKey("a") != HostPathBytes.apfsFoldKey("b"))
        #expect(HostPathBytes.apfsFoldKey(".g\u{200C}it") != HostPathBytes.apfsFoldKey(".git"))
        // A slash stays a slash.
        #expect(HostPathBytes.apfsFoldKey("l/\u{301}x").bytes.filter { $0 == 0x2F }.count == 1)
    }

    // MARK: git's `-z` output (review 10, S2-10 and 1c's invalid UTF-8 rows)

    @Test func zOutputIsCutAtNULBytes() {
        // `String.split(separator: "\0")` merges a name that starts with a mark into the NUL before it.
        let output: [UInt8] = Array("a".utf8) + [0] + Array("\u{301}b".utf8) + [0]
        #expect(HostPathBytes.splitAtNUL(output) == [Array("a".utf8), Array("\u{301}b".utf8)])
        #expect(HostPathBytes.names(of: output) == ["a", "\u{301}b"])
        #expect(HostPathBytes.names(of: Data("a\u{0}b\u{0}".utf8)) == ["a", "b"])
        // No final NUL: the last record still counts; an empty field between two NULs is kept.
        #expect(HostPathBytes.splitAtNUL(Array("a\u{0}\u{0}b".utf8)) == [[0x61], [], [0x62]])
        #expect(HostPathBytes.splitAtNUL([UInt8]()) == [])
        #expect(HostPathBytes.splitAtNUL([0]) == [[]])
    }

    @Test func invalidUTF8InZOutputStaysBytes() {
        // `String(decoding:)` turns both into `a\u{FFFD}b`, one string for two names (1c).
        let output: [UInt8] = [0x61, 0xFF, 0x62, 0, 0x61, 0xFE, 0x62, 0, 0x63, 0]
        let pieces = HostPathBytes.pieces(of: output)
        #expect(pieces == [.bytes([0x61, 0xFF, 0x62]), .bytes([0x61, 0xFE, 0x62]), .text("c")])
        #expect(pieces[0] != pieces[1])
        #expect(pieces[2].string == "c")
        #expect(pieces[0].string == nil)
        #expect(HostPathBytes.names(of: output) == nil)
        // A real U+FFFD in a name is valid UTF-8 and stays text.
        #expect(HostPathBytes.pieces(of: Array("a\u{FFFD}".utf8)) == [.text("a\u{FFFD}")])
        // Overlong, surrogate, cut short.
        #expect(HostPathBytes.validUTF8([0xC0, 0xAF]) == nil)
        #expect(HostPathBytes.validUTF8([0xED, 0xA0, 0x80]) == nil)
        #expect(HostPathBytes.validUTF8([0xE2, 0x82]) == nil)
        #expect(HostPathBytes.validUTF8([0xE2, 0x82, 0xAC]) == "\u{20AC}")
    }

    // MARK: Ordinary non-ASCII names work as they always did

    @Test func ordinaryNonASCIINamesWorkNormally() {
        let path = "/Users/\u{E9}l\u{E8}ve/\u{65E5}\u{672C}\u{8A9E}/\u{444}\u{430}\u{439}\u{43B}.txt"
        #expect(HostPathBytes.components(path, omittingEmpty: true)
            == ["Users", "\u{E9}l\u{E8}ve", "\u{65E5}\u{672C}\u{8A9E}", "\u{444}\u{430}\u{439}\u{43B}.txt"])
        #expect(HostPathBytes.lexical(path) == path)
        #expect(HostPathBytes.lexical(path + "/../x") == "/Users/\u{E9}l\u{E8}ve/\u{65E5}\u{672C}\u{8A9E}/x")
        #expect(HostPathBytes.isInside(path, root: "/Users/\u{E9}l\u{E8}ve"))
        #expect(HostPathBytes.lastComponent(path) == "\u{444}\u{430}\u{439}\u{43B}.txt")
        #expect(HostPathBytes.parent(path) == "/Users/\u{E9}l\u{E8}ve/\u{65E5}\u{672C}\u{8A9E}")
        #expect(HostPathBytes.isComponent("\u{1F600} notes"))
        #expect(HostPathBytes.isPlainRelative("\u{E9}t\u{E9}/caf\u{E9}.md", minComponents: 2))
        #expect(HostPathBytes.names(of: Array(path.utf8) + [0]) == [path])
    }

    @Test func parentAndLastComponentEdges() {
        #expect(HostPathBytes.parent("/") == nil)
        #expect(HostPathBytes.parent("/a") == "/")
        #expect(HostPathBytes.parent("/a/b/") == "/a")
        #expect(HostPathBytes.parent("a/b") == "a")
        #expect(HostPathBytes.parent("a") == nil)
        #expect(HostPathBytes.parent("") == nil)
        #expect(HostPathBytes.lastComponent("/") == "")
        #expect(HostPathBytes.lastComponent("a") == "a")
        #expect(HostPathBytes.lastComponent("/a/b/") == "b")
    }
}
