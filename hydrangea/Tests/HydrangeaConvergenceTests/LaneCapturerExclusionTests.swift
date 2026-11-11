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

    private final class TypeCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func note(_ path: String) { lock.withLock { seen.append(path) } }
        var paths: [String] { lock.withLock { seen } }
    }

    @Test func theTypeReadRunsOncePerKeptEntryAndNeverUnderASkippedDirectory() throws {
        let root = try Self.makeTree([
            "keep.txt", "src/a.swift", "src/nested/b.swift", ".build/debug/skip.o",
            "node_modules/p/skip.js", "src/.build/skip.o", ".git/config",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let calls = TypeCalls()
        let paths = LaneCapturer.walk(
            root.path, scope: nil,
            fileType: { path in
                calls.note(path)
                return LaneCapturer.lstatFileType(path)
            })
        #expect(paths == ["keep.txt", "src/a.swift", "src/nested/b.swift"])
        let prefix = root.path + "/"
        let relative = calls.paths.map { String($0.dropFirst(prefix.count)) }
        // Once each: the kept files and the directories the walk descends into; nothing under
        // `.build`, `node_modules` or `.git`, and not those directories themselves.
        #expect(
            Set(relative) == ["keep.txt", "src", "src/a.swift", "src/nested", "src/nested/b.swift"])
        #expect(relative.count == Set(relative).count)
    }

    @Test func aSymlinkToADirectoryIsASymlinkAndIsNotDescended() throws {
        let root = try Self.makeTree(["real/inside.txt", "plain.txt"])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("dirlink").path, withDestinationPath: "real")
        #expect(LaneCapturer.lstatFileType(root.appendingPathComponent("dirlink").path) == .typeSymbolicLink)
        #expect(
            LaneCapturer.walk(root.path, scope: nil)
                == ["real/inside.txt", "plain.txt", "dirlink"])
    }

    @Test func lstatClassifiesADirectoryAFileAndADanglingSymlink() throws {
        let root = try Self.makeTree(["dir/file.txt"])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("dangling").path,
            withDestinationPath: "no/such/target")
        #expect(LaneCapturer.lstatFileType(root.appendingPathComponent("dir").path) == .typeDirectory)
        #expect(
            LaneCapturer.lstatFileType(root.appendingPathComponent("dir/file.txt").path) == .typeRegular)
        #expect(
            LaneCapturer.lstatFileType(root.appendingPathComponent("dangling").path) == .typeSymbolicLink)
        #expect(LaneCapturer.lstatFileType(root.appendingPathComponent("missing").path) == nil)
        // The same answer `attributesOfItem` gives for each.
        for name in ["dir", "dir/file.txt", "dangling", "missing"] {
            let path = root.appendingPathComponent(name).path
            let old = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
            #expect(LaneCapturer.lstatFileType(path) == old, "\(name)")
        }
        #expect(LaneCapturer.walk(root.path, scope: nil) == ["dir/file.txt", "dangling"])
    }
}
