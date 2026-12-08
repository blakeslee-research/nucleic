// Part K0 of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.14 and 5.3 K0): the index parser and
// git's path check. Suite 1 is pure: crafted index files built here as bytes go in, a verdict comes out. Suite 2 parses
// index files written by real git in a throwaway repository (run directly through `Process`, never through the app's
// runner). Both suites need part K0's own code only.
import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

// MARK: - Suite 1: crafted bytes (part K0 only)

@Suite("Git index file: crafted bytes (part K0 only)")
struct GitIndexFileTests {
    @Test func refusesDotGitSpellings() {
        let refused = [
            ".git", ".git/x", ".GIT/x", ".Git/config", "a/.git/x", ".git /x", ".git./x", ".git . /x",
            "git~1/x", "GIT~1/x", ".git::$INDEX_ALLOCATION/x", ".git:stream",
            ".g\u{200C}it/x", "\u{200E}.git/x", ".gi\u{FEFF}t/x", ".GIT\u{200D}/x",
        ]
        for name in refused {
            #expect(!GitIndexFile.isAllowedName(Array(name.utf8), sparseDirectory: false), "\(name)")
        }
        let allowed = [".gitignore", ".github/workflows/x.yml", "a/.gitkeep", "git~5/x", "gitx/y", "x.git", ".gitmodules"]
        for name in allowed {
            #expect(GitIndexFile.isAllowedName(Array(name.utf8), sparseDirectory: false), "\(name)")
        }
        // Through the parser: one such name refuses the whole index with `entry-name`.
        let index = CraftedIndex(entries: [CraftedEntry(".GIT/config"), CraftedEntry("README.md")])
        #expect(GitIndexFile.checked(index.bytes(), format: .sha1) == .failure(.entryName))
        // `.gitmodules` as a link, in any spelling; as a regular file it is fine.
        for spelling in [".gitmodules", ".GITMODULES", ".gitmodules ", "gitmod~1", "gi7eba~9", ".g\u{200C}itmodules"] {
            let link = CraftedIndex(entries: [CraftedEntry(spelling, mode: 0o120000)])
            #expect(GitIndexFile.checked(link.bytes(), format: .sha1) == .failure(.entryName), "\(spelling)")
        }
        let regular = CraftedIndex(entries: [CraftedEntry(".gitmodules")])
        #expect(isSuccess(GitIndexFile.checked(regular.bytes(), format: .sha1)))
    }

    @Test func refusesLeadingSlashEmptyComponentAndBackslash() {
        let refused = ["", "/a", "a//b", "a/", "a\\b", "\\", ".", "..", "./a", "a/./b", "a/../b", "../secret/id_key", "a/.."]
        for name in refused {
            #expect(!GitIndexFile.isAllowedName(Array(name.utf8), sparseDirectory: false), "\(name)")
        }
        for name in ["a", "a/b", "a.b/c", "a/...b", "-x", "dir with space/f", "caf\u{E9}"] {
            #expect(GitIndexFile.isAllowedName(Array(name.utf8), sparseDirectory: false), "\(name)")
        }
        #if !os(Windows)
        // A name of three periods is ordinary on APFS and ext4; git refuses it on Windows only.
        #expect(GitIndexFile.isAllowedName(Array("...".utf8), sparseDirectory: false))
        #endif
        // A sparse directory entry may end in one "/", and is otherwise checked like any name.
        #expect(GitIndexFile.isAllowedName(Array("dir/".utf8), sparseDirectory: true))
        #expect(GitIndexFile.isAllowedName(Array("dir/sub/".utf8), sparseDirectory: true))
        #expect(!GitIndexFile.isAllowedName(Array("dir//".utf8), sparseDirectory: true))
        #expect(!GitIndexFile.isAllowedName(Array("/".utf8), sparseDirectory: true))
        #expect(!GitIndexFile.isAllowedName(Array("../".utf8), sparseDirectory: true))
        #expect(!GitIndexFile.isAllowedName(Array(".git/".utf8), sparseDirectory: true))
        // A NUL inside a name is never allowed.
        #expect(!GitIndexFile.isAllowedName([0x61, 0x00, 0x62], sparseDirectory: false))
    }

