import Foundation
import Testing

@testable import NucleicCore

/// A project page's "New chat" creates a chat with no prompt and no pick. Its Intelligence rail
/// must open on the Settings default level, not on whichever level happens to match the default
/// model and effort.
@MainActor
@Suite("Idle chat Intelligence default", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct IdleChatIntelligenceDefaultTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        store.defaultModel = "claude-opus-5-6"
        store.defaultEffort = "xhigh"
        store.setConnectedProvidersForTesting([.claudeCode])
        return store
    }

    @Test(arguments: IntelligenceLevel.allCases)
    func newSessionStartsOnTheDefaultLevel(_ level: IntelligenceLevel) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.defaultIntelligenceLevel = level
        let project = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let id = try #require(await store.newSession(in: project))

        let session = try #require(await store.liveSnapshot(id)).session
        let expected = store.routeRemote(purpose: .general, level: level)
        #expect(session.routedLevel == level.rawValue)
        #expect(session.routedPurpose == PromptPurpose.general.rawValue)
        #expect(session.model == expected.model)
        #expect(session.effort == expected.effort)
    }

    @Test func newSessionKeepsTheDefaultPairWhenRoutingIsOff() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.intelligenceRoutingEnabled = false
        let project = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let id = try #require(await store.newSession(in: project))

        let session = try #require(await store.liveSnapshot(id)).session
        #expect(session.routedLevel == nil)
        #expect(session.model == "claude-opus-5-6")
        #expect(session.effort == "xhigh")
    }
}
