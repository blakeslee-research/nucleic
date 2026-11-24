import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// H3 (h3-lane-fix-1, review S1-1): the one name rule both sides of a lane apply (`HydrangeaProtectedNames`, in
/// HydrangeaProtocol), against git's own vectors. Git v2.47.0:
/// - `t/t1014-read-tree-confusing.sh`: every path in its `while read path pretty` list must be refused with
///   `core.protectHFS` and `core.protectNTFS` on (`.` and `..` aside, which the gate refuses as names of their own).
/// - `t/t0060-path-utils.sh`, the `is_dotgitmodules` lists ("match .gitmodules" and its `--not` half): the same
///   shapes (trailing spaces and dots, a `:$DATA` stream, the near misses) transposed from `.gitmodules` to `.git`, as
///   `is_ntfs_dotgit` treats `.git` the way `is_ntfs_dot_generic` treats `.gitmodules`. Only `git~1` is a short name
///   of `.git` (`is_ntfs_dotgit`); the `GI7EBA~n` fall-back names belong to `.gitmodules` alone and are not ported.
/// The rule was also compiled stand-alone with these vectors and run (Swift 6.3.3, Linux): all passed.
@Suite("Protected names: git's .git rule, ported (H3)")
struct ProtectedNamesTests {
    /// t1014's list. `\\` in that script's here-document reaches `read` as one `\`.
    static let t1014Refused = [
        ".git", ".GIT", "\u{200C}.Git", ".gI\u{200C}T", ".GiT\u{200C}", "git~1", ".git. ",
        ".\\.GIT\\foobar", ".git\\foobar", ".git...:alternate-stream",
    ]

    /// t0060's "match" shapes, transposed to `.git`, and the HFS+ code points `next_hfs_char` drops.
    static let transposedRefused = [
        ".git ", ".git.", ".git  ", ".git. ", ".git .", ".git..", ".git   ", ".git.  ", ".git . ", ".git  .",
        ".Git ", ".Git.", ".Git  ", ".Git. ", ".Git .", ".Git..",
        // h3-sdk-fix-4-p1 (review 2, S4-5): t0060's four trailing variants the first list left out.
        ".Git   ", ".Git.  ", ".Git . ", ".Git  .",
        "GIT~1", "Git~1", "git~1 ", "git~1.", "git~1 .", ".git:$DATA", "git~1 . :$DATA",
        ".g\u{200C}it", "\u{FEFF}.git", ".git\u{206F}", ".g\u{202E}it", "x\\git~1", "a:b\\.git", ".git\\",
        // U+FFFE is what git's `pick_one_utf8_char` calls malformed: the name ends there, so this is `.git`.
        ".git\u{FFFE}",
    ]

    /// t0060's `--not` shapes, transposed, and near misses.
    static let allowed = [
        ".git x", ".git .x", " .git", "..git", "git", ".gi", ".git,:$DATA", ".gitignore", ".github", ".gitmodules",
        ".gitkeep", "git~2", "git~10", "git~", "gitx~1", "git~1x", "a.git", "x.git", ".g\u{00ED}t",
        // h3-sdk-fix-4-p1 (review 2, S4-5): t0060's near misses of the short name, transposed.
        "git~0", "git~~1", "git~X", "git~01",
        // A malformed code point INSIDE the name stops it short of `.git`.
        ".gi\u{FFFF}t",
        // Not on git's list of ignored code points.
        ".git\u{2060}", "\u{00A0}.git", ".git\u{FFFD}",
        "a\\b", "\\",
    ]

    /// Protects `isHFSSpelling` and `isNTFSSpelling` in `HydrangeaProtectedNames.spells`: with the old exact or
    /// lowercased comparison every entry but `.git` and `.GIT` would pass.
    @Test func gitsOwnConfusingPathsAreAllRefused() {
        for name in Self.t1014Refused + Self.transposedRefused {
            #expect(HydrangeaProtectedNames.isGitDirectory(name), "\(name.debugDescription)")
        }
    }

    /// The other half: names git allows stay allowed, so an honest tree loses nothing but git's own refusals.
    @Test func gitsNearMissesStayAllowed() {
        for name in Self.allowed {
            #expect(!HydrangeaProtectedNames.isGitDirectory(name), "\(name.debugDescription)")
        }
    }

