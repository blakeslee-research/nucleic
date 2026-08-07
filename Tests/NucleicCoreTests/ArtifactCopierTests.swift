import Foundation
import Testing

@testable import NucleicCore

@Suite("copy_artifact filesystem confinement")
struct ArtifactCopierTests {
    @Test func copiesAHostFileIntoNestedWorktreePath() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = fixture.outside.appendingPathComponent("result.bin")
        try Data([0, 1, 2, 3]).write(to: source)

        let result = try ArtifactCopier.copy(
            source: source.path, destination: "artifacts/build/result.bin",
            worktree: fixture.worktree.path)

        #expect(result.destination == fixture.worktree
            .appendingPathComponent("artifacts/build/result.bin").path)
        #expect(result.byteCount == 4)
        #expect(try Data(contentsOf: URL(fileURLWithPath: result.destination)) == Data([0, 1, 2, 3]))
    }

    @Test func rejectsTraversalAbsoluteDestinationsDirectoriesAndOverwrite() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = fixture.outside.appendingPathComponent("source.txt")
        try Data("hello".utf8).write(to: source)

        #expect(throws: ArtifactCopier.CopyError.destinationEscapesWorktree) {
            try ArtifactCopier.copy(
                source: source.path, destination: "../escaped.txt", worktree: fixture.worktree.path)
        }
        #expect(throws: ArtifactCopier.CopyError.destinationMustBeRelative) {
            try ArtifactCopier.copy(
                source: source.path, destination: "/tmp/escaped.txt", worktree: fixture.worktree.path)
        }
        #expect(throws: ArtifactCopier.CopyError.sourceIsNotARegularFile(fixture.outside.path)) {
            try ArtifactCopier.copy(
                source: fixture.outside.path, destination: "directory", worktree: fixture.worktree.path)
        }

        let existing = fixture.worktree.appendingPathComponent("existing.txt")
        try Data("keep".utf8).write(to: existing)
        #expect(throws: ArtifactCopier.CopyError.destinationExists(existing.path)) {
            try ArtifactCopier.copy(
                source: source.path, destination: "existing.txt", worktree: fixture.worktree.path)
        }
        #expect(try String(contentsOf: existing, encoding: .utf8) == "keep")
    }

    @Test func rejectsDestinationThroughEscapingSymlink() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = fixture.outside.appendingPathComponent("source.txt")
        try Data("secret".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(
            at: fixture.worktree.appendingPathComponent("escape"),
            withDestinationURL: fixture.outside)

        #expect(throws: ArtifactCopier.CopyError.destinationEscapesWorktree) {
            try ArtifactCopier.copy(
                source: source.path, destination: "escape/new/copied.txt",
                worktree: fixture.worktree.path)
        }
        #expect(!FileManager.default.fileExists(
            atPath: fixture.outside.appendingPathComponent("new").path))
    }

    private struct Fixture {
        let root: URL
        let worktree: URL
        let outside: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("artifact-copier-tests-\(UUID().uuidString)")
            worktree = root.appendingPathComponent("worktree", isDirectory: true)
            outside = root.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
}
