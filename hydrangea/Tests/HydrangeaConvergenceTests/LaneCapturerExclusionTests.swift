import Foundation
import Testing
@testable import HydrangeaConvergence

/// Build and VCS directories (`.build`, `node_modules`, `.swiftpm`, `DerivedData`, `.git`) are never
/// part of a lane listing's scope or of the disk walk: a build in a watched worktree reported
/// thousands of paths a minute there (Canary 1036), each a pathspec or a stat.
@Suite struct LaneCapturerExclusionTests {
    @Test func aPathInsideABuildOrVCSDirectoryIsExcludedWhereverTheDirectorySits() {
        for path in [
            ".build/debug/x.o", "hydrangea/.build/w5/aarch64/debug/y", "a/node_modules/b/c.js",
            "node_modules", "pkg/.swiftpm/xcode/x", "DerivedData/Logs/z", "a/b/DerivedData",
            ".git/index", "sub/.git/HEAD",
        ] {
            #expect(LaneCapturer.isInExcludedDirectory(path), "\(path)")
        }
    }

    // MARK: - The walk's type reads are one lstat (Canary 1041: attributesOfItem read every xattr)

    private static func makeTree(_ files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-lstat-\(UUID().uuidString)")
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        return root
    }

    // MARK: - h3-sdk-fix-6-r1: `.nucleic` at any depth (h3-sdk-linux-1), a rename cycle's leftover (review sdk-3 S5-5)

    /// A component spelling `.nucleic` is left out of every listing at ANY depth, in every spelling a root lane's
    /// follower refuses (`spellsReserved`: another letter case, a trailing dot), silently, from git's listing
    /// (`listedNames`) and from the disk walk alike; names that only resemble it stay. Protects the any-depth rule in
    /// `LaneCapturer.isGitInternal`. Fails on the code before this round: only a FIRST component was left out, so
    /// `sub/.nucleic/...` was listed and captured, and every root-lane follower then held it for good (h3-sdk-linux-1).
    @Test func aDotNucleicFolderIsLeftOutAtAnyDepthInEverySpelling() throws {
        for path in [
            ".nucleic/x", ".Nucleic/x", "sub/.nucleic/worktrees/.lanes/s/a.txt", "a/b/.Nucleic/c", "src/.NUCLEIC/y",
            "sub/.nucleic./z", "sub/.nucleic",
        ] {
            #expect(LaneCapturer.isGitInternal(path), "\(path)")
        }
        for path in ["nucleic/x", "sub/.nucleics/y", "a/.nucleic-old/b", "src/x.nucleic", "sub/nucleic"] {
            #expect(!LaneCapturer.isGitInternal(path), "\(path)")
        }
        #expect(LaneCapturer.listedNames(
            "keep.txt\u{0}sub/.nucleic/worktrees/w/a.txt\u{0}deep/x/.NUCLEIC/b\u{0}sub/keep.swift\u{0}", root: "/nowhere")
            == ["keep.txt", "sub/keep.swift"])

        let root = try Self.makeTree([
            "keep.txt", "sub/keep.swift", "sub/.nucleic/worktrees/w/a.txt", "deep/x/.Nucleic/b",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(LaneCapturer.walk(root.path, scope: nil) == ["keep.txt", "sub/keep.swift"])
    }

}
