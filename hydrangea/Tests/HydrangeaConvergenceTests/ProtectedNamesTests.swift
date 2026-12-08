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

    // MARK: - The capture side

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

}