    /// Round 6d (delta review 7, F3): launch recovery writes back only a copy `isIntactCopy` accepts: git's trailing hash
    /// over the content in the repository's object format (or the all-zero `index.skipHash` trailer) and the full check.
    /// A flipped byte, a cut file, a name the check refuses, a split index or the other object format are not intact; a
    /// copy with git's optional extensions (`TREE`) is, as it is (nothing is rewritten on that path).
    @Test func intactCopyNeedsGitsTrailerAndTheCheck() {
        let good = CraftedIndex(entries: [CraftedEntry("a.txt"), CraftedEntry("b/c.txt")]).bytes()
        #expect(GitIndexFile.isIntactCopy(good, format: .sha1))
        var flipped = good
        flipped[20] ^= 0x01
        #expect(!GitIndexFile.isIntactCopy(flipped, format: .sha1))
        #expect(!GitIndexFile.isIntactCopy(Array(good.dropLast()), format: .sha1))
        #expect(!GitIndexFile.isIntactCopy([], format: .sha1))
        var skipHash = CraftedIndex(entries: [CraftedEntry("a.txt")])
        skipHash.zeroTrailer = true
        #expect(GitIndexFile.isIntactCopy(skipHash.bytes(), format: .sha1))
        let climbing = CraftedIndex(entries: [CraftedEntry("../secret/id_key")]).bytes()
        #expect(!GitIndexFile.isIntactCopy(climbing, format: .sha1))
        let split = CraftedIndex(
            entries: [CraftedEntry("a.txt")], extensions: [("link", [UInt8](repeating: 0, count: 20))]).bytes()
        #expect(!GitIndexFile.isIntactCopy(split, format: .sha1))
        let sha256 = CraftedIndex(format: .sha256, entries: [CraftedEntry("a.txt")]).bytes()
        #expect(GitIndexFile.isIntactCopy(sha256, format: .sha256))
        #expect(!GitIndexFile.isIntactCopy(sha256, format: .sha1))
        let withTree = CraftedIndex(entries: [CraftedEntry("a.txt")], extensions: [("TREE", [])]).bytes()
        #expect(GitIndexFile.isIntactCopy(withTree, format: .sha1))
    }

    @Test func decodesVersion4PrefixCompression() throws {
        // Version 4 builds each name from the previous one: a climbing name made only by the compression still refuses.
        let honest = CraftedIndex(
            version: 4, entries: ["dir/a.txt", "dir/b.txt", "dir/sub/c.txt", "e.txt"].map { CraftedEntry($0) })
        let file = try #require(success(GitIndexFile.checked(honest.bytes(), format: .sha1)))
        #expect(file.version == 4)
        #expect(file.entryCount == 4)
        let climbing = CraftedIndex(version: 4, entries: [CraftedEntry("abc/.."), CraftedEntry("abc/../secret")])
        #expect(GitIndexFile.checked(climbing.bytes(), format: .sha1) == .failure(.entryName))
        // A strip longer than the previous name is malformed.
        var bytes = CraftedIndex(version: 4, entries: [CraftedEntry("a")]).body()
        let nameOffset = 12 + 40 + 20 + 2
        #expect(bytes[nameOffset] == 0)        // the varint 0 of the first entry
        bytes[nameOffset] = 5
        #expect(GitIndexFile.checked(withTrailer(bytes, .sha1), format: .sha1) == .failure(.format))
    }

    @Test func refusesUnsortedEntries() {
        let unsorted = CraftedIndex(entries: [CraftedEntry("b.txt"), CraftedEntry("a.txt")])
        #expect(GitIndexFile.checked(unsorted.bytes(), format: .sha1) == .failure(.format))
        let duplicate = CraftedIndex(entries: [CraftedEntry("a.txt"), CraftedEntry("a.txt")])
        #expect(GitIndexFile.checked(duplicate.bytes(), format: .sha1) == .failure(.format))
        // Shorter first, then by stage: what git writes for a conflict.
        let conflict = CraftedIndex(entries: [
            CraftedEntry("a"), CraftedEntry("a.txt", stage: 1), CraftedEntry("a.txt", stage: 2),
            CraftedEntry("a.txt", stage: 3), CraftedEntry("b"),
        ])
        #expect(isSuccess(GitIndexFile.checked(conflict.bytes(), format: .sha1)))
        let stagesReversed = CraftedIndex(entries: [CraftedEntry("a.txt", stage: 2), CraftedEntry("a.txt", stage: 1)])
        #expect(GitIndexFile.checked(stagesReversed.bytes(), format: .sha1) == .failure(.format))
        // An unknown mode refuses too.
        let oddMode = CraftedIndex(entries: [CraftedEntry("a.txt", mode: 0o100664)])
        #expect(GitIndexFile.checked(oddMode.bytes(), format: .sha1) == .failure(.format))
    }

    @Test func refusesUnknownRequiredExtension() {
        let entries = [CraftedEntry("a.txt")]
        let unknown = CraftedIndex(entries: entries, extensions: [("abcd", [1, 2, 3])])
        #expect(GitIndexFile.checked(unknown.bytes(), format: .sha1) == .failure(.extensionNotAllowed))
        // git's rule: a first byte outside "A" to "Z" is required.
        let digit = CraftedIndex(entries: entries, extensions: [("1BCD", [])])
        #expect(GitIndexFile.checked(digit.bytes(), format: .sha1) == .failure(.extensionNotAllowed))
        // An unknown optional extension is dropped, not refused.
        let optional = CraftedIndex(entries: entries, extensions: [("ZZZZ", [9])])
        #expect(success(GitIndexFile.checked(optional.bytes(), format: .sha1))?.droppedExtensions == ["ZZZZ"])
    }

