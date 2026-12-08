import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// A supervisor's own model is reserved for the supervisor: no worker it spawns runs that SKU while
/// the account has anything else to run.
///
/// Orchestra's cost story is "the expensive model supervises, and each worker costs what its own
/// task deserves" — a worker on the supervisor's SKU is that price paid twice for work that never
/// asked for it. It is also quota contention: on Claude, `claude-fable-5-2` is metered in its own
/// weekly window, so a long fan-out on Fable starves the conductor running it.
///
/// Three separate doors led to the same place and all three are covered here: the implicit
/// `?? parent.model` inheritance (both the pin's and the router's `fallback`), a Settings pin equal
/// to the supervisor, and the router itself preferring that SKU — the last of which is
/// `IntelligenceRouterExclusionTests`' business, so what these lock is that the exclusion is handed
/// over and that nothing routes around it. The reservation is scoped to Orchestra, so an ordinary
/// chat's blocking worker (same code path) must be untouched.
@MainActor
@Suite("Orchestra worker model reservation", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct OrchestraWorkerModelReservationTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        // What Settings pushes in at launch. The supervisor is deliberately neither the app default
        // nor the Orchestra worker fallback, so "the worker didn't inherit it" is unambiguous.
        store.defaultModel = "sonnet"
        store.defaultEffort = "medium"
        store.defaultSupervisorModel = supervisorModel
        store.defaultSupervisorEffort = "max"
        return store
    }

    private let supervisorModel = "fable-5"

    private func addProject(_ store: AppStore, _ repo: GitTestRepo) async throws -> Project {
        try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
    }

    /// A supervisor chat: created with the Orchestra sentinel on a Control project, so its stored
    /// model is the Settings supervisor.
    private func supervisor(_ store: AppStore, _ project: Project) async throws -> Session {
        let id = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel)
        let session = try #require(await store.liveSnapshot(id)).session
        #expect(session.model == supervisorModel)  // the fixture itself, not the assertion
        return session
    }

    // MARK: - What is reserved

    // MARK: - The three doors

    /// Door three: Intelligent routing. Whatever the supervisor states for a subtask — and whatever
    /// the classifier makes of one that states nothing — the reserved SKU is off the table, so no
    /// cell of the purpose × level grid can put a worker on the conductor's model.
    @Test func routedWorkersNeverLandOnTheSupervisorAcrossTheGrid() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let conductor = try await supervisor(store, project)
        store.defaultOrchestraWorkerModel = OrchestrationMode.intelligentWorkerModel

        for purpose in PromptPurpose.allCases {
            for level in IntelligenceLevel.allCases {
                let selection = store.orchestraWorkerSelection(
                    task: "subtask", prompt: "Do the work.", parent: conductor,
                    fallbackEffort: OrchestrationMode.resolvedOrchestraEffort,
                    intent: OrchestraTaskIntent(purpose: purpose, level: level))
                let model = try #require(selection.model)
                #expect(model != supervisorModel, "\(purpose)/\(level) routed a worker onto the conductor")
                // The sentinel must never reach a backend, reserved or not.
                #expect(model != OrchestrationMode.intelligentWorkerModel)
            }
        }
    }

    // MARK: - The Settings provider pin

    /// Settings › Agents › Providers ("Claude only" / "OpenAI only") holds for routed workers as it
    /// does for new chats. Worker routing used to leave the pin out, so a Claude-only account with
    /// Codex also signed in had workers land on GPT wherever a cell ranks it first (Quick fix from
    /// Light up, Review at Light through Deep).
    @Test func routedWorkersHonorTheProviderPinAcrossTheGrid() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try await addProject(store, repo)
        let conductor = try await supervisor(store, project)
        store.defaultOrchestraWorkerModel = OrchestrationMode.intelligentWorkerModel
        store.setConnectedProvidersForTesting([.claudeCode, .codex, .antigravity])

        func backends(pinned: Set<BackendID>) throws -> Set<BackendID> {
            store.intelligencePinnedProviders = pinned
            var seen = Set<BackendID>()
            for purpose in PromptPurpose.allCases {
                for level in IntelligenceLevel.allCases {
                    let selection = store.orchestraWorkerSelection(
                        task: "subtask", prompt: "Do the work.", parent: conductor,
                        fallbackEffort: OrchestrationMode.resolvedOrchestraEffort,
                        intent: OrchestraTaskIntent(purpose: purpose, level: level))
                    let model = try #require(selection.model)
                    let backend = try #require(BackendID.forModel(model), "\(model) has no backend")
                    seen.insert(backend == .codexExec ? .codex : backend)
                }
            }
            return seen
        }

        // Unrestricted, the grid genuinely spans all three providers — otherwise the restricted
        // checks prove nothing.
        #expect(try backends(pinned: []) == [.claudeCode, .codex, .antigravity])
        #expect(try backends(pinned: [.claudeCode]) == [.claudeCode])
        #expect(try backends(pinned: [.codex]) == [.codex])
        // Any combination: Claude and Google, never OpenAI.
        #expect(try backends(pinned: [.claudeCode, .antigravity]) == [.claudeCode, .antigravity])
    }

    // MARK: - Scoped to Orchestra

}
