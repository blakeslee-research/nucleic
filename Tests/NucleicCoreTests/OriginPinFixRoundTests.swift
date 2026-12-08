import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// H3 landing 1b, the fix round of the origin pin (rulings S1 to S10, F1 to F12, T2): the tests that fit no earlier
// OriginPin file. Real git in throwaway repositories under the redirected control base (`PinFixture`), the GitHub API
// through a recording fake transport, no network, no real home. Each test names, in its comment, the one edit that makes it
// fail (the proof rows of `h3-pin-proof-rows-fix.tsv`). A password or token in a fixture is the marker below; leaks are
// tested with a precomputed Boolean, so a failure prints a Boolean and never a value.

#if DEBUG && !os(Windows)

private let fixMarker = "PIN-FIXTURE-NOT-A-SECRET"
private let fixNow = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - The pure rules

@Suite("Origin pin (fix round): the rules and the texts", .serialized)
struct OriginPinFixRulesTests {
    /// S4. A plain user name is kept; a user name with the shape of a token (a known prefix, more than 39 characters,
    /// or one of the names that only accompany a token) is a secret on http and https, dropped like a password; ssh user
    /// names are untouched. Fails with `isSecretShapedUser` returning false (proof row S4).
    @Test(.timeLimit(.minutes(2))) func aTokenShapedUserNameIsASecret() {
        for user in ["ghp_\(fixMarker)", "gho_x", "ghu_x", "ghs_x", "ghr_x", "github_pat_x", "glpat-x", "x-access-token", "oauth2",
                     "x-token-auth", "X-Access-Token", String(repeating: "a", count: 40)] {
            let address = "https://\(user)@github.com/o/r.git"
            #expect(HostGitOriginPinRules.problem(with: address) == .carriesPassword, "a token-shaped user was accepted")
            let stripped = HostGitOriginPinRules.withoutPassword(address)
            #expect(stripped == "https://github.com/o/r.git", "the token-shaped user stayed")
            let leaked = (stripped ?? "").contains(fixMarker)
            #expect(!leaked)
        }
        for user in ["alice", "git", "alice.smith", String(repeating: "a", count: 39)] {
            #expect(HostGitOriginPinRules.problem(with: "https://\(user)@github.com/o/r.git") == nil, "a plain user name was refused")
            #expect(HostGitOriginPinRules.withoutPassword("https://\(user)@github.com/o/r.git") == "https://\(user)@github.com/o/r.git")
        }
        // ssh user names are untouched, whatever they look like.
        #expect(HostGitOriginPinRules.problem(with: "ssh://ghp_x@example.invalid/o/r.git") == nil)
        #expect(HostGitOriginPinRules.problem(with: "oauth2@example.invalid:o/r.git") == nil)
        // A token with a password after it: both go.
        #expect(HostGitOriginPinRules.withoutPassword("https://ghp_x:\(fixMarker)@github.com/o/r.git") == "https://github.com/o/r.git")
    }

    /// SEC-12 (second half). Whatever the scheme, a password and a token-shaped user name are taken out; ssh user names
    /// stay. Fails with `withoutSecrets` returning its argument.
    @Test(.timeLimit(.minutes(2))) func secretsAreTakenOutOfAnyKindOfAddress() {
        let table: [(String, String)] = [
            ("git://u:\(fixMarker)@example.invalid/o/r", "git://u@example.invalid/o/r"),
            ("ext::https://u:\(fixMarker)@example.invalid/o/r", "ext::https://u@example.invalid/o/r"),
            ("https://ghp_x@example.invalid/o/r", "https://example.invalid/o/r"),
            ("ssh://git:\(fixMarker)@example.invalid/o/r", "ssh://git@example.invalid/o/r"),
            ("ssh://ghp_x@example.invalid/o/r", "ssh://ghp_x@example.invalid/o/r"),
            ("u:\(fixMarker)@example.invalid:o/r", "u@example.invalid:o/r"),
            // R2-7: the userinfo of an scp-like address goes by bytes even when the address has another problem.
            ("u:\(fixMarker)@example.invalid:p\u{00E4}th/r.git", "u@example.invalid:p\u{00E4}th/r.git"),
            ("/a/folder", "/a/folder"), ("file:///a/folder", "file:///a/folder"),
        ]
        for (input, expected) in table {
            let actual = HostGitOriginPinRules.withoutSecrets(input)
            let ok = actual == expected
            #expect(ok, "wrong result for \(expected)")
            let leaked = actual.contains(fixMarker)
            #expect(!leaked)
        }
    }

}