    @Test func splitIndexFoundBeforeEntryChecks() {
        // A split index's main file holds replacement records with empty names, unsorted (H3-D66): pass 1 must reach
        // `link` and refuse with `split-index`, not `format` or `entry-name`.
        let split = CraftedIndex(
            entries: [CraftedEntry(""), CraftedEntry("b.txt"), CraftedEntry("")],
            extensions: [("link", [UInt8](repeating: 0xCD, count: 20)), ("TREE", [])])
        #expect(GitIndexFile.checked(split.bytes(), format: .sha1) == .failure(.splitIndex))
        // Without `link`, the same entries refuse in pass 2.
        let plain = CraftedIndex(entries: split.entries)
        #expect(GitIndexFile.checked(plain.bytes(), format: .sha1) == .failure(.entryName))
    }

    @Test func refusesTruncatedFile() {
        let index = CraftedIndex(
            entries: [CraftedEntry("a.txt"), CraftedEntry("b.txt"), CraftedEntry("c/d.txt")],
            extensions: [("TREE", [UInt8](repeating: 7, count: 30))])
        let bytes = index.bytes()
        #expect(isSuccess(GitIndexFile.checked(bytes, format: .sha1)))
        for cut in [1, 7, 19, 21, bytes.count / 2, bytes.count - 12, bytes.count - 4, bytes.count] {
            #expect(GitIndexFile.checked(Array(bytes.dropLast(cut)), format: .sha1) == .failure(.format), "cut \(cut)")
        }
        // The header's count larger than what follows.
        var counted = bytes
        counted[11] = 4
        #expect(GitIndexFile.checked(counted, format: .sha1) == .failure(.format))
        // A version git does not write, and a wrong signature.
        var version = bytes
        version[7] = 5
        #expect(GitIndexFile.checked(version, format: .sha1) == .failure(.format))
        var signature = bytes
        signature[0] = 0x58
        #expect(GitIndexFile.checked(signature, format: .sha1) == .failure(.format))
        // A SHA-1 index read as SHA-256 is inconsistent.
        #expect(!isSuccess(GitIndexFile.checked(bytes, format: .sha256)))
    }

    // MARK: Fix 1 of review 4 (SF1, SF4, SF5)

    /// SF1: an `sdir` with a payload is refused (git writes it empty and reads nothing from it sequentially, but its
    /// threaded load can be pointed into it). The fourth review's two inputs, and the simplest ones.
    @Test func refusesSparseDirectoryPayload() {
        let ok = CraftedEntry("ok.txt")
        let entriesEnd = CraftedIndex(version: 3, entries: [ok]).body().count
        // Review test 2: an entry `../outside/id`, an `IEOT` naming it and an `EOIE` naming the `IEOT`, inside `sdir`.
        let start = entriesEnd + 8
        let planted = plantedThreadedLoad(entry: entryBytes(CraftedEntry("../outside/id")), payloadStart: start)
        let reviewInput = CraftedIndex(version: 3, entries: [ok], extensions: [("sdir", planted)])
        #expect(GitIndexFile.checked(reviewInput.bytes(), format: .sha1) == .failure(.format))
        // Review test 3: a smuggled `link` and an `EOIE` naming it.
        var smuggled = Array("link".utf8)
        appendBE32(&smuggled, 20)
        smuggled += [UInt8](repeating: 0x11, count: 20)
        var linkHeader = Array("link".utf8)
        appendBE32(&linkHeader, 20)
        smuggled += plantedEndOfEntries(offset: start, headers: linkHeader)
        let linkInput = CraftedIndex(version: 3, entries: [ok], extensions: [("sdir", smuggled)])
        #expect(GitIndexFile.checked(linkInput.bytes(), format: .sha1) == .failure(.format))
        // One byte of payload, and two `sdir` blocks: neither is what git writes.
        let oneByte = CraftedIndex(version: 3, entries: [ok], extensions: [("sdir", [0])])
        #expect(GitIndexFile.checked(oneByte.bytes(), format: .sha1) == .failure(.format))
        let twice = CraftedIndex(version: 3, entries: [ok], extensions: [("sdir", []), ("sdir", [])])
        #expect(GitIndexFile.checked(twice.bytes(), format: .sha1) == .failure(.format))
        // The same plant in an optional extension is dropped with it: the copy is the checked entries only.
        let dropped = CraftedIndex(
            version: 3, entries: [ok],
            extensions: [("sdir", []), ("ZZZZ", plantedThreadedLoad(
                entry: entryBytes(CraftedEntry("../outside/id")), payloadStart: entriesEnd + 16))])
        let file = success(GitIndexFile.checked(dropped.bytes(), format: .sha1))
        #expect(file?.droppedExtensions == ["ZZZZ"])
        #expect(file?.checkedBytes == expectedCopy(dropped, sparse: true))
    }

