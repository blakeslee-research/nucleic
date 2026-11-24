import Foundation
import Testing

@testable import NucleicCore

@Suite("GitRemoteManager — parse/validate + real remote CRUD", .localGitTransport)
struct GitRemoteManagerTests {

    // MARK: - parse (pure)

    @Test func parsePairsFetchAndPushLines() {
        let out = """
            origin\thttps://github.com/org/repo.git (fetch)
            origin\thttps://github.com/org/repo.git (push)
            upstream\tgit@github.com:other/repo.git (fetch)
            upstream\tgit@github.com:other/repo.git (push)
            """
        let remotes = GitRemoteManager.parse(remoteVerbose: out)
        #expect(remotes.map(\.name) == ["origin", "upstream"])
        #expect(remotes[0].fetchURL == "https://github.com/org/repo.git")
        #expect(remotes[0].pushURL == remotes[0].fetchURL)
        #expect(!remotes[0].hasSeparatePushURL)
        #expect(remotes[1].fetchURL == "git@github.com:other/repo.git")
    }

    @Test func parseKeepsSeparatePushURL() {
        let out = """
            origin\thttps://github.com/org/repo.git (fetch)
            origin\tgit@github.com:org/repo.git (push)
            """
        let remotes = GitRemoteManager.parse(remoteVerbose: out)
        #expect(remotes.count == 1)
        #expect(remotes[0].fetchURL == "https://github.com/org/repo.git")
        #expect(remotes[0].pushURL == "git@github.com:org/repo.git")
        #expect(remotes[0].hasSeparatePushURL)
    }

    @Test func parseHandlesEmptyAndMalformedInput() {
        #expect(GitRemoteManager.parse(remoteVerbose: "").isEmpty)
        #expect(GitRemoteManager.parse(remoteVerbose: "   \n\n").isEmpty)
        // A stray line (a warning, a truncated row) is skipped, not fatal to the whole list.
        let out = """
            warning: something happened
            origin\thttps://example.com/r.git (fetch)
            origin\thttps://example.com/r.git (push)
            """
        #expect(GitRemoteManager.parse(remoteVerbose: out).map(\.name) == ["origin"])
    }

    @Test func parseKeepsLocalPathsContainingSpaces() {
        // Split is on the tab and the trailing marker, not on whitespace generally — a remote can
        // be a local path, and a local path can contain spaces.
        let out = "local\t/Users/me/My Repos/thing (fetch)\nlocal\t/Users/me/My Repos/thing (push)"
        let remotes = GitRemoteManager.parse(remoteVerbose: out)
        #expect(remotes.count == 1)
        #expect(remotes[0].fetchURL == "/Users/me/My Repos/thing")
    }

    // MARK: - validation (pure)

    @Test func validateNameAcceptsOrdinaryNames() {
        #expect(GitRemoteManager.validateName("origin") == nil)
        #expect(GitRemoteManager.validateName("upstream") == nil)
        #expect(GitRemoteManager.validateName("fork/x") == nil)
        #expect(GitRemoteManager.validateName("my-remote_2.0") == nil)
    }

    @Test func validateNameRejectsArgvUnsafeAndInvalidRefNames() {
        // The security-relevant one: a leading `-` would be read by git as an option, not a name.
        #expect(GitRemoteManager.validateName("--upload-pack=evil") != nil)
        #expect(GitRemoteManager.validateName("") != nil)
        #expect(GitRemoteManager.validateName("two words") != nil)
        #expect(GitRemoteManager.validateName("with\nnewline") != nil)
        #expect(GitRemoteManager.validateName("a..b") != nil)
        #expect(GitRemoteManager.validateName("branch.lock") != nil)
        #expect(GitRemoteManager.validateName(".hidden") != nil)
        #expect(GitRemoteManager.validateName("/leading") != nil)
        #expect(GitRemoteManager.validateName("has:colon") != nil)
        #expect(GitRemoteManager.validateName("glob*") != nil)
    }

    @Test func validateURLAcceptsEveryShapeGitDoes() {
        #expect(GitRemoteManager.validateURL("https://github.com/org/repo.git") == nil)
        #expect(GitRemoteManager.validateURL("git@github.com:org/repo.git") == nil)
        #expect(GitRemoteManager.validateURL("ssh://git@host:22/org/repo.git") == nil)
        #expect(GitRemoteManager.validateURL("file:///tmp/repo") == nil)
        #expect(GitRemoteManager.validateURL("/Users/me/My Repos/thing") == nil)
    }

    @Test func validateURLRejectsOptionsAndControlCharacters() {
        #expect(GitRemoteManager.validateURL("--upload-pack=touch /tmp/pwned") != nil)
        #expect(GitRemoteManager.validateURL("") != nil)
        #expect(GitRemoteManager.validateURL("   ") != nil)
        #expect(GitRemoteManager.validateURL("https://x/\u{0}y") != nil)
    }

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

    @Test func addRejectsDuplicateName() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let remotes = GitRemoteManager(git: repo.git)
        try await remotes.add(name: "origin", url: "https://example.com/a.git", in: repo.root)

        await #expect(throws: (any Error).self) {
            try await remotes.add(name: "origin", url: "https://example.com/b.git", in: repo.root)
        }
        // The failed add left the original untouched.
        let listed = await remotes.list(in: repo.root)
        #expect(listed.count == 1)
        #expect(listed[0].fetchURL == "https://example.com/a.git")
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

    @Test func listIsEmptyForANonRepoPath() async {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-notarepo-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(await GitRemoteManager().list(in: dir).isEmpty)
    }

    // MARK: - fetch (real, but network-free: the remote is another temp repo)

    @Test func fetchPopulatesRemoteTrackingRefs() async throws {
        let origin = try await GitTestRepo(defaultBranch: "main")
        defer { origin.cleanup() }
        let local = try await GitTestRepo(defaultBranch: "main")
        defer { local.cleanup() }

        let remotes = GitRemoteManager(git: local.git)
        try await remotes.add(name: "upstream", url: origin.root, in: local.root)
        try await remotes.fetch("upstream", in: local.root)

        // The fetch really ran: the other repo's branch tip is now a remote-tracking ref here.
        let tip = try await local.revParse("refs/remotes/upstream/main")
        let expected = try await origin.revParse("HEAD")
        #expect(tip == expected)
    }
}
