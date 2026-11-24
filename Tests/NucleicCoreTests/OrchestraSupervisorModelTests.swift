import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// An Orchestra chat runs the supervisor configured in Settings — on its first turn and on every
/// turn after it.
///
/// The regression these cover: a chat *created* in Orchestra took the Settings supervisor, while a
/// chat *switched* into it in-session took whatever the Intelligence rail had routed its Max stop
/// to, and nothing stopped the rail from moving afterwards. So the model the composer showed, and
/// the model the supervisor actually ran, drifted away from Settings after the opening turn.
///
/// Both entry points now resolve through `orchestraSupervisorSelection`, and the model is pinned
/// for the life of the chat at the one chokepoint every surface goes through
/// (`SessionController.setModel`/`setEffort`) — so the assertions here stand in for the Mac's rail
/// and menus, a paired phone's rail, and a peer Mac alike.
@MainActor
@Suite("Orchestra supervisor model", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct OrchestraSupervisorModelTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        // What the app pushes in from Settings at launch. The supervisor is deliberately neither
        // the app default nor anything the router would land on, so a test that reads it back is
        // reading Settings and not a coincidence.
        store.defaultModel = "sonnet"
        store.defaultEffort = "medium"
        store.defaultSupervisorModel = "fable-5"
        store.defaultSupervisorEffort = "max"
        return store
    }

    /// What an Orchestra chat should store: the Settings model, and the sentinel qualified with
    /// the Settings supervisor effort.
    private let supervisorModel = "fable-5"
    private var supervisorEffort: String { OrchestrationMode.qualifiedEffortSentinel("max") }

    private func addProject(_ store: AppStore, _ repo: GitTestRepo) async throws -> Project {
        try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
    }

    private func storedSession(_ store: AppStore, _ id: SessionID) async throws -> Session {
        try #require(await store.liveSnapshot(id)).session
    }

    // MARK: - Both ways into the mode agree

    @Test func chatCreatedInOrchestraRunsTheSettingsSupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)

        let id = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            model: "opus",  // the composer's pick — a supervisor ignores it
            effort: OrchestrationMode.effortSentinel)

        let session = try await storedSession(store, id)
        #expect(session.model == supervisorModel)
        #expect(session.effort == supervisorEffort)
    }

    /// The in-session rail's resisted overrun. Previously this kept the chat's current model and
    /// stored the bare sentinel, which is exactly how a chat ended up supervising on a model
    /// Settings never named.
    @Test func switchingIntoOrchestraAppliesTheSettingsSupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high")
        store.openSessionID = id

        await store.setOpenSessionOrchestra()

        let session = try await storedSession(store, id)
        #expect(session.model == supervisorModel)
        #expect(session.effort == supervisorEffort)
        #expect(store.openSession?.model == supervisorModel)
    }

    // MARK: - Locked for the life of the chat

    @Test func supervisorModelAndModeAreLockedInSession() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel)
        store.openSessionID = id

        // The rail's ordinary stops, the fallback menus, and a typed `/override:` all land here.
        await store.setOpenSessionModel("opus")
        await store.setOpenSessionEffort("high")

        let session = try await storedSession(store, id)
        #expect(session.model == supervisorModel)
        #expect(session.effort == supervisorEffort)
        #expect(store.openSession?.model == supervisorModel)
        #expect(store.openSession?.effort == supervisorEffort)
    }

    /// A peer Mac or a phone reaching the same chat over the wire gets the same answer — the gate
    /// lives in the controller, not in any one composer.
    @Test func remoteModelAndEffortChangesAreRefusedForASupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel)

        try await store.setSessionModel(id, "opus")
        try await store.setSessionEffort(id, "high")

        let session = try await storedSession(store, id)
        #expect(session.model == supervisorModel)
        #expect(session.effort == supervisorEffort)
    }

    /// The phone's in-session rail. Refused rather than applied, so the rail springs back with a
    /// reason instead of quietly dropping the fan-out and re-pointing the supervisor.
    @Test func remoteIntelligenceRailIsRefusedForASupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel)

        await #expect(throws: WireError.self) {
            try await store.setSessionIntelligence(id, level: IntelligenceLevel.quick.rawValue)
        }
        let session = try await storedSession(store, id)
        #expect(session.model == supervisorModel)
        #expect(session.effort == supervisorEffort)
    }

    // MARK: - The sentinel over the wire names the mode, not a pair

    /// A remote asking for Orchestra gets *this* host's supervisor: the fan-out runs here, so the
    /// choice is resolved here rather than trusting whatever the sender computed.
    @Test func remoteOrchestraSentinelResolvesTheHostSupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high")

        try await store.setSessionEffort(id, OrchestrationMode.effortSentinel)

        let session = try await storedSession(store, id)
        #expect(session.model == supervisorModel)
        #expect(session.effort == supervisorEffort)
    }

    // MARK: - Off Control, nothing changes

    /// Orchestra is gated to Nucleic Control projects, so entering it elsewhere is a no-op — and
    /// an ordinary chat's model stays freely settable, which is what the lock must not disturb.
    @Test func orchestraIsRefusedOffControlAndOrdinaryChatsStaySettable() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "", model: "opus", effort: "high")
        store.openSessionID = id

        await store.setOpenSessionOrchestra()
        var session = try await storedSession(store, id)
        #expect(session.model == "opus")
        #expect(session.effort == "high")

        await store.setOpenSessionModel("sonnet")
        await store.setOpenSessionEffort("medium")
        session = try await storedSession(store, id)
        #expect(session.model == "sonnet")
        #expect(session.effort == "medium")
    }
}