    /// SF1: every accepted index's copy ends with a genuine `EOIE` as git's `read_eoie_extension` validates it: the
    /// signature at the fixed distance from the end, the size git writes for the format, the offset of the first
    /// extension (the end of the entries), a walk of the extension headers from there that lands exactly on it, and
    /// the hash of those headers. Computed here from the bytes, independently of the parser (review test 4).
    @Test func copyEndsWithGenuineEndOfIndexEntries() throws {
        let skipWorktree: UInt16 = 0x4000
        for format in HostGitObjectFormat.allCases {
            let inputs: [(CraftedIndex, Bool)] = [
                (CraftedIndex(format: format, entries: [CraftedEntry("a.txt")]), false),
                (CraftedIndex(format: format, entries: [CraftedEntry("a.txt"), CraftedEntry("b/c")],
                              extensions: [("TREE", [1]), ("EOIE", [UInt8](repeating: 9, count: 24))]), false),
                (CraftedIndex(version: 4, format: format, entries: [CraftedEntry("d/a"), CraftedEntry("d/b")]), false),
                (CraftedIndex(version: 3, format: format,
                              entries: [CraftedEntry("a"), CraftedEntry("dir/", mode: 0o040000, extendedFlags: skipWorktree)],
                              extensions: [("UNTR", [7]), ("sdir", [])]), true),
                (CraftedIndex(format: format, entries: []), false),
            ]
            for (index, sparse) in inputs {
                let file = try #require(success(GitIndexFile.checked(index.bytes(), format: format)))
                let bytes = file.checkedBytes
                let idLength = format.idLength
                var plain = index
                plain.extensions = []
                let entriesEnd = plain.body().count
                let eoie = bytes.count - idLength - (8 + 4 + idLength)
                #expect(Array(bytes[eoie..<(eoie + 4)]) == Array("EOIE".utf8))
                #expect(readBE32(bytes, eoie + 4) == 4 + idLength)
                #expect(readBE32(bytes, eoie + 8) == entriesEnd)
                var walk = readBE32(bytes, eoie + 8)
                var headers: [UInt8] = []
                while walk < eoie {
                    headers += bytes[walk..<(walk + 8)]
                    walk += 8 + readBE32(bytes, walk + 4)
                }
                #expect(walk == eoie)
                #expect(headers == (sparse ? Array("sdir".utf8) + [0, 0, 0, 0] : []))
                #expect(Array(bytes[(eoie + 12)..<(eoie + 12 + idLength)]) == digest(headers, format))
                #expect(Array(bytes.suffix(idLength)) == digest(Array(bytes.dropLast(idLength)), format))
            }
        }
    }

    /// SF4: git's `pick_one_utf8_char` calls U+FFFE and U+FFFF malformed, so `next_hfs_char` ends there and
    /// `is_hfs_dotgit` reads `.git` (V with `core.protectHFS`). Valid neighbours stay allowed, as in git.
    @Test func refusesDotGitBeforeNonCharacterOrMalformedUTF8() {
        let refused: [[UInt8]] = [
            Array(".git\u{FFFF}".utf8), Array(".git\u{FFFE}".utf8), Array(".GIT\u{FFFF}/x".utf8),
            Array(".git\u{200C}\u{FFFF}".utf8), Array("a/.Git\u{FFFE}".utf8),
            Array(".git".utf8) + [0xFF], Array(".git".utf8) + [0xC0, 0xAE], Array(".git".utf8) + [0xED, 0xA0, 0x80],
            Array(".git".utf8) + [0xF4, 0x90, 0x80, 0x80], Array(".git".utf8) + [0xE2, 0x80],
            Array(".git".utf8) + [0xE0, 0x80, 0xAE], Array(".git".utf8) + [0xF0, 0x80, 0x80, 0xAE],
        ]
        for name in refused {
            #expect(!GitIndexFile.isAllowedName(name, sparseDirectory: false), "\(name)")
        }
        let allowed: [[UInt8]] = [
            Array(".git\u{FFFD}".utf8), Array(".git".utf8) + [0xEF, 0xB7, 0x90],Array(".git\u{1FFFE}".utf8),
            Array(".git\u{10FFFF}".utf8), Array(".gi\u{FFFF}t".utf8), Array("\u{FFFF}.git".utf8),
            Array(".git\u{200B}".utf8), Array(".git\u{00AD}".utf8), Array(".gi".utf8) + [0xFF] + Array("t".utf8),
        ]
        for name in allowed {
            #expect(GitIndexFile.isAllowedName(name, sparseDirectory: false), "\(name)")
        }
        // Through the parser.
        let index = CraftedIndex(entries: [CraftedEntry(".git\u{FFFF}/config")])
        #expect(GitIndexFile.checked(index.bytes(), format: .sha1) == .failure(.entryName))
    }

