import Foundation
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import NucleicCore

/// `.serialized`: the API happy-path test below (Linux-only) writes the real, process-wide
/// `GitHubCredentialStore` token — serializing within this suite keeps it from racing its own
/// sibling tests. (Cross-suite races on the same global store are an accepted pre-existing risk;
/// see `CredentialMeshTests`.)
@Suite("WorktreeManager.openPullRequest — ship flow (WORKTREE_MANAGER §6.3)", .serialized, .localGitTransport)
struct PullRequestFlowTests {
    func manager() -> GitWorktreeManager {
        GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    @Test func pullRequestDraftDefaultsToNotDraft() {
        let draft = PullRequestDraft(title: "t", body: "b", base: "main")
        #expect(draft.draft == false)
    }

    // A remote that plainly isn't GitHub (or unresolvable) must fail fast and typed, without ever
    // reaching the push, the token check, or `gh` — fully safe: no push, no credential store, no
    // `gh` subprocess.
    @Test func failsFastForNonGitHubRemoteWithoutPushingTheBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "pr-flow")
        try repo.write("feature.txt", "x\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "feature"))

        // A local bare repo as origin: a real, network-free push target that plainly isn't GitHub.
        let bareParent = (repo.container as NSString).appendingPathComponent("bare-origin")
        try FileManager.default.createDirectory(atPath: bareParent, withIntermediateDirectories: true)
        let barePath = (bareParent as NSString).appendingPathComponent("origin.git")
        try await GitRunner().checked(["init", "--bare", "-b", "main", barePath], in: bareParent)
        try await repo.git.checked(["remote", "add", "origin", barePath], in: repo.root)

        await #expect(throws: GitHubAPIError.self) {
            _ = try await manager.openPullRequest(
                wt, draft: PullRequestDraft(title: "t", body: "b", base: "main"), pin: nil)
        }
        // Remote validation precedes the push, so nothing may have landed on the origin.
        let onOrigin = try await GitRunner().run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(wt.branch)"], in: barePath)
        #expect(!onOrigin.ok)
    }

    // Linux-only: exercising the token-configured (API-first) branch means writing a real token to
    // `GitHubCredentialStore` — on a Mac that's the developer's own Keychain. Mirrors
    // `CredentialMeshTests.landedGitHubTokenAdoptedAndRevoked`'s guard exactly.
    #if !canImport(Security)
    @Test func opensViaTheAPIWhenATokenIsConfigured() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "pr-flow")
        try repo.write("feature.txt", "x\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "feature"))

        // A bare repo nested inside the worktree at the exact relative path git resolves "origin"
        // to when pushing with cwd = `wt.path` — genuinely pushable with zero network, while its
        // literal (never `insteadOf`-rewritten, since it's a plain relative path) remote-url string
        // still parses as a github.com/owner/repo remote for `GitHubRepoID.from(remoteURL:)`.
        let bareParent = (wt.path as NSString).appendingPathComponent("github.com/acme")
        try FileManager.default.createDirectory(atPath: bareParent, withIntermediateDirectories: true)
        let barePath = (bareParent as NSString).appendingPathComponent("widgets.git")
        try await GitRunner().checked(["init", "--bare", "-b", "main", barePath], in: bareParent)
        try await repo.git.checked(
            ["remote", "add", "origin", "github.com/acme/widgets.git"], in: wt.path)

        GitHubCredentialStore.saveToken("gho_test_pr_flow")
        defer { GitHubCredentialStore.deleteToken() }

        let prJSON = """
            {"number":42,"id":4200,"title":"Ship it","body":"why",\
            "state":"open","draft":false,"merged":false,"mergeable":true,\
            "mergeable_state":"clean","html_url":"https://github.com/acme/widgets/pull/42",\
            "additions":1,"deletions":0,"changed_files":1,\
            "created_at":"2026-08-01T10:00:00Z","updated_at":"2026-08-02T11:30:00Z",\
            "user":{"login":"abkslm","id":1,"avatar_url":"https://avatars/x"},\
            "head":{"ref":"\(wt.branch)","sha":"headsha","label":"acme:\(wt.branch)"},\
            "base":{"ref":"main","sha":"basesha","label":"acme:main"}}
            """
        let client = GitHubAPIClient(
            tokenProvider: { "gho_test_pr_flow" },
            transport: { request in
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: [:])!
                return (Data(prJSON.utf8), response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, sleep: { _ in })

        let opened = try await manager.openPullRequest(
            wt, draft: PullRequestDraft(title: "Ship it", body: "why", base: "main"),
            githubClient: client, pin: nil)

        #expect(opened.number == 42)
        #expect(opened.url.absoluteString == "https://github.com/acme/widgets/pull/42")
        #expect(opened.apiModel?.number == 42)

        // The push genuinely landed on the local "origin" bare repo — no network involved.
        let onOrigin = try await GitRunner().run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(wt.branch)"], in: barePath)
        #expect(onOrigin.ok)
    }
    #endif
}
