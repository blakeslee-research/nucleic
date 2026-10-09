import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Whether the knowledge quartet is actually *reachable* by an agent — the two places the
/// wiring can be silently lost after it has been correctly built.
///
/// `KnowledgeWiringTests` covers the bridge itself (each closure reaches the store, the digest
/// renders). What is under test here is exposure:
///
/// 1. **Allowlist parity across `--resume`.** The tools are pre-allowed, so a name missing from
///    `--allowedTools` disables them just as thoroughly as an unregistered handler — and the CLI
///    does not persist `--allowedTools` across `--resume`, so the resumed turn has to re-yield all
///    four names or the tools work exactly once, on turn 1, and then quietly stop.
/// 2. **Relaunch.** A session gets its wiring at creation *and* every time the app rebuilds its
///    controller from the transcript. Losing the second path costs every session the graph the
///    moment Nucleic restarts, which is most of a project's life.
@Suite("Knowledge exposure — allowlist parity and relaunch wiring", .serialized,
       .isolatedContainerSettings)
@MainActor
struct KnowledgeExposureTests {
    /// The four qualified names that must appear in `--allowedTools` whenever a run has handlers.
    private static let qualifiedNames = [
        MCPApprovalServer.qualifiedKnowledgeSearchToolName,
        MCPApprovalServer.qualifiedKnowledgeGetToolName,
        MCPApprovalServer.qualifiedKnowledgeAddToolName,
        MCPApprovalServer.qualifiedKnowledgeEditToolName,
    ]

    private static func handlers() throws -> KnowledgeToolHandlers {
        let store = try KnowledgeStore.inMemory()
        return KnowledgeWiring.handlers(
            resolveStore: { store }, sessionID: SessionID(rawValue: "exposure"))
    }

    // MARK: - GAP A: the allowlist is re-yielded on every resumed turn

    /// The start path: handlers on the `RunSpec` put all four names in the launch allowlist.
    @Test func aRunWithHandlersPreAllowsTheQuartet() throws {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "run-with-knowledge"), worktree: "/repo",
            prompt: AgentInput(parts: []), knowledge: try Self.handlers())

        #expect(ClaudeCodeBackend.knowledgeAllowedToolNames(for: run) == Self.qualifiedNames)
    }

    /// The resume path. Every follow-up Claude turn is a fresh single-shot `--resume` process and
    /// the CLI does not carry `--allowedTools` over, so `ResumeSpec.knowledge` has to survive the
    /// spec conversion and re-produce the same four names. A regression here is invisible on turn
    /// 1 and disables the tools on turn 2 onward.
    @Test func aResumedTurnReYieldsTheSameQuartet() throws {
        let resume = ResumeSpec(
            sessionID: SessionID(rawValue: "resume-with-knowledge"), backendSessionID: "be-1",
            worktree: "/repo", knowledge: try Self.handlers())

        let run = ClaudeCodeBackend.runSpec(forResume: resume)
        #expect(run.knowledge != nil)
        #expect(ClaudeCodeBackend.knowledgeAllowedToolNames(for: run) == Self.qualifiedNames)
    }

    /// The negative on both paths: a session with no graph must not have the names pre-allowed,
    /// or the CLI would offer tools whose only possible answer is `denied`.
    @Test func withoutHandlersNeitherPathPreAllowsAnything() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "run-without-knowledge"), worktree: "/repo",
            prompt: AgentInput(parts: []))
        #expect(ClaudeCodeBackend.knowledgeAllowedToolNames(for: run).isEmpty)

        let resume = ResumeSpec(
            sessionID: SessionID(rawValue: "resume-without-knowledge"), backendSessionID: "be-1",
            worktree: "/repo")
        let resumedRun = ClaudeCodeBackend.runSpec(forResume: resume)
        #expect(resumedRun.knowledge == nil)
        #expect(ClaudeCodeBackend.knowledgeAllowedToolNames(for: resumedRun).isEmpty)
    }

    // MARK: - GAP B: a relaunched session still has the graph

    /// The end-to-end relaunch: a chat created by one `AppStore`, then reached by a *second* store
    /// over the same database and transcripts — the launch path, where the controller comes from
    /// `reconstructController` rather than `createSession`. The turn that store drives must still
    /// carry the handlers to the backend.
    @Test func aReconstructedProjectSessionStillCarriesTheGraph() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("knowledge-exposure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        // The digest provider opens the project's real store on the first turn, so the shared
        // manager has to be rooted in the temp tree before any session runs.
        await KnowledgeStoreManager.shared.setRootDirectory(temp)
        defer { Task { await KnowledgeStoreManager.shared.setRootDirectory(nil) } }

        let dbPath = temp.appendingPathComponent("nucleic.sqlite").path
        let transcriptsDir = temp.appendingPathComponent("transcripts", isDirectory: true)
        let worktrees = GitWorktreeManager()
        let backends = LockedBox([SessionID: ScriptedBackend]())
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let backend = ScriptedBackend { emitter, _ in
                emitter.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-knowledge", model: "m",
                    cwd: session.worktreePath ?? "", toolNames: [])))
                emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
            var all = backends.get()
            all[session.id] = backend
            backends.set(all)
            return backend
        }

        let sessionID: SessionID
        do {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
                transcriptsDir: transcriptsDir, backendFactory: makeBackend)
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            sessionID = try await store.createSession(in: project, title: "chat", prompt: "go")
            await waitFor { store.summaries.first { $0.id == sessionID }?.status == .awaitingInput }
        }

        // Relaunch: fresh store, same DB and transcripts. The controller for this chat can only
        // come from `reconstructController` now.
        let relaunched = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir, backendFactory: makeBackend)
        await relaunched.loadProjects()
        await relaunched.loadSessions()
        #expect(!relaunched.hasControllerForTesting(sessionID))

        await relaunched.sendToSession(sessionID, "again")
        await waitFor { backends.get()[sessionID]?.lastResume != nil }
        let resumed = try #require(backends.get()[sessionID]?.lastResume)
        #expect(resumed.knowledge != nil)
        // The tools are only half of it — a session never told the graph exists will not use it,
        // and the briefing paragraph rides on the same wiring.
        let appended = try #require(resumed.appendSystemPrompt)
        #expect(appended.contains("nucleic_knowledge_search"))
    }

    /// The wiring decision itself, at both project kinds. `createSession` and
    /// `reconstructController` are the only two callers and both delegate here, so this is what
    /// makes "every session of a real project, and no Scratch chat" true on both paths.
    @Test func wiringIsPresentForARealProjectAndAbsentForScratch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("knowledge-wiring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: temp.appendingPathComponent("transcripts", isDirectory: true)
        ) { _ in ScriptedBackend { _, _ in } }
        let sessionID = SessionID(rawValue: "wiring-probe")

        let real = store.knowledgeWiring(for: sessionID, in: repo.project())
        #expect(real.handlers != nil)
        #expect(real.digest != nil)

        // The reserved ephemeral pseudo-project has no DB row: a store keyed on it would file an
        // orphan graph under a project nothing ever deletes.
        let scratch = store.knowledgeWiring(for: sessionID, in: store.ephemeralProject)
        #expect(scratch.handlers == nil)
        #expect(scratch.digest == nil)
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 5000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }
}