    /// The same folding for `.nucleic` (a root lane's reserved first component), without a short name: protects the
    /// generalisation (`spells(_:_:)` taking the name), and `hasPrefix` comparing component by component.
    @Test func dotNucleicIsFoldedTheSameWayWithoutAShortName() {
        let name = HydrangeaProtectedNames.nucleicDirectory
        for spelling in [".nucleic", ".NUCLEIC", ".nu\u{200D}cleic", ".nucleic.", ".nucleic ", ".nucleic:x",
                         "x\\.Nucleic", "\u{FEFF}.Nucleic"] {
            #expect(HydrangeaProtectedNames.spells(spelling, name), "\(spelling.debugDescription)")
        }
        for other in ["nucleic", ".nucleic2", "nuclei~1", ".nucleics", ".git", "git~1"] {
            #expect(!HydrangeaProtectedNames.spells(other, name), "\(other.debugDescription)")
        }
        #expect(HydrangeaProtectedNames.hasPrefix(".nucleic/worktrees/.lanes/x", [name]))
        #expect(HydrangeaProtectedNames.hasPrefix(".NUCLEIC.", [name]))
        #expect(!HydrangeaProtectedNames.hasPrefix("a/.nucleic", [name]))
        #expect(HydrangeaProtectedNames.hasPrefix("wt/Repo/x", ["wt", "repo"]))
        #expect(!HydrangeaProtectedNames.hasPrefix("wt", ["wt", "repo"]))
        #expect(!HydrangeaProtectedNames.hasPrefix("anything", []))
    }

    /// A whole path: any component (a nested `sub/.git` gitfile included, which the capture's old test missed).
    @Test func anyComponentOfAPathCounts() {
        #expect(HydrangeaProtectedNames.hasGitComponent("a/.GIT/b"))
        #expect(HydrangeaProtectedNames.hasGitComponent("sub/.git"))
        #expect(HydrangeaProtectedNames.hasGitComponent("a/git~1."))
        #expect(!HydrangeaProtectedNames.hasGitComponent("a/b/.gitkeep"))
        #expect(!HydrangeaProtectedNames.hasGitComponent(""))
    }

    // MARK: - The capture side

    /// Protects the body of `LaneCapturer.isGitInternal` (the listing's exclusion): a path under a folded `.git`
    /// spelling, a nested `.git`, or a `.nucleic` component in any spelling (at any depth) is left out of every listing, as
    /// git's own internals are, never marking the listing degraded. With the old body (exact `.git` only) every one
    /// of them was listed and captured, and a follower then held it as refused.
    ///
    /// h3-sdk-int-4 (class T): h3-sdk-fix-6-r1 (item 4) changed the `.nucleic` rule on purpose: a `.nucleic` component
    /// in any spelling is left out at ANY depth (`HydrangeaProtectedNames.spellsReserved`, as the root-lane follower
    /// holds it), no longer at the first component only; so `a/.nucleic/x` and `sub/.Nucleic/y` are left out too.
    @Test func theCaptureLeavesOutFoldedGitSpellingsAndDotNucleic() throws {
        for path in [".GIT/config", ".git./x", ".g\u{200C}it/hooks/pre-commit", "git~1/x", "sub/.Git/y", "sub/.git",
                     ".nucleic/attachments/a.png", ".NUCLEIC/trunk/x", "a/.nucleic/x", "sub/.Nucleic/y"] {
            #expect(LaneCapturer.isGitInternal(path), "\(path.debugDescription)")
        }
        for path in ["ok.txt", "src/.gitkeep", "nucleic/x", ".github/workflows/ci.yml"] {
            #expect(!LaneCapturer.isGitInternal(path), "\(path.debugDescription)")
        }
    }

    /// The byte split (the forwarding name `components` is `HydrangeaPathBytes.components`), and the detector of a
    /// `/` that `Character` splitting would merge with a combining mark, kept for callers outside these files.
    @Test func pathsAreCutAtSlashBytes() {
        #expect(HydrangeaProtectedNames.components("l/\u{301}x") == ["l", "\u{301}x"])
        #expect(HydrangeaProtectedNames.components("a//b/") == ["a", "", "b", ""])
        #expect(HydrangeaProtectedNames.components("l\u{600}/x") == HydrangeaPathBytes.components("l\u{600}/x"))
        #expect(!HydrangeaProtectedNames.splitsAsTheKernelDoes("l/\u{301}x"))
        #expect(HydrangeaProtectedNames.splitsAsTheKernelDoes("a/b/c\u{301}"))
        #expect(HydrangeaProtectedNames.hasGitComponent("x/\u{200C}.git/hooks"))
    }

