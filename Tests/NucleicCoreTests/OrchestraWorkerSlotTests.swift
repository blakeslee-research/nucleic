import Foundation
import Testing

@testable import NucleicCore

/// A one-shot gate: `wait()` suspends until `open()` (and returns immediately once open).
private actor SlotTestGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

/// An `AgentBackend` whose run parks mid-turn until `interrupt()` (or `shutdown()`) arrives, then
/// settles as interrupted — the shape of an Orchestra worker whose supervisor dies mid-`join()`:
/// the spawn path must interrupt it (its result has nowhere to go) rather than let it run on.
private final class InterruptParkingBackend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode

    let capabilities = BackendCapabilities(
        interactiveApprovals: true,
        allowAlwaysScopes: [.session, .toolName],
        canModifyToolInput: true,
        partialMessageStreaming: false,
        emitsThinking: false,
        emitsFileChangeEvents: false,
        nativeResume: true,
        sandboxModes: [],
        followUpWhileRunning: false)

    private let gate = SlotTestGate()
    /// Set once `interrupt()` was called — the assertion hook for "the worker was stopped".
    let interrupted = LockedBox(false)

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        stream(sessionID: run.sessionID, cwd: run.worktree)
    }

    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        stream(sessionID: resume.sessionID, cwd: resume.worktree)
    }

    private func stream(sessionID: SessionID, cwd: String) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let gate = self.gate
            let task = Task {
                var seq: UInt64 = 0
                func emit(_ kind: AgentEvent.Kind) {
                    seq += 1
                    continuation.yield(AgentEvent(
                        sessionID: sessionID, seq: seq, at: Date(timeIntervalSince1970: 1_700_000_000),
                        backend: Self.id, nativeType: nil, kind: kind))
                }
                emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-parked", model: "m", cwd: cwd, toolNames: [])))
                await gate.wait()  // mid-turn park; only interrupt()/shutdown() releases it
                emit(.runFinished(RunFinished(outcome: .interrupted)))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func send(_ input: AgentInput) async throws {}
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func interrupt() async {
        interrupted.set(true)
        await gate.open()
    }
    func shutdown() async { await gate.open() }
}

/// Emits a fatal Error state without a `runFinished` bookend, then deliberately leaves its stream
/// open. A worker is already terminal at the error event; supervision must not depend on a terminal
/// event that a malformed backend may never send.
private final class LingeringFatalErrorBackend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode

    let capabilities = InterruptParkingBackend().capabilities
    private let streamCloseGate = SlotTestGate()
    let emittedError = LockedBox(false)

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        stream(sessionID: run.sessionID, cwd: run.worktree)
    }

    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        stream(sessionID: resume.sessionID, cwd: resume.worktree)
    }

    private func stream(sessionID: SessionID, cwd: String) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(AgentEvent(
                    sessionID: sessionID, seq: 1,
                    at: Date(timeIntervalSince1970: 1_700_000_000), backend: Self.id,
                    nativeType: nil,
                    kind: .sessionStarted(SessionStarted(
                        backendSessionID: "be-fatal", model: "m", cwd: cwd, toolNames: []))))
                continuation.yield(AgentEvent(
                    sessionID: sessionID, seq: 2,
                    at: Date(timeIntervalSince1970: 1_700_000_001), backend: Self.id,
                    nativeType: nil,
                    kind: .error(AgentError(
                        recoverable: false, message: "worker backend failed"))))
                emittedError.set(true)
                await streamCloseGate.wait()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func send(_ input: AgentInput) async throws {}
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func interrupt() async {}
    func shutdown() async { await streamCloseGate.open() }
    func closeStream() async { await streamCloseGate.open() }
}

