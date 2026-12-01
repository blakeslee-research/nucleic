import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The stop a paired phone's rail shows for a chat is the stop this host publishes, and a remote
/// pick leaves the chat's routing note in the same state a pick on the Mac would.
///
/// The regressions these cover: a remote model or effort pick kept the old routing note, so the
/// phone kept reading a `routedLevel` for a pair the chat no longer ran. An unrouted chat published
/// no stop at all, so each device guessed one from the pair and the guesses could differ.
@MainActor
@Suite("Remote Intelligence sync", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct RemoteIntelligenceSyncTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        store.defaultModel = "sonnet"
        store.defaultEffort = "medium"
        store.defaultSupervisorModel = "fable-5"
        store.defaultSupervisorEffort = "max"
        return store
    }

    private func addProject(_ store: AppStore, _ repo: GitTestRepo) async throws -> Project {
        try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
    }

    private func storedSession(_ store: AppStore, _ id: SessionID) async throws -> Session {
        try #require(await store.liveSnapshot(id)).session
    }

    private let routed = RoutingNote(
        purpose: .debugging, level: .deep, reason: "Debugging · Deep — test")

    // MARK: - Manual picks from a phone clear the note

    @Test func remoteModelPickClearsTheRoutingNote() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high", routing: routed)
        #expect(try await storedSession(store, id).routedLevel == IntelligenceLevel.deep.rawValue)

        try await store.setSessionModel(id, "sonnet")

        let session = try await storedSession(store, id)
        #expect(session.model == "sonnet")
        #expect(session.routedLevel == nil)
        #expect(session.routedPurpose == nil)
        #expect(session.routedReason == nil)
    }

    @Test func remoteEffortPickClearsTheRoutingNote() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high", routing: routed)

        try await store.setSessionEffort(id, "low")

        let session = try await storedSession(store, id)
        #expect(session.effort == "low")
        #expect(session.routedLevel == nil)
    }

    /// Orchestra shows as the top of the rail on the Mac, so a phone entering it records the same
    /// Max note, keeping the purpose the chat was routed under.
    @Test func remoteOrchestraRecordsAMaxNote() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high", routing: routed)

        try await store.setSessionEffort(id, OrchestrationMode.effortSentinel)

        let session = try await storedSession(store, id)
        #expect(OrchestrationMode.isOrchestra(session.effort))
        #expect(session.routedLevel == IntelligenceLevel.max.rawValue)
        #expect(session.routedPurpose == PromptPurpose.debugging.rawValue)
    }

    // MARK: - The published stop

    @Test func publishedStopIsTheRecordedOne() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high", routing: routed)

        let session = try await storedSession(store, id)
        #expect(store.railIntelligenceLevel(for: session) == IntelligenceLevel.deep.rawValue)
    }

    /// An unrouted chat publishes the stop the Mac's rail infers, which is what the Mac's rail
    /// itself would call `closestIntelligenceLevel` with.
    @Test func unroutedChatPublishesTheInferredStop() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high")

        let session = try await storedSession(store, id)
        #expect(session.routedLevel == nil)
        let expected = store.closestIntelligenceLevel(
            toModel: "opus",
            effort: EffortLadder.clampedEffort("high", for: "opus", codexPro: store.isCodexPro),
            purpose: .general, backendLock: session.backend,
            anchoredAt: store.defaultIntelligenceLevel)
        #expect(store.railIntelligenceLevel(for: session) == expected.rawValue)
    }

    @Test func unroutedChatPublishesNoStopWithRoutingOff() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.intelligenceRoutingEnabled = false
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high")

        let session = try await storedSession(store, id)
        #expect(store.railIntelligenceLevel(for: session) == nil)
    }

    // MARK: - Rail inference

    @Test func effortRankOrdersTheLadder() {
        let ladder = ["low", "medium", "high", "xhigh", "max", EffortLadder.proEffort]
        let ranks = ladder.map(AppStore.effortRank)
        #expect(ranks == ranks.sorted())
        #expect(Set(ranks).count == ladder.count)
        #expect(AppStore.effortRank("auto") == AppStore.effortRank("high"))
    }

    /// The inference depends only on its inputs, so the Mac's rail and the published summary
    /// agree for the same chat and anchor.
    @Test func closestStopIsStableForAnAnchor() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        for anchor in IntelligenceLevel.allCases {
            let first = store.closestIntelligenceLevel(
                toModel: "opus", effort: "high", purpose: .general, backendLock: .claudeCode,
                anchoredAt: anchor)
            let second = store.closestIntelligenceLevel(
                toModel: "opus", effort: "high", purpose: .general, backendLock: .claudeCode,
                anchoredAt: anchor)
            #expect(first == second)
        }
    }
}