    /// h3-sdk-fix-4-p1 (review 2, S1-B): a reserved name in every spelling a default macOS volume takes for it: the
    /// Kelvin sign for `K`, the long s for `s`, another case of a non-ASCII letter, the decomposed form. Protects
    /// `spellsReserved` (`HydrangeaPathBytes.sameFolded`) and `isProperAncestor`. Fails before this round: `spells`
    /// alone compared a non-ASCII code point exactly.
    @Test func reservedNamesAreComparedAsAFoldingVolumeComparesThem() {
        #expect(HydrangeaProtectedNames.spellsReserved("My\u{212A}it", "MyKit"))
        #expect(HydrangeaProtectedNames.spellsReserved("bo\u{17F}\u{17F}", "boss"))
        #expect(HydrangeaProtectedNames.spellsReserved("cafe\u{301}", "caf\u{E9}"))
        #expect(HydrangeaProtectedNames.spellsReserved("CAF\u{C9}", "caf\u{E9}"))
        #expect(HydrangeaProtectedNames.spellsReserved(".NUCLEIC.", ".nucleic"))
        #expect(!HydrangeaProtectedNames.spellsReserved("MyKits", "MyKit"))
        #expect(!HydrangeaProtectedNames.spellsReserved("cafe", "caf\u{E9}"))
        #expect(HydrangeaProtectedNames.hasPrefix("wt/My\u{212A}it/.lanes", ["wt", "MyKit"]))
        #expect(HydrangeaProtectedNames.isProperAncestor("WT", of: ["wt", "repo"]))
        #expect(!HydrangeaProtectedNames.isProperAncestor("wt/repo", of: ["wt", "repo"]))
        #expect(!HydrangeaProtectedNames.isProperAncestor("wt/other", of: ["wt", "repo"]))
        #expect(!HydrangeaProtectedNames.isProperAncestor("other", of: ["wt", "repo"]))
    }

    /// h3-sdk-fix-4-p1 (review 2, S3-B): a name that begins with a combining mark, or a folder whose name ends with a
    /// Prepend code point, is an ordinary lane path now that every walk of the capture cuts at bytes: it is read and
    /// travels. Protects the removal of `splitsAsTheKernelDoes` from `LaneCapturer.isSafeListedPath` together with
    /// the byte cuts in `parentsAreRealDirectories` and `openListed`. Fails before this round: both were absent.
    @Test func namesBesideASlashThatClustersWouldMergeTravel() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("protected-names-\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let paths = ["a/\u{301}b", "l\u{600}/x"]
        for path in paths {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: url)
        }
        var capturer = LaneCapturer(root: root.path, key: LaneOpStreamTests.key)

        _ = capturer.seed(LaneListing(paths: Set(paths), base: nil, scope: nil, completeness: .notRepository))

        #expect(Set(capturer.entries.keys) == Set(paths))
    }

    /// h3-lane-fix-1 (found in this round), the capture side: a listed `l/\u{301}x`, `l` a link to a folder holding
    /// `\u{301}x`, is absent, never read through the link. h3-sdk-fix-4-p1: protects the byte cut in
    /// `LaneCapturer.parentsAreRealDirectories` (it finds `l` a link) and `openListed`; before h3-lane-fix-1 both cut
    /// the path by `Character` (one component), and the kernel walked the link: the seed held the outside file's bytes.
    @Test func theCaptureNeverReadsThroughASlashMergedWithAMark() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("protected-names-\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree")
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: tree, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("\u{301}x"))
        try fm.createSymbolicLink(at: tree.appendingPathComponent("l"), withDestinationURL: outside)
        var capturer = LaneCapturer(root: tree.path, key: LaneOpStreamTests.key)

        _ = capturer.seed(LaneListing(paths: ["l/\u{301}x"], base: nil, scope: nil, completeness: .notRepository))

        #expect(capturer.entries.isEmpty)
    }

    /// The same through a real listing (the disk walk outside a repository): the walk leaves the folded names out
    /// and still succeeds. Protects `isGitInternal(next)` in `LaneCapturer.enumerate` with the new body.
    @Test func aWalkListingLeavesThemOutAndIsNotDegraded() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("protected-names-\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        for path in [".GIT/config", ".git./x", "sub/.Git/y", ".nucleic/attachments/a.png", "ok.txt", "src/keep.txt"] {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: url)
        }

        let listed = LaneCapturer.walkListing(root.path, scope: nil)

        guard case .success(let paths) = listed else {
            Issue.record("the walk failed: \(listed)")
            return
        }
        #expect(paths == ["ok.txt", "src/keep.txt"])
    }
}