@MainActor
// Serialized + isolated settings for the same reasons as AppStoreTests: @MainActor timing
// assertions, and controlled-project registration touching the container-service settings.
@Suite("Orchestra worker slots — cancellation", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct OrchestraWorkerSlotTests {
    private func makeStore(
        repo: GitTestRepo, backend: @escaping @Sendable (Session) -> any AgentBackend
    ) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: backend)
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    // MARK: - The slot gate itself

    /// A queued spawn whose supervisor dies must leave the queue: cancelling the parked task
    /// removes its waiter, `acquire` reports no slot, and the gate's bookkeeping stays intact
    /// for later acquires.
    @Test func cancelledWaiterIsRemovedAndAcquireReturnsFalse() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        store.defaultOrchestraMaxConcurrentWorkers = 1

        #expect(await store.acquireOrchestraWorkerSlot())  // occupy the only slot
        let parked = Task { @MainActor in await store.acquireOrchestraWorkerSlot() }
        await waitFor { store.orchestraWorkerWaiterCount == 1 }
        #expect(store.orchestraWorkerWaiterCount == 1)

        parked.cancel()
        #expect(await parked.value == false)  // no slot handed to the dead caller
        #expect(store.orchestraWorkerWaiterCount == 0)  // and its waiter is gone, not a ghost
        #expect(store.orchestraWorkersRunning == 1)  // the running count never moved

        // The gate still works: release the held slot, a fresh acquire succeeds immediately.
        store.releaseOrchestraWorkerSlot()
        #expect(await store.acquireOrchestraWorkerSlot())
        store.releaseOrchestraWorkerSlot()
        #expect(store.orchestraWorkersRunning == 0)
    }

    // MARK: - The spawn path (non-blocking)

    /// Teardown interrupts a worker that is mid-turn (its result now has nowhere to go), so it is
    /// stopped rather than left running, and its concurrency slot comes back.
    @Test func teardownInterruptsRunningWorkerAndFreesSlot() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let backends = LockedBox([InterruptParkingBackend]())
        let store = makeStore(repo: repo) { _ in
            let backend = InterruptParkingBackend()
            backends.set(backends.get() + [backend])
            return backend
        }

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "long job", prompt: "work forever", readOnly: true),
            parent: parent, project: project)
        guard case .spawned = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        // Wait until the worker is mid-turn (its backend is parked, holding a slot).
        await waitFor { store.orchestraWorkersRunning == 1 && store.summaries.count == 2 }
        #expect(store.orchestraWorkersRunning == 1)
        let worker = try #require(backends.get().last)
        #expect(!worker.interrupted.get())

        // The supervisor's turn ends while the worker runs → teardown interrupts it.
        await store.teardownOrchestra(supervisor: parentID)
        await waitFor { worker.interrupted.get() }
        #expect(worker.interrupted.get())  // the worker was actively stopped, not abandoned
        await waitFor { store.orchestraWorkersRunning == 0 }
        #expect(store.orchestraWorkersRunning == 0)  // the slot came back
    }

    /// A fatal worker event is enough to wake `nucleic_supervise`, even if the backend never emits
    /// `runFinished` and keeps its transport open. This is the live Error-state path the supervisor
    /// otherwise could not learn about.
    @Test func fatalErrorNotifiesSupervisorBeforeBackendStreamCloses() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let backends = LockedBox([LingeringFatalErrorBackend]())
        let store = makeStore(repo: repo) { _ in
            let backend = LingeringFatalErrorBackend()
            backends.set(backends.get() + [backend])
            return backend
        }

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session
        let spawn = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "fail", prompt: "encounter an error", readOnly: true),
            parent: parent, project: project)
        guard case .spawned(let workerID, _, _) = spawn else {
            Issue.record("expected .spawned, got \(spawn)")
            return
        }

        let backend = try #require(backends.get().last)
        await waitFor {
            backend.emittedError.get()
                && store.summaries.first { $0.id == workerID }?.status == .error
                && store.orchestraWorkersRunning == 0
                && !store.hasLiveOrchestraWorkers(parentID)
        }
        guard store.orchestraWorkersRunning == 0, !store.hasLiveOrchestraWorkers(parentID) else {
            Issue.record("fatal Error did not settle the Orchestra worker while its stream lingered")
            await backend.closeStream()
            await store.teardownOrchestra(supervisor: parentID)
            return
        }

        let supervised = await store.superviseOrchestra(supervisor: parentID)
        #expect(supervised.remainingRunning == 0)
        #expect(supervised.events.contains { event in
            if case .failed(let id, _, _, let message) = event {
                return id == workerID && message == "worker backend failed"
            }
            return false
        })

        await backend.closeStream()
        await store.teardownOrchestra(supervisor: parentID)
    }

    // MARK: - Worker model selection (Intelligent)

    // MARK: - Plan delegation

    // MARK: - The blocking worker path (non-Orchestra, Control projects)

    /// The non-Orchestra managed worker is **blocking**: `runBlockingWorker` runs the worker to
    /// completion and returns its final reply inline (a drop-in for native Task), then archives the
    /// worker session (nothing resumes it) while keeping its `spawnedBy` link so it rolls up under the
    /// parent in the Workers panel.
    @Test func blockingWorkerRunsToCompletionAndReturnsFinalReply() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in
            ScriptedBackend { e, _ in
                e.emit(.assistantText(
                    TextChunk(messageID: "m1", text: "Found the bug in Foo.swift.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "chat", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        let result = await store.runBlockingWorker(
            OrchestraWorkerRequest(task: "hunt", prompt: "find the bug"),
            parent: parent, project: project)

        guard case .completed(let workerID, let title, _, let output) = result else {
            Issue.record("expected .completed, got \(result)")
            return
        }
        #expect(output == "Found the bug in Foo.swift.")  // the worker's report, returned inline
        #expect(title == "hunt")
        #expect(store.summaries.contains { $0.id == workerID })  // it ran as a real observed session
        #expect(store.summaries.first { $0.id == workerID }?.spawnedBySessionID == parentID)
        await waitFor { store.summaries.first { $0.id == workerID }?.archived == true }
        #expect(store.summaries.first { $0.id == workerID }?.archived == true)
    }

}