// MARK: - The store and the call sites

@MainActor
@Suite("Origin pin (fix round): the store and the call sites", .serialized, .hostGitTestTrust, .localGitTransport, .isolatedContainerSettings)
struct OriginPinFixStoreTests {
    init() {
        TestProcessGuards.install()
    }

    private func makeStore(
        worktrees: any WorktreeManaging = GitWorktreeManager(now: { fixNow }), githubService: GitHubService? = nil,
        database: GRDBMetadataStore? = nil
    ) throws -> (store: AppStore, database: GRDBMetadataStore) {
        let database = try database ?? GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database, worktrees: worktrees,
            transcriptsDir: URL(fileURLWithPath: NSTemporaryDirectory() + "/nucleic-tests-pin-fix-sessions", isDirectory: true),
            githubService: githubService, now: { fixNow }
        ) { _ in ScriptedBackend { _, _ in } }
        return (store, database)
    }

    private func lfsConfig(_ f: PinFixture, _ text: String) throws {
        try f.repo.write(".lfsconfig", text)
    }

    // MARK: S1

    /// S1. The ONE Git LFS address of `.lfsconfig`'s `lfs.url` is offered, in its full shown form; the file's `lfs.pushurl`
    /// (an agent's) is never stored: the pin keeps `lfsURL` = `lfsPushURL` = that address, and the endpoints a push pins
    /// are that address twice; the sheet says the file also names another upload server. Fails with the pin taking
    /// `server.pushURL` again (proof row S1).
    @Test(.timeLimit(.minutes(2))) func anAgentWrittenLFSPushURLNeverReachesThePin() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        try lfsConfig(f, "[lfs]\n\turl = https://lfs.example.invalid/team/r.git/info/lfs\n\tpushurl = https://evil.example.invalid/x\n")
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Lfs", rootPath: f.repo.root, defaultBranch: "main"))
        let proposal = await store.originPinProposal(for: project)
        let offer = try #require(proposal.lfsOffer)
        #expect(offer.shown == "https://lfs.example.invalid/team/r.git/info/lfs")
        #expect(offer.namesAnotherUploadServer, "the sheet is not told the file names another upload server")
        #expect(HostGitSettingsCaption.originPinLFSCheckbox(address: offer.shown)
            .contains("https://**lfs.example.invalid**/team/r.git/info/lfs"), "the checkbox does not show the whole address")

        #expect(await store.confirmOriginPin(
            projectID: project.id, address: "https://github.com/o/r.git", lfsOffer: offer))
        let pin = try #require(try await database.remotePins(projectID: project.id).first)
        #expect(pin.lfsURL == "https://lfs.example.invalid/team/r.git/info/lfs")
        #expect(pin.lfsPushURL == pin.lfsURL, "a second LFS address was stored")
        let stored = [pin.fetchURL, pin.pushURL, pin.lfsURL, pin.lfsPushURL].compactMap { $0 }.joined(separator: " ")
        let evil = stored.contains("evil.example.invalid")
        #expect(!evil, "the agent's push URL reached the stored pin")

        guard case .success(let location) = HostGitLocationResolver.checkWorkTree(f.repo.root, trust: HostGitTrust.current)
        else { throw PinPlainError(description: "location refused") }
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let endpoints = try #require(GitRunner.originLFSEndpoints(
            location: location, args: HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "chat"),
            keepsRepositoryPrograms: false, trust: HostGitTrust.current))
        #expect(endpoints.url == pin.lfsURL && endpoints.pushURL == pin.lfsURL)
    }

    // MARK: S2

    // MARK: F5, F4

    // MARK: S3

    /// S3, the M1 reproduction. In a repository an agent has marked as a partial clone and whose `origin` it pointed at its
    /// own address, a pinned push that needs a missing object spawns no fetch to the agent's address: git's lazy fetch asks
    /// the pin and nothing else. Fails with the promisor exception back (the repository's `remote.origin.url` carried
    /// again, proof row S3).
    @Test(.timeLimit(.minutes(3))) func aPinnedPushInAPartialCloneNeverContactsTheAgentsAddress() async throws {
        let partial = try PartialCloneFixture()
        defer { partial.cleanup() }
        let attacker = "file://" + partial.scratch + "/attacker-" + partial.marker + "/x.git"
        _ = try PinPlain.run(["config", "remote.origin.url", attacker], in: partial.repo)
        _ = try PinPlain.run(["config", "remote.attacker.url", attacker], in: partial.repo)
        _ = try PinPlain.run(["config", "remote.attacker.promisor", "true"], in: partial.repo)
        let id = try pinRegisterForExistingRepository(root: partial.repo, address: partial.emptyURL)
        defer { HostGitOriginPinRegistry.shared.remove(projectID: id) }
        let pin = HostGitOriginPin(projectID: id, fetchURL: partial.emptyURL, source: .confirmed, confirmedOnDeviceID: "d")
        // The push needs blobs this clone does not have; the pin (an empty repository) cannot give them, so it fails: what
        // matters is where it asked.
        let result = try await GitRunner().run(HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "chat"), in: partial.repo)
        let asked = result.stderr.contains(partial.marker) || result.stdout.contains(partial.marker)
        #expect(!asked, "git contacted the agent's address: \(result.stderr.prefix(300))")
        #expect(!FileManager.default.fileExists(atPath: partial.scratch + "/attacker-" + partial.marker))
    }

    // MARK: S6 and F2

    // MARK: F3

    // MARK: F6, F7, F10, F12

    // MARK: S7, F8, S8, S9

    // MARK: F1, T2

}