    /// SD (the fourth delta review; SF5 before it): a name that starts with a drive prefix (git's `has_dos_drive_prefix`:
    /// one character, then `:`) is an absolute path on Windows, and refused there, as git refuses it; on macOS and Linux
    /// it is an ordinary relative name that git accepts, and so does the parser (test 5 of the delta review). Protects
    /// the `#if os(Windows)` around `hasDOSDrivePrefix` in `isAllowedName` (before it, `a:b.txt` refused a whole index on
    /// every platform).
    @Test func drivePrefixIsRefusedOnWindowsOnly() {
        let prefixed = [
            "C:/Users/x/.ssh/id_rsa", "c:x", "C:x", "Z:", "1:x", "1:2", ".:x", "a:b.txt", "x:y.md", "\u{E4}:x",
            "\u{58D}:/x", "::",
        ]
        let index = CraftedIndex(entries: [CraftedEntry("1:2"), CraftedEntry("C:x"), CraftedEntry("a:b.txt")])
        #if os(Windows)
        for name in prefixed {
            #expect(!GitIndexFile.isAllowedName(Array(name.utf8), sparseDirectory: false), "\(name)")
        }
        #expect(!GitIndexFile.isAllowedName(Array("c:dir/".utf8), sparseDirectory: true))
        #expect(GitIndexFile.checked(index.bytes(), format: .sha1) == .failure(.entryName))
        #else
        for name in prefixed {
            #expect(GitIndexFile.isAllowedName(Array(name.utf8), sparseDirectory: false), "\(name)")
        }
        #expect(GitIndexFile.isAllowedName(Array("c:dir/".utf8), sparseDirectory: true))
        #expect(isSuccess(GitIndexFile.checked(index.bytes(), format: .sha1)))
        for name in ["a/c:x", "ab:c", "dir/C:"] {
            #expect(GitIndexFile.isAllowedName(Array(name.utf8), sparseDirectory: false), "\(name)")
        }
        #endif
        // A drive prefix never makes a `.git` spelling allowed: still refused on every platform.
        #expect(!GitIndexFile.isAllowedName(Array("C:/.git/config".utf8), sparseDirectory: false))
    }

    #if os(Windows)
    #endif
}

// MARK: - Suite 2: index files written by real git (part K0 only)

#if !os(Windows)
@Suite("Git index file: real git fixtures (part K0 only)")
struct GitIndexFileRealGitTests {
    @Test func parsesVersions2To4() throws {
        for version in [2, 3, 4] {
            let scratch = try IndexScratch()
            defer { scratch.remove() }
            let repo = try scratch.repository("repo")
            try writeFile("dir/a.txt", "a\n", in: repo)
            try writeFile("dir/b.txt", "b\n", in: repo)
            try writeFile("dir/sub/c.txt", "c\n", in: repo)
            try writeFile("e.txt", "e\n", in: repo)
            try git(["add", "-A"], in: repo)
            if version >= 3 {
                // Intent-to-add sets the extended flags (version 3 and 4 only).
                try writeFile("later.txt", "later\n", in: repo)
                try git(["add", "-N", "later.txt"], in: repo)
            }
            try git(["update-index", "--index-version", String(version)], in: repo)
            let bytes = try indexBytes(repo)
            let file = try #require(success(GitIndexFile.checked(bytes, format: .sha1)), "version \(version)")
            #expect(file.version == version)
            let listing = try gitText(["ls-files", "--stage"], in: repo)
            #expect(file.entryCount == listing.split(separator: "\n").count)
            // git reads the rewritten bytes as it read the original.
            let copy = scratch.path + "/copy-\(version)"
            try Data(file.checkedBytes).write(to: URL(fileURLWithPath: copy))
            #expect(try gitText(["ls-files", "--stage"], in: repo, env: ["GIT_INDEX_FILE": copy]) == listing)
        }
    }

    @Test func refusesClimbingEntry() throws {
        // The second critic's fixture: a placeholder entry of the same length, its name rewritten in the index file to
        // one that climbs out of the work tree, and its trailer fixed so that git itself would read it.
        let scratch = try IndexScratch()
        defer { scratch.remove() }
        let repo = try scratch.repository("repo")
        let placeholder = "aaaaaaaaaaaaaaaa"
        let climbing = "../secret/id_key"
        #expect(placeholder.utf8.count == climbing.utf8.count)
        try writeFile(placeholder, "placeholder\n", in: repo)
        try git(["add", placeholder], in: repo)
        var bytes = try indexBytes(repo)
        #expect(isSuccess(GitIndexFile.checked(bytes, format: .sha1)))
        #expect(replaceFirst(Array(placeholder.utf8), with: Array(climbing.utf8), in: &bytes))
        bytes = withTrailer(Array(bytes.dropLast(20)), .sha1)
        // git lists it: it does not check names when it loads an index.
        let crafted = scratch.path + "/crafted"
        try Data(bytes).write(to: URL(fileURLWithPath: crafted))
        #expect(try gitText(["ls-files"], in: repo, env: ["GIT_INDEX_FILE": crafted]).contains("secret/id_key"))
        #expect(GitIndexFile.checked(bytes, format: .sha1) == .failure(.entryName))
    }

