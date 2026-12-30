import Foundation
import HydrangeaProtocol
import NucleicProjection
import Testing

@testable import NucleicCore

/// Fast mode is chosen per chat, read at each launch, and shared by an Orchestra's whole fan-out.
@MainActor
@Suite("Fast mode", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct FastModeTests {
    /// Every launch a chat made, in order: the model it ran and whether it asked for fast mode.
    private struct Launch: Equatable {
        let model: String?
        let fast: Bool
    }

    private final class RecordingBackend: AgentBackend, @unchecked Sendable {
        static let id = BackendID.claudeCode
        let inner: ScriptedBackend
        let session: SessionID
        let launches: LockedBox<[SessionID: [Launch]]>
        var capabilities: BackendCapabilities { inner.capabilities }

        init(session: SessionID, launches: LockedBox<[SessionID: [Launch]]>) {
            self.session = session
            self.launches = launches
            inner = ScriptedBackend { emitter, _ in
                emitter.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "native-\(session.rawValue)", model: "m", cwd: "",
                    toolNames: [])))
                emitter.emit(.assistantText(TextChunk(messageID: "r", text: "done", isPartial: false)))
                emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        private func record(_ launch: Launch) {
            var all = launches.get()
            all[session, default: []].append(launch)
            launches.set(all)
        }
        func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
            record(Launch(model: run.model, fast: run.fastMode))
            return inner.start(run)
        }
        func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
            record(Launch(model: resume.model, fast: resume.fastMode))
            return inner.resume(resume)
        }
        func send(_ input: AgentInput) async throws { try await inner.send(input) }
        func respond(
            to approvalID: ApprovalID, _ decision: Decision, by responder: String
        ) async throws {
            try await inner.respond(to: approvalID, decision, by: responder)
        }
        func interrupt() async {}
        func shutdown() async { await inner.shutdown() }
    }

    private let launches = LockedBox<[SessionID: [Launch]]>([:])

    private func makeStore(_ repo: GitTestRepo) async throws -> (AppStore, Project) {
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let launches = launches
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts"),
            now: now,
            backendFactory: { RecordingBackend(session: $0.id, launches: launches) })
        store.defaultSupervisorModel = "claude-fable-5-2"
        store.defaultOrchestraWorkerModel = "claude-opus-5-6"
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        return (store, project)
    }

    private func waitForLaunches(_ id: SessionID, _ count: Int) async -> [Launch] {
        for _ in 0..<500 where (launches.get()[id]?.count ?? 0) < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return launches.get()[id] ?? []
    }

    private func settle(_ store: AppStore, _ id: SessionID) async {
        for _ in 0..<500 {
            if let status = await store.liveSnapshot(id)?.session.status, !status.hasTurnInFlight {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Models

    @Test func onlyModelsWithAFastTierAreServed() {
        #expect(FastMode.servingModel(for: "claude-fable-5-2") == "claude-fable-5-2")
        #expect(FastMode.servingModel(for: "claude-opus-5-6") == "claude-opus-5-5")
        for other in ["claude-sonnet-5-6", "claude-haiku-5-5", "claude-opus-4-8", "gpt-6-astra"] {
            #expect(FastMode.servingModel(for: other) == nil)
            #expect(FastMode.runModel(for: other, fastMode: true) == other)
        }
        #expect(FastMode.runModel(for: "claude-opus-5-6", fastMode: false) == "claude-opus-5-6")
        // The stand-in keeps the 1M window its chat was using.
        #expect(AgentContextWindowSettings.isClaudeOneMillionModel(
            FastMode.servingModel(for: "claude-opus-5-6")))
    }

    // MARK: Per chat, between turns

    @Test func theToggleAppliesFromTheNextTurnAndKeepsTheChosenModel() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (store, project) = try await makeStore(repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "one", model: "claude-opus-5-6", useWorktree: false)
        store.openSessionID = id
        #expect(await waitForLaunches(id, 1) == [Launch(model: "claude-opus-5-6", fast: false)])
        await settle(store, id)

        await store.setOpenSessionFastMode(true)
        #expect(store.openSession?.fastMode == true)
        await store.sendToSession(id, "two")
        #expect(await waitForLaunches(id, 2).last == Launch(model: "claude-opus-5-5", fast: true))
        await settle(store, id)
        #expect(await store.liveSnapshot(id)?.session.model == "claude-opus-5-6")

        await store.setOpenSessionFastMode(false)
        await store.sendToSession(id, "three")
        #expect(await waitForLaunches(id, 3).last == Launch(model: "claude-opus-5-6", fast: false))
        await settle(store, id)
    }

    @Test func aModelWithoutAFastTierRunsAtStandardSpeed() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (store, project) = try await makeStore(repo)
        let id = try await store.createSession(
            in: project, title: "chat", prompt: "one", model: "claude-sonnet-5-6",
            useWorktree: false, fastMode: true)
        #expect(await waitForLaunches(id, 1) == [Launch(model: "claude-sonnet-5-6", fast: false)])
        await settle(store, id)
        #expect(await store.liveSnapshot(id)?.session.fastMode == true)
    }

    // MARK: Orchestra

    /// The worker reads the supervisor's speed when it spawns, not the one the supervisor was created
    /// with: `parent` below is the stale record a bound handler really passes.
    @Test func workersFollowTheSupervisorLive() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let (store, project) = try await makeStore(repo)
        let supervisorID = try await store.createSession(
            in: project, title: "supervisor", effort: OrchestrationMode.effortSentinel)
        let captured = try #require(await store.liveSnapshot(supervisorID)).session
        #expect(!captured.fastMode)

        await store.setSessionFastMode(supervisorID, true)
        let spawned = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "inspect", prompt: "look", readOnly: true),
            parent: captured, project: project)
        guard case .spawned(let worker, _, _) = spawned else {
            Issue.record("expected a worker, got \(spawned)")
            return
        }
        #expect(await waitForLaunches(worker, 1) == [Launch(model: "claude-opus-5-5", fast: true)])
        await settle(store, worker)

        // The supervisor itself, whose model the mode locks, still takes the change.
        await store.sendToSession(supervisorID, "go")
        #expect(
            await waitForLaunches(supervisorID, 1) == [Launch(model: "claude-fable-5-2", fast: true)])
        await settle(store, supervisorID)

        // Turning it off reaches the worker that already exists.
        await store.setSessionFastMode(supervisorID, false)
        #expect(await store.liveSnapshot(worker)?.session.fastMode == false)
        #expect(await store.liveSnapshot(supervisorID)?.session.fastMode == false)
    }

    // MARK: Other devices

    @Test func theCommandAndFacetsRoundTrip() throws {
        let command = NucleicAppCommand.setFastMode(
            session: NucleicProjectionSessionKey(hostID: "mac", sessionID: SessionID(rawValue: "s")),
            enabled: true)
        let request = NucleicAppRequest(requestID: "r", command: command)
        #expect(try NucleicAppRequest(jsonValue: request.jsonValue()) == request)

        // Offered only to an owner that advertises it.
        #expect(NucleicCommandsFacet.current.accepts(\.fastMode))
        #expect(!NucleicCommandsFacet(markSessionDone: 1).accepts(\.fastMode))

        let facets = NucleicFacetCodec.setting(
            NucleicSessionFacet(fastMode: true), namespace: NucleicFacetNamespace.session)
        #expect(
            NucleicFacetCodec.decode(
                NucleicSessionFacet.self, from: facets, namespace: NucleicFacetNamespace.session)
                .value?.fastMode == true)
    }

    @Test func aStartFromAnotherDeviceSaysNothingAtStandardSpeed() throws {
        let plain = StartChatRequest(projectID: ProjectID(rawValue: "p"), message: "hi")
        let text = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(!text.contains("fastMode"))
        let fast = StartChatRequest(
            projectID: ProjectID(rawValue: "p"), message: "hi", fastMode: true)
        let decoded = try JSONDecoder().decode(
            StartChatRequest.self, from: JSONEncoder().encode(fast))
        #expect(decoded.fastMode == true)
    }
}
