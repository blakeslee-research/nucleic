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

    /// The keys the round-6j fold already gave are unchanged where nothing is fully folded: ASCII (so the constants
    /// `firmlinkedEntries` and the data-volume prefix stay valid), canonical equivalence, the empty name, a lone combining
    /// mark, dotless i (its own bytes since round 6l). A pin for those (it holds with and without the full fold); its last
    /// line is the full fold's own bytes (`ss`) and fails under row k-fold-full.
    @Test func theKeysOfNamesWithNoFullFoldAreUnchanged() {
        #expect(HostPathBytes.apfsFoldKey("/System/Volumes/Data").bytes == Array("/system/volumes/data".utf8))
        #expect(HostPathBytes.apfsFoldKey("Users/U/.GIT").bytes == Array("users/u/.git".utf8))
        #expect(HostPathBytes.apfsFoldKey("").bytes.isEmpty)
        #expect(HostPathBytes.apfsFoldKey("\u{301}").bytes == Array("\u{301}".utf8))
        #expect(HostPathBytes.apfsFoldKey("\u{C9}").bytes == Array("e\u{301}".utf8))
        #expect(HostPathBytes.apfsFoldKey("\u{3A3}").bytes == Array("\u{3C3}".utf8))
        #expect(HostPathBytes.apfsFoldKey("\u{13A0}").bytes == Array("\u{AB70}".utf8))
        // Dotless i keeps its own bytes (round 6l: APFS keeps it apart from `i`).
        #expect(HostPathBytes.apfsFoldKey("\u{131}").bytes == Array("\u{131}".utf8))
        // A name of the full fold gives the ASCII letters themselves.
        #expect(HostPathBytes.apfsFoldKey("\u{DF}").bytes == Array("ss".utf8))
    }

    /// The ten entries round 6k adds to `caseFoldOnly` (the simple folds lower-casing misses: micro sign, U+1C80-U+1C88),
    /// each mapped as CaseFolding.txt's `C` entry has it. Pin (the full fold reaches the same scalars, so no key changes
    /// without them).
    @Test func theCaseFoldOnlyTableHoldsTheSimpleFoldsLowerCasingMisses() {
        let entries: [(UInt32, UInt32)] = [
            (0xB5, 0x3BC), (0x1C80, 0x432), (0x1C81, 0x434), (0x1C82, 0x43E), (0x1C83, 0x441), (0x1C84, 0x442),
            (0x1C85, 0x442), (0x1C86, 0x44A), (0x1C87, 0x463), (0x1C88, 0xA64B),
        ]
        for (scalar, folded) in entries {
            let from = Unicode.Scalar(scalar)!
            #expect(HostPathBytes.caseFoldOnly(from) == Unicode.Scalar(folded)!, "U+\(String(scalar, radix: 16))")
        }
        #expect(HostPathBytes.caseFoldOnly("\u{131}") == nil)
        #expect(HostPathBytes.caseFoldOnly("\u{DF}") == nil)
    }

    // MARK: H3-D215, the firmlink twin

    /// The other firmlink spelling of a path, by whole components, the given bytes kept.
    /// Revert that fails it (row k-twin-pure): HostPathBytes.swift `firmlinkTwin`, its body replaced by `return nil`.
    @Test func theFirmlinkTwinOfEachSpelling() {
        let rows: [(path: String, twin: String?)] = [
            ("/System/Volumes/Data/Users/u/R/.git", "/Users/u/R/.git"),
            ("/Users/u/R/.git", "/System/Volumes/Data/Users/u/R/.git"),
            ("/private/tmp/x", "/System/Volumes/Data/private/tmp/x"),
            ("/System/Volumes/Data/private/tmp/x", "/private/tmp/x"),
            ("/System/Volumes/Data/usr/local/x", "/usr/local/x"),
            ("/usr/local/x", "/System/Volumes/Data/usr/local/x"),
            ("/System/Library/Caches/c", "/System/Volumes/Data/System/Library/Caches/c"),
            ("/System/Volumes/Data/Users", "/Users"),
            ("/system/VOLUMES/data/Users/u", "/Users/u"),
            ("/USERS/caf\u{E9}", "/System/Volumes/Data/USERS/caf\u{E9}"),
            ("/Users/u/", "/System/Volumes/Data/Users/u"),
            ("/tmp/x", nil),
            ("/System/Volumes/Data/Other/x", nil),
            ("/System/Volumes/Data/usr/bin/x", nil),
            ("/usr/bin/x", nil),
            ("/Usersx/y", nil),
            ("/System/Volumes/Data", nil),
            ("/", nil),
            ("", nil),
            ("Users/u", nil),
        ]
        for row in rows {
            let twin = HostPathBytes.firmlinkTwin(row.path)
            #expect(HostPathBytes.same(twin, row.twin), "\(Self.hex(row.path)): \(twin.map(Self.hex) ?? "nil")")
        }
    }

    /// RJ5-2 (macOS): a project whose chats run on the Mac, registered under the `/System/Volumes/Data/…` spelling of its
    /// folder, has the host-run hash of its repository's SHORT spelling too: the one git writes into a linked worktree's
    /// `.git` file (facts2 M-d), so the runner asks with it in the project's chat worktrees. The route is then withheld
    /// (M68) there. The project's folder is a real scratch folder (`realpath`'s spelling, `/private/var/…`); no git runs
    /// (the hash is over the spelling only).
    /// Revert that fails it (row k-hash-twin): HostGitTypes.swift `build`, the `flatMap` back to
    /// `let hashes = spellings.map { HostGitNotices.repositoryHash(commonDirectory: $0) }`.
    @Test func aHostRunProjectUnderTheDataNameWithholdsTheRouteInItsChats() throws {
        #if os(macOS)
        let scratch = try Scratch6k0()
        defer { scratch.remove() }
        let repo = try scratch.directory("repo")
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        // The scratch folder lies below a firmlinked entry (`/private/var/folders/…` on macOS).
        try #require(HostPathBytes.firmlinkTwin(repo) != nil, "the scratch folder is not below a firmlinked entry")
        let long = "/System/Volumes/Data" + repo
        let project = Project(name: "Data-6k0", rootPath: long, defaultBranch: "main", sandbox: nil)
        let snapshot = HostGitTrustSnapshot.make(projects: [project], controlBase: control, sessionsRoot: sessions)
        let short = HostGitNotices.repositoryHash(commonDirectory: repo + "/.git")
        #expect(snapshot.agentsRunOnHost(repositoryHash: short))
        #expect(snapshot.agentsRunOnHost(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: long + "/.git")))
        HostGitTrust.$override.withValue(snapshot) {
            let text = HostGitRefusal.location(.pointerMismatch, repositoryHash: short).description
            #expect(text.contains(HostGitRefusal.agentRouteWithheld))
            #expect(!text.contains("`git"))
        }
        #endif
    }

    // MARK: RJ5-9, the outermost root on a tie

    /// Roots `/Users` and `/System/Volumes/Data` both hold `/Users/u/x` through a prefix of the same length (`/users`):
    /// the outer folder is `/System/Volumes/Data` (it holds `/Users` through the firmlink), in either order of the roots.
    /// Revert that fails it (row k-outermost-tie): HostGitTypes.swift `outermostRoot`, the line
    /// `if left.viaAlias != right.viaAlias { return left.viaAlias }` removed (the fewer bytes of `/Users` win).
    @Test func aRootAboveTheFirmlinkPointIsOuterOnATie() {
        for roots in [["/Users", "/System/Volumes/Data"], ["/System/Volumes/Data", "/Users"]] {
            #expect(HostGitTrustRootIndex(roots: roots).outermostRoot(containing: "/Users/u/x") == "/System/Volumes/Data",
                    "\(roots)")
        }
        // No tie: the shorter prefix still wins (unchanged), and a root below the alias stays inner.
        #expect(HostGitTrustRootIndex(roots: ["/Users/u", "/System/Volumes/Data"]).outermostRoot(containing: "/Users/u/x")
            == "/System/Volumes/Data")
        #expect(HostGitTrustRootIndex(roots: ["/Users/u"]).outermostRoot(containing: "/Users/u/x") == "/Users/u")
    }

    // MARK: CA6j-10, `isInsideAny(_:roots:)` and the firmlink aliases

    /// A root above the firmlink point holds the short names of the folders below it in `isInsideAny(_:roots:)` too (the
    /// loop `build` asks for each fully resolved form); a root that is not above an entry does not.
    /// Revert that fails it (row k-alias-any): HostGitTypes.swift `HostGitTrustWalk.isInsideAny(_:roots:)`, the alias
    /// branch removed (the closure returns `isInside(key, root: rootKey)` only).
    @Test func isInsideAnySeesTheFirmlinkAliases() {
        #expect(HostGitTrustRootIndex.testIsInsideAny("/Users/u/B", roots: ["/System/Volumes/Data"]))
        #expect(HostGitTrustRootIndex.testIsInsideAny("/Users/u/B", roots: ["/System"]))
        #expect(HostGitTrustRootIndex.testIsInsideAny("/usr/local/bin", roots: ["/System/Volumes/Data/usr"]))
        #expect(!HostGitTrustRootIndex.testIsInsideAny("/Users/u/B", roots: ["/System/Volumes/Data/Other"]))
        #expect(!HostGitTrustRootIndex.testIsInsideAny("/usr/bin", roots: ["/System/Volumes/Data/usr"]))
        // The direct case is unchanged.
        #expect(HostGitTrustRootIndex.testIsInsideAny("/System/Volumes/Data/Users/u/B", roots: ["/Users"]))
    }
}

/// A fresh folder `nucleic-tests-6k0-<8 hex>` under the system temporary directory, by its real path.
private struct Scratch6k0 {
    let base: String

    init() throws {
        TestProcessGuards.install()
        let hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6k0-\(hex)")
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = base + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}
#endif