    @Test func refusesSplitIndex() throws {
        let scratch = try IndexScratch()
        defer { scratch.remove() }
        let repo = try scratch.repository("repo")
        for name in ["a.txt", "b.txt", "c.txt", "d.txt"] {
            try writeFile(name, name + "\n", in: repo)
        }
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "files"], in: repo)
        try git(["update-index", "--split-index"], in: repo)
        try writeFile("b.txt", "modified\n", in: repo)
        try git(["add", "b.txt"], in: repo)
        let bytes = try indexBytes(repo)
        #expect(GitIndexFile.checked(bytes, format: .sha1) == .failure(.splitIndex))
    }

    @Test func dropsOptionalExtensionsAndRehashes() throws {
        let scratch = try IndexScratch()
        defer { scratch.remove() }
        let repo = try scratch.repository("repo")
        try git(["config", "core.untrackedCache", "true"], in: repo)
        try writeFile("src/a.txt", "a\n", in: repo)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "more"], in: repo)
        try writeFile("untracked/u.txt", "u\n", in: repo)
        _ = try gitText(["status", "--porcelain"], in: repo)
        let bytes = try indexBytes(repo)
        let file = try #require(success(GitIndexFile.checked(bytes, format: .sha1)))
        // `commit` writes the cache tree; `status` with the untracked cache on writes `UNTR`.
        #expect(file.droppedExtensions.contains("TREE"))
        if contains(Array("UNTR".utf8), in: bytes) {
            #expect(file.droppedExtensions.contains("UNTR"))
        }
        let again = try #require(success(GitIndexFile.checked(file.checkedBytes, format: .sha1)))
        // Only the app's own `EOIE` is dropped on a second pass, and written again identically.
        #expect(again.droppedExtensions == ["EOIE"])
        #expect(again.checkedBytes == file.checkedBytes)
        #expect(file.checkedBytes.suffix(20).elementsEqual(digest(Array(file.checkedBytes.dropLast(20)), .sha1)))
        // git reads the rewritten file as it read the original.
        let copy = scratch.path + "/copy"
        try Data(file.checkedBytes).write(to: URL(fileURLWithPath: copy))
        let env = ["GIT_INDEX_FILE": copy]
        #expect(try gitText(["ls-files", "--stage"], in: repo, env: env) == gitText(["ls-files", "--stage"], in: repo))
        #expect(try gitText(["status", "--porcelain"], in: repo, env: env) == gitText(["status", "--porcelain"], in: repo))
    }

    /// SF1 with real git (review tests 2 and 3's mechanism). The planted `EOIE` and `IEOT` make git's threaded load read
    /// an entry the app never checked: inside a kept `sdir` (now refused), or inside an optional extension (dropped
    /// with it). The copy of the second, read with 1 to 8 threads, lists the checked entry only.
    @Test func threadedLoadReadsOnlyCheckedEntries() throws {
        let scratch = try IndexScratch()
        defer { scratch.remove() }
        let repo = try scratch.repository("repo")
        try writeFile("outside/id", "OUTSIDE-SF1\n", in: scratch.path)
        try writeFile("ok.txt", "ok\n", in: repo)
        let okHex = try gitText(["hash-object", "-w", "ok.txt"], in: repo)
        let outsideHex = try gitText(["hash-object", scratch.path + "/outside/id"], in: repo)
        let ok = CraftedEntry("ok.txt", oid: hexBytes(okHex))
        let planted = entryBytes(CraftedEntry("../outside/id", oid: hexBytes(outsideHex)))
        let entriesEnd = CraftedIndex(version: 3, entries: [ok]).body().count
        let inSparse = CraftedIndex(
            version: 3, entries: [ok],
            extensions: [("sdir", plantedThreadedLoad(entry: planted, payloadStart: entriesEnd + 8))])
        let inOptional = CraftedIndex(
            version: 3, entries: [ok],
            extensions: [("sdir", []), ("ZZZZ", plantedThreadedLoad(entry: planted, payloadStart: entriesEnd + 16))])
        let raw = scratch.path + "/raw"
        for input in [inSparse, inOptional] {
            // The fixture is live: git's threaded load of the input itself lists the planted entry; a sequential one
            // lists what the app parses.
            try Data(input.bytes()).write(to: URL(fileURLWithPath: raw))
            let env = ["GIT_INDEX_FILE": raw]
            #expect(try gitText(["-c", "index.threads=3", "ls-files"], in: repo, env: env).contains("outside/id"))
            #expect(try gitText(["-c", "index.threads=1", "ls-files"], in: repo, env: env) == "ok.txt")
        }
        #expect(GitIndexFile.checked(inSparse.bytes(), format: .sha1) == .failure(.format))
        let file = try #require(success(GitIndexFile.checked(inOptional.bytes(), format: .sha1)))
        let copy = scratch.path + "/copy"
        try Data(file.checkedBytes).write(to: URL(fileURLWithPath: copy))
        for threads in [1, 2, 3, 8] {
            #expect(try gitText(
                ["-c", "index.threads=\(threads)", "ls-files", "--stage"], in: repo, env: ["GIT_INDEX_FILE": copy])
                == "100644 \(okHex) 0\tok.txt", "threads \(threads)")
        }
    }

}
#endif

// MARK: - Helpers (private to this file)

