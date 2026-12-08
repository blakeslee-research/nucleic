import Foundation
import Testing

@testable import NucleicCore

@Suite("ProjectCloner — URL/path math + real clone", .localGitTransport)
struct ProjectClonerTests {

    // MARK: - repoFolderName (pure)

    // MARK: - isControlled (pure)

    // MARK: - uniqueDestination (pure-ish, hits the filesystem)

    // MARK: - real clone from a local source repo

    @Test func cloneCopiesRepoAndDetectsBranch() async throws {
        let source = try await GitTestRepo(defaultBranch: "trunk")
        defer { source.cleanup() }

        let destDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-clonedest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: destDir) }
        let destination = (destDir as NSString).appendingPathComponent("clone")

        let cloner = ProjectCloner()
        try await cloner.clone(from: source.root, into: destination)

        // The working copy materialized with the source's content.
        #expect(FileManager.default.fileExists(
            atPath: (destination as NSString).appendingPathComponent("README.md")))
        // The detected default branch is what the clone checked out.
        let branch = await cloner.detectDefaultBranch(at: destination)
        #expect(branch.value == "trunk")
    }

    // MARK: - adoptUpstreamRemote (real local clone)

    // MARK: - initRepo (real git init on an empty dir)

}
