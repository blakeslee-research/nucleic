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

    @Test func similarNamesAreNotExcluded() {
        for path in [
            "Sources/build/x.swift", ".builds/x", "my.build/x", "node_modules2/x", "a/.swiftpm2/b",
            "DerivedDataX/y", "src/.gitignore", "docs/node_module/x", "a.git/b", "",
        ] {
            #expect(!LaneCapturer.isInExcludedDirectory(path), "\(path)")
        }
    }

    @Test func aScopeLosesExactlyTheExcludedPaths() {
        let scope: Set<String> = [
            "a.swift", "dir/b.swift", "hydrangea/.build/w5/x.o", "web/node_modules/p/i.js",
            ".swiftpm/xcode/f",
        ]
        #expect(LaneCapturer.withoutExcludedDirectories(scope) == ["a.swift", "dir/b.swift"])
        #expect(LaneCapturer.withoutExcludedDirectories([".build/x"]).isEmpty)
    }

    @Test func theDiskWalkSkipsExcludedDirectoriesAtAnyDepth() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-exclusion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = [
            "keep.txt", "src/keep.swift", "src/nested/also.swift",
            ".build/debug/skip.o", "src/.build/skip.o", "node_modules/p/skip.js",
            "pkg/.swiftpm/xcode/skip", "DerivedData/Build/skip", ".git/config",
        ]
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        let paths = LaneCapturer.walk(root.path, scope: nil)
        #expect(paths == ["keep.txt", "src/keep.swift", "src/nested/also.swift"])
    }
}