private struct CraftedEntry {
    var name: [UInt8]
    var mode: UInt32
    var stage: UInt16
    var extendedFlags: UInt16?
    /// A real object id (real-git fixtures); nil writes the filler `0xAB`.
    var oid: [UInt8]?

    init(
        _ name: String, mode: UInt32 = 0o100644, stage: UInt16 = 0, extendedFlags: UInt16? = nil, oid: [UInt8]? = nil
    ) {
        self.name = Array(name.utf8)
        self.mode = mode
        self.stage = stage
        self.extendedFlags = extendedFlags
        self.oid = oid
    }
}

/// An index file built byte by byte as git's `gitformat-index` describes it.
private struct CraftedIndex {
    var version: UInt32 = 2
    var format: HostGitObjectFormat = .sha1
    var entries: [CraftedEntry] = []
    var extensions: [(signature: String, payload: [UInt8])] = []
    var zeroTrailer = false

    /// Everything but the trailing hash.
    func body() -> [UInt8] {
        var out = Array("DIRC".utf8)
        appendBE32(&out, version)
        appendBE32(&out, UInt32(entries.count))
        var previous: [UInt8] = []
        for entry in entries {
            let start = out.count
            out.append(contentsOf: [UInt8](repeating: 0, count: 24))   // ctime, mtime, dev, ino
            appendBE32(&out, entry.mode)
            out.append(contentsOf: [UInt8](repeating: 0, count: 12))   // uid, gid, size
            out.append(contentsOf: entry.oid ?? [UInt8](repeating: 0xAB, count: format.idLength))
            var flags = UInt16(min(entry.name.count, 0xFFF)) | (entry.stage << 12)
            if entry.extendedFlags != nil { flags |= 0x4000 }
            appendBE16(&out, flags)
            if let extended = entry.extendedFlags { appendBE16(&out, extended) }
            if version == 4 {
                var common = 0
                while common < previous.count, common < entry.name.count, previous[common] == entry.name[common] {
                    common += 1
                }
                appendVarint(&out, previous.count - common)
                out.append(contentsOf: entry.name[common...])
                out.append(0)
            } else {
                out.append(contentsOf: entry.name)
                let end = start + ((out.count - start + 8) & ~7)
                out.append(contentsOf: [UInt8](repeating: 0, count: end - out.count))
            }
            previous = entry.name
        }
        for (signature, payload) in extensions {
            out.append(contentsOf: Array(signature.utf8))
            appendBE32(&out, UInt32(payload.count))
            out.append(contentsOf: payload)
        }
        return out
    }

    func bytes() -> [UInt8] {
        let content = body()
        if zeroTrailer { return content + [UInt8](repeating: 0, count: format.idLength) }
        return withTrailer(content, format)
    }
}

private func appendBE32(_ out: inout [UInt8], _ value: UInt32) {
    out.append(contentsOf: [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF),
                            UInt8(value & 0xFF)])
}

private func appendBE16(_ out: inout [UInt8], _ value: UInt16) {
    out.append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)])
}

/// git's `encode_varint`.
private func appendVarint(_ out: inout [UInt8], _ number: Int) {
    var value = UInt64(number)
    var encoded: [UInt8] = [UInt8(value & 127)]
    value >>= 7
    while value != 0 {
        value -= 1
        encoded.insert(128 | UInt8(value & 127), at: 0)
        value >>= 7
    }
    out.append(contentsOf: encoded)
}

private func digest(_ bytes: [UInt8], _ format: HostGitObjectFormat) -> [UInt8] {
    switch format {
    case .sha1: return Array(Insecure.SHA1.hash(data: bytes))
    case .sha256: return Array(SHA256.hash(data: bytes))
    }
}

private func withTrailer(_ body: [UInt8], _ format: HostGitObjectFormat) -> [UInt8] {
    body + digest(body, format)
}

private func readBE32(_ bytes: [UInt8], _ offset: Int) -> Int {
    bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
}

/// What `checkedBytes` must be for `index`, written here from git's `gitformat-index` and `read-cache.c`, independently
/// of the parser: the header and the entries as built, an empty `sdir` when `sparse`, then git's `EOIE` (size 4 plus the
/// id length; the offset of the end of the entries; the hash of the earlier extensions' 8-byte headers), then the
/// trailing hash.
private func expectedCopy(_ index: CraftedIndex, sparse: Bool) -> [UInt8] {
    var plain = index
    plain.extensions = []
    plain.zeroTrailer = false
    var out = plain.body()
    let entriesEnd = out.count
    let kept: [UInt8] = sparse ? Array("sdir".utf8) + [0, 0, 0, 0] : []
    out += kept
    out += Array("EOIE".utf8)
    appendBE32(&out, UInt32(4 + index.format.idLength))
    appendBE32(&out, UInt32(entriesEnd))
    out += digest(kept, index.format)
    return withTrailer(out, index.format)
}

