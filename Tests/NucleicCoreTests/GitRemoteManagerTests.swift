import Foundation
import Testing

@testable import NucleicCore

@Suite("GitRemoteManager — parse/validate + real remote CRUD", .localGitTransport)
struct GitRemoteManagerTests {

    // MARK: - parse (pure)

    // MARK: - validation (pure)

    // MARK: - CRUD against a real repo

    @Test func addListSetURLRenameRemoveRoundTrip() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let remotes = GitRemoteManager(git: repo.git)

        #expect(await remotes.list(in: repo.root).isEmpty)

        try await remotes.add(
            name: "origin", url: "https://example.com/org/repo.git", in: repo.root)
        try await remotes.add(
            name: "upstream", url: "https://example.com/other/repo.git", in: repo.root)
        var listed = await remotes.list(in: repo.root)
        #expect(listed.map(\.name) == ["origin", "upstream"])
        #expect(listed[0].fetchURL == "https://example.com/org/repo.git")

        try await remotes.setURL("origin", url: "https://example.com/moved/repo.git", in: repo.root)
        listed = await remotes.list(in: repo.root)
        #expect(listed.first(where: { $0.name == "origin" })?.fetchURL
            == "https://example.com/moved/repo.git")

        try await remotes.rename("upstream", to: "canonical", in: repo.root)
        listed = await remotes.list(in: repo.root)
        #expect(listed.map(\.name).sorted() == ["canonical", "origin"])

        try await remotes.remove("canonical", in: repo.root)
        listed = await remotes.list(in: repo.root)
        #expect(listed.map(\.name) == ["origin"])
    }

    @Test func mutationsRefuseArgvUnsafeValuesBeforeReachingGit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let remotes = GitRemoteManager(git: repo.git)

        await #expect(throws: (any Error).self) {
            try await remotes.add(name: "-x", url: "https://example.com/a.git", in: repo.root)
        }
        await #expect(throws: (any Error).self) {
            try await remotes.add(name: "ok", url: "--upload-pack=evil", in: repo.root)
        }
        #expect(await remotes.list(in: repo.root).isEmpty)
    }

    // MARK: - fetch (real, but network-free: the remote is another temp repo)

}