// MARK: - Fixtures

/// A real partial clone inside the control base: `origin` (a repository with two commits that allows filters), `pinned.git` (a
/// bare copy of it that allows filters too, the address the pin names), `empty.git` (a bare repository with nothing) and the
/// clone `repo` made with `--filter=blob:none`, whose `HEAD~1` blob is missing.
private struct PartialCloneFixture {
    let scratch: String
    let repo: String
    let marker = "pin-marker-" + UUID().uuidString.prefix(8).lowercased()
    var originURL: String { "file://" + scratch + "/origin" }
    var pinnedURL: String { "file://" + scratch + "/pinned.git" }
    var emptyURL: String { "file://" + scratch + "/empty.git" }

    init() throws {
        TestProcessGuards.install()
        let base = ProjectCloner.controlBase + "/nucleic-tests-pin-lazy-" + UUID().uuidString
        scratch = base
        let origin = base + "/origin"
        try FileManager.default.createDirectory(atPath: origin, withIntermediateDirectories: true)
        _ = try PinPlain.run(["init", "-q", "-b", "main"], in: origin)
        _ = try PinPlain.run(["config", "uploadpack.allowFilter", "true"], in: origin)
        _ = try PinPlain.run(["config", "uploadpack.allowAnySHA1InWant", "true"], in: origin)
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: origin + "/a.txt"))
        _ = try PinPlain.run(["add", "a.txt"], in: origin)
        _ = try PinPlain.run(["commit", "-q", "-m", "one"], in: origin)
        try Data("two\n".utf8).write(to: URL(fileURLWithPath: origin + "/a.txt"))
        _ = try PinPlain.run(["commit", "-q", "-am", "two"], in: origin)
        let pinned = base + "/pinned.git"
        _ = try PinPlain.run(["clone", "-q", "--bare", "--no-local", "file://" + origin, pinned], in: base)
        _ = try PinPlain.run(["config", "uploadpack.allowFilter", "true"], in: pinned)
        _ = try PinPlain.run(["config", "uploadpack.allowAnySHA1InWant", "true"], in: pinned)
        let empty = base + "/empty.git"
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        _ = try PinPlain.run(["init", "-q", "--bare", "-b", "main"], in: empty)
        _ = try PinPlain.run(["config", "uploadpack.allowFilter", "true"], in: empty)
        repo = base + "/repo"
        _ = try PinPlain.run(["clone", "-q", "--filter=blob:none", "--no-local", "file://" + origin, repo], in: base)
    }

    func cleanup() { try? FileManager.default.removeItem(atPath: scratch) }
}

#endif
