import Foundation
import Testing

@testable import NucleicCore

private struct GitTestRepoFailure: Error {
    let container: String
}

private func createGitTestRepoThenThrow() async throws -> String {
    let repo = try await GitTestRepo()
    throw GitTestRepoFailure(container: repo.container)
}

@Suite struct GitTestRepoLocationTests {
    @Test func defaultRootUsesSystemTemporaryDirectory() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }

        let container = URL(fileURLWithPath: repo.container).standardizedFileURL
        let temporaryDirectory = FileManager.default.temporaryDirectory.standardizedFileURL
        #expect(container.deletingLastPathComponent() == temporaryDirectory)
        #expect(container.lastPathComponent.hasPrefix("nucleic-tests-"))
    }

    @Test func cleanupRunsWhenFixtureUseThrows() async throws {
        let container: String
        do {
            container = try await createGitTestRepoThenThrow()
            Issue.record("Expected fixture use to throw")
            return
        } catch let failure as GitTestRepoFailure {
            container = failure.container
        }

        #expect(!FileManager.default.fileExists(atPath: container))
    }
}