/// One entry's bytes as a version 2 or 3 index lays it out (no extended flags), for planting inside a payload.
private func entryBytes(_ entry: CraftedEntry, format: HostGitObjectFormat = .sha1) -> [UInt8] {
    Array(CraftedIndex(format: format, entries: [entry]).body().dropFirst(12))
}

/// A SHA-1 `EOIE` as git writes it, naming `offset` and hashing `headers`.
private func plantedEndOfEntries(offset: Int, headers: [UInt8]) -> [UInt8] {
    var out = Array("EOIE".utf8)
    appendBE32(&out, 24)
    appendBE32(&out, UInt32(offset))
    return out + digest(headers, .sha1)
}

/// The fourth review's SF1 plant, its first byte at file offset `payloadStart`: `entry`, then an `IEOT` (version 1, one
/// block of one entry at `payloadStart`), then an `EOIE` naming the `IEOT`. Placed last in the file, git's threaded load
/// (`index.threads` of 3 or more) loads `entry` instead of the index's own entries.
private func plantedThreadedLoad(entry: [UInt8], payloadStart: Int) -> [UInt8] {
    var offsets = Array("IEOT".utf8)
    appendBE32(&offsets, 12)
    appendBE32(&offsets, 1)
    appendBE32(&offsets, UInt32(payloadStart))
    appendBE32(&offsets, 1)
    var offsetsHeader = Array("IEOT".utf8)
    appendBE32(&offsetsHeader, 12)
    return entry + offsets + plantedEndOfEntries(offset: payloadStart + entry.count, headers: offsetsHeader)
}

private func success(_ result: Result<GitIndexFile, HostGitIndexRefusal>) -> GitIndexFile? {
    if case .success(let file) = result { return file }
    return nil
}

private func isSuccess(_ result: Result<GitIndexFile, HostGitIndexRefusal>) -> Bool {
    success(result) != nil
}

private func contains(_ needle: [UInt8], in bytes: [UInt8]) -> Bool {
    guard needle.count <= bytes.count else { return false }
    return (0...(bytes.count - needle.count)).contains { bytes[$0..<($0 + needle.count)].elementsEqual(needle) }
}

private func replaceFirst(_ needle: [UInt8], with replacement: [UInt8], in bytes: inout [UInt8]) -> Bool {
    guard needle.count == replacement.count, needle.count <= bytes.count else { return false }
    for start in 0...(bytes.count - needle.count) where bytes[start..<(start + needle.count)].elementsEqual(needle) {
        bytes.replaceSubrange(start..<(start + needle.count), with: replacement)
        return true
    }
    return false
}

#if !os(Windows)
private struct IndexGitFailure: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical.
private struct IndexScratch {
    let path: String

    init() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("k0-index-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        path = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    }

    /// A repository with one commit, no user or system git config.
    func repository(_ name: String, objectFormat: String? = nil) throws -> String {
        let repo = path + "/" + name
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        var initArguments = ["init", "-q", "-b", "main"]
        if let objectFormat { initArguments.append("--object-format=\(objectFormat)") }
        try git(initArguments, in: repo)
        try git(["config", "user.name", "K0 Test"], in: repo)
        try git(["config", "user.email", "test@nucleic.invalid"], in: repo)
        try git(["config", "commit.gpgsign", "false"], in: repo)
        try writeFile("README.md", "# k0\n", in: repo)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "initial"], in: repo)
        return repo
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private func writeFile(_ relative: String, _ contents: String, in directory: String) throws {
    let url = URL(fileURLWithPath: directory + "/" + relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
}

/// An object id printed by git, as bytes.
private func hexBytes(_ hex: String) -> [UInt8] {
    let digits = Array(hex.utf8)
    return stride(from: 0, to: digits.count - 1, by: 2).compactMap { index in
        UInt8(String(decoding: digits[index..<(index + 2)], as: UTF8.self), radix: 16)
    }
}

private func indexBytes(_ repo: String) throws -> [UInt8] {
    [UInt8](try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")))
}

/// Real git, outside the app's runner: no user or system config, no prompt.
@discardableResult
private func gitText(_ arguments: [String], in directory: String, env: [String: String] = [:]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    var environment = ProcessInfo.processInfo.environment
    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
        environment.removeValue(forKey: key)
    }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    for (key, value) in env { environment[key] = value }
    process.environment = environment
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("k0-git-\(UUID().uuidString)")
    let errors = FileManager.default.temporaryDirectory.appendingPathComponent("k0-git-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: output.path, contents: nil)
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    defer {
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.removeItem(at: errors)
    }
    let outputHandle = try FileHandle(forWritingTo: output)
    let errorHandle = try FileHandle(forWritingTo: errors)
    process.standardOutput = outputHandle
    process.standardError = errorHandle
    try process.run()
    process.waitUntilExit()
    try outputHandle.close()
    try errorHandle.close()
    guard process.terminationStatus == 0 else {
        let message = (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
        throw IndexGitFailure(description: "git \(arguments.joined(separator: " ")): \(message)")
    }
    let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func git(_ arguments: [String], in directory: String) throws {
    try gitText(arguments, in: directory)
}
#endif
