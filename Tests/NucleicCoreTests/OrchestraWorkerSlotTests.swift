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

/// Reports an interrupted terminal outcome but deliberately keeps its transport stream open. This
/// models harnesses whose process/stdio teardown lags the already-canonical turn result: Orchestra
/// must settle the worker from that result instead of treating transport lifetime as work lifetime.
private final class LingeringInterruptedBackend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode

    let capabilities = InterruptParkingBackend().capabilities
    private let interruptGate = SlotTestGate()
    private let streamCloseGate = SlotTestGate()
    let emittedTerminal = LockedBox(false)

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
                        backendSessionID: "be-lingering", model: "m", cwd: cwd, toolNames: []))))
                await interruptGate.wait()
                continuation.yield(AgentEvent(
                    sessionID: sessionID, seq: 2,
                    at: Date(timeIntervalSince1970: 1_700_000_001), backend: Self.id,
                    nativeType: nil,
                    kind: .runFinished(RunFinished(outcome: .interrupted))))
                emittedTerminal.set(true)
                // Transport cleanup arriving after the terminal outcome must not resurrect this
                // chat as Running while the stream lingers.
                continuation.yield(AgentEvent(
                    sessionID: sessionID, seq: 3,
                    at: Date(timeIntervalSince1970: 1_700_000_002), backend: Self.id,
                    nativeType: "transport_cleanup",
                    kind: .raw(Raw(native: .string("stdio closing")))))
                await streamCloseGate.wait()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func send(_ input: AgentInput) async throws {}
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func interrupt() async { await interruptGate.open() }
    func shutdown() async {
        await interruptGate.open()
        await streamCloseGate.open()
    }
    func closeStream() async { await streamCloseGate.open() }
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

    /// A cancelled waiter must not strand the ones queued behind it: after B is cancelled,
    /// releasing A's slot wakes C, which acquires normally.
    @Test func cancelledWaiterDoesNotStrandLaterWaiters() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        store.defaultOrchestraMaxConcurrentWorkers = 1

        #expect(await store.acquireOrchestraWorkerSlot())  // A holds the slot
        let b = Task { @MainActor in await store.acquireOrchestraWorkerSlot() }
        await waitFor { store.orchestraWorkerWaiterCount == 1 }
        let c = Task { @MainActor in await store.acquireOrchestraWorkerSlot() }
        await waitFor { store.orchestraWorkerWaiterCount == 2 }

        b.cancel()
        #expect(await b.value == false)
        #expect(store.orchestraWorkerWaiterCount == 1)  // only C remains queued

        store.releaseOrchestraWorkerSlot()  // A ends → the freed slot must reach C, not vanish
        #expect(await c.value == true)
        #expect(store.orchestraWorkersRunning == 1)
        store.releaseOrchestraWorkerSlot()
    }

    /// Cancellation is honored even when no parking would occur: a spawn task cancelled before
    /// (or while) acquiring never takes a slot — including under an unlimited (`<= 0`) cap.
    @Test func preCancelledAcquireNeverTakesASlot() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }

        for cap in [4, 0] {
            store.defaultOrchestraMaxConcurrentWorkers = cap
            let task = Task { @MainActor in await store.acquireOrchestraWorkerSlot() }
            task.cancel()
            #expect(await task.value == false)
            #expect(store.orchestraWorkersRunning == 0)
        }
    }

    // MARK: - The spawn path (non-blocking)

    /// A spawn is non-blocking: it returns a `worker_id` immediately (creating the worker session),
    /// and the worker's run parks on the cap *inside its own task* — never blocking the spawn call.
    /// When the supervisor's turn ends before a slot frees, teardown cancels that queued run, so the
    /// worker never starts and settles as interrupted without being silently archived.
    @Test func queuedWorkerParksThenTeardownCancelsItBeforeItRuns() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        store.defaultOrchestraMaxConcurrentWorkers = 1

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        // An idle parent (empty prompt starts no run) to hang the spawn off.
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        #expect(await store.acquireOrchestraWorkerSlot())  // occupy the only slot

        // The spawn returns at once with a worker_id, even though no slot is free.
        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "scan", prompt: "check it"),
            parent: parent, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        #expect(store.summaries.contains { $0.id == workerID })  // the worker session exists
        // Its run task parks on the cap (the manual hold owns the only slot).
        await waitFor { store.orchestraWorkerWaiterCount == 1 }
        #expect(store.orchestraWorkerWaiterCount == 1)

        // The supervisor's turn ends: teardown cancels the queued worker's run task, so it leaves the
        // queue without ever starting, and remains visible as an interrupted subsession.
        await store.teardownOrchestra(supervisor: parentID)
        await waitFor { store.orchestraWorkerWaiterCount == 0 }
        #expect(store.orchestraWorkerWaiterCount == 0)
        #expect(store.orchestraWorkersRunning == 1)  // only the manual hold; the worker took no slot
        await waitFor { store.summaries.first { $0.id == workerID }?.status == .interrupted }
        #expect(store.summaries.first { $0.id == workerID }?.archived == false)
        store.releaseOrchestraWorkerSlot()
    }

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
            OrchestraWorkerRequest(task: "long job", prompt: "work forever"),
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

    /// An interrupted terminal event is decisive even when the backend stream lingers afterward.
    /// The coordinator reports the failure and frees the slot, so `nucleic_supervise` cannot wait
    /// forever on transport teardown for a chat the system already knows is no longer in progress.
    @Test func interruptedWorkerSettlesBeforeItsBackendStreamCloses() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let backends = LockedBox([LingeringInterruptedBackend]())
        let store = makeStore(repo: repo) { _ in
            let backend = LingeringInterruptedBackend()
            backends.set(backends.get() + [backend])
            return backend
        }

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session
        let spawn = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "interrupt me", prompt: "keep working"),
            parent: parent, project: project)
        guard case .spawned(let workerID, _, _) = spawn else {
            Issue.record("expected .spawned, got \(spawn)")
            return
        }

        await waitFor { store.orchestraWorkersRunning == 1 }
        let backend = try #require(backends.get().last)
        await store.interruptSession(workerID)
        await waitFor { backend.emittedTerminal.get() }
        #expect(backend.emittedTerminal.get())
        // The stream is intentionally still open here. The terminal event alone must retire every
        // Orchestra notion of liveness and make supervision return a failed event.
        await waitFor {
            store.orchestraWorkersRunning == 0 && !store.hasLiveOrchestraWorkers(parentID)
        }
        guard store.orchestraWorkersRunning == 0 else {
            Issue.record("interrupted worker kept its Orchestra slot while transport lingered")
            await backend.closeStream()
            await store.teardownOrchestra(supervisor: parentID)
            return
        }
        #expect(!store.hasLiveOrchestraWorkers(parentID))
        let supervised = await store.superviseOrchestra(supervisor: parentID)
        #expect(supervised.remainingRunning == 0)
        #expect(supervised.events.contains { event in
            if case .failed(let id, _, _, _) = event { return id == workerID }
            return false
        })
        #expect(store.summaries.first { $0.id == workerID }?.status.hasTurnInFlight == false)

        await backend.closeStream()
        await store.teardownOrchestra(supervisor: parentID)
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
            OrchestraWorkerRequest(task: "fail", prompt: "encounter an error"),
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

    /// With **Intelligent** selected, each worker is routed from its own task rather than pinned to
    /// one SKU — and, load-bearing, the sentinel is resolved to a real model. Passing it through as
    /// `--model` would hand the backend a SKU no provider knows.
    @Test func intelligentWorkerModelRoutesPerTaskAndNeverLeaksTheSentinel() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        store.defaultOrchestraWorkerModel = OrchestrationMode.intelligentWorkerModel
        // Both lanes connected, so routing can pick either provider's candidate.
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        // A one-line typo fix and a substantial backend task must not resolve to the same thing on a
        // per-task router — that difference IS the feature.
        let quick = store.orchestraWorkerSelection(
            task: "fix typo", prompt: "Fix the typo in the README heading.",
            parent: parent, fallbackEffort: OrchestrationMode.resolvedOrchestraEffort)
        let heavy = store.orchestraWorkerSelection(
            task: "build the API",
            prompt: "Implement the server endpoint, its data model, and the algorithm behind it.",
            parent: parent, fallbackEffort: OrchestrationMode.resolvedOrchestraEffort)

        for selection in [quick, heavy] {
            let model = try #require(selection.model)
            #expect(model != OrchestrationMode.intelligentWorkerModel)
            #expect(BackendID.forModel(model) != nil)  // a real, runnable SKU
            #expect(selection.routing != nil)  // provenance recorded for "why this model"
        }
        #expect(quick.routing?.purpose == .quickFix)
        #expect(heavy.routing?.purpose == .backendImpl)

        // A pinned SKU is passed straight through, with the caller's effort and no routing note.
        store.defaultOrchestraWorkerModel = "claude-haiku-4-5"
        let pinned = store.orchestraWorkerSelection(
            task: "fix typo", prompt: "Fix the typo.", parent: parent, fallbackEffort: "xhigh")
        #expect(pinned.model == "claude-haiku-4-5")
        #expect(pinned.effort == "xhigh")
        #expect(pinned.routing == nil)
    }

    /// The supervisor decomposed the work, so when it states a task's purpose and effort those are
    /// what route the worker — the classifier is not consulted at all. The task text here is chosen
    /// to classify *against* the stated intent, so a route matching the supervisor can only mean its
    /// word won.
    @Test func supervisorStatedIntentRoutesInsteadOfTheClassifier() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        store.defaultOrchestraWorkerModel = OrchestrationMode.intelligentWorkerModel
        store.defaultIntelligenceLevel = .light
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        // Text a classifier reads as a trivial typo fix; the supervisor knows better.
        let task = "fix typo"
        let prompt = "Fix the typo in the README heading."
        let classified = store.orchestraWorkerSelection(
            task: task, prompt: prompt, parent: parent, fallbackEffort: nil)
        #expect(classified.routing?.purpose == .quickFix)  // …and it does read it that way
        #expect(classified.routing?.level == .light)  // omitted effort → the Settings-wide default

        let stated = store.orchestraWorkerSelection(
            task: task, prompt: prompt, parent: parent, fallbackEffort: nil,
            intent: OrchestraTaskIntent(purpose: .debugging, level: .max))
        // Same task text, opposite routing key — the supervisor's word, not the prose, chose it.
        // (What SKU that key buys is the router's business and depends on the user's connected
        // providers; `IntelligenceRoutingTests` owns the matrix.)
        #expect(stated.routing?.purpose == .debugging)
        #expect(stated.routing?.level == .max)

        // Either field alone is honored; the other still falls back.
        let purposeOnly = store.orchestraWorkerSelection(
            task: task, prompt: prompt, parent: parent, fallbackEffort: nil,
            intent: OrchestraTaskIntent(purpose: .writing))
        #expect(purposeOnly.routing?.purpose == .writing)
        #expect(purposeOnly.routing?.level == .light)
        let levelOnly = store.orchestraWorkerSelection(
            task: task, prompt: prompt, parent: parent, fallbackEffort: nil,
            intent: OrchestraTaskIntent(level: .deep))
        #expect(levelOnly.routing?.purpose == .quickFix)  // back to the classifier
        #expect(levelOnly.routing?.level == .deep)

        // Stating intent never smuggles a model past the sentinel resolution.
        for selection in [stated, purposeOnly, levelOnly] {
            let model = try #require(selection.model)
            #expect(model != OrchestrationMode.intelligentWorkerModel)
            #expect(BackendID.forModel(model) != nil)
        }

        // A pinned worker SKU still wins outright: intent routes Intelligent, it doesn't override
        // an explicit choice the user made in Settings.
        store.defaultOrchestraWorkerModel = "claude-haiku-4-5"
        let pinned = store.orchestraWorkerSelection(
            task: task, prompt: prompt, parent: parent, fallbackEffort: "low",
            intent: OrchestraTaskIntent(purpose: .debugging, level: .max))
        #expect(pinned.model == "claude-haiku-4-5")
        #expect(pinned.effort == "low")
        #expect(pinned.routing == nil)
    }

    /// A spawned worker actually runs the routed model — the selection reaches the created session,
    /// not just the return value.
    @Test func spawnedWorkerSessionUsesTheRoutedModel() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        store.defaultOrchestraWorkerModel = OrchestrationMode.intelligentWorkerModel

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "fix typo", prompt: "Fix the typo in the heading."),
            parent: parent, project: project)
        guard case .spawned(let workerID, _, let model) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        let reported = try #require(model)
        #expect(reported != OrchestrationMode.intelligentWorkerModel)
        let worker = try #require(await store.liveSnapshot(workerID)).session
        #expect(worker.model == reported)
        // Routing provenance rides onto the session, so its info panel can say why this model.
        #expect(worker.routedPurpose == PromptPurpose.quickFix.rawValue)
        #expect(worker.routedReason?.isEmpty == false)

        await store.teardownOrchestra(supervisor: parentID)
    }

    // MARK: - Plan delegation

    /// Submitting a plan spawns a real worker session for EVERY task in EVERY batch at once — batches
    /// stagger when the supervisor *consumes* results, not when work is dispatched — and each worker is
    /// tagged with its batch so the supervisor can wait on one group. Workers beyond the cap queue
    /// rather than being dropped, so a plan wider than the cap still runs in full.
    @Test func delegatePlanSpawnsEveryTaskTaggedWithItsBatch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        store.defaultOrchestraMaxConcurrentWorkers = 1  // narrower than the plan: nothing may be lost

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        let result = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(
                plan: "explore, then build",
                batches: [
                    OrchestraPlanBatch(
                        name: "explore", purpose: "research",
                        tasks: [
                            OrchestraPlanTask(task: "read A", prompt: "read file A"),
                            OrchestraPlanTask(task: "read B", prompt: "read file B"),
                        ]),
                    OrchestraPlanBatch(
                        name: "implement",
                        tasks: [OrchestraPlanTask(task: "build", prompt: "write the code")]),
                ]),
            parent: parent, project: project)

        guard case .dispatched(let batches) = result else {
            Issue.record("expected .dispatched, got \(result)")
            return
        }
        #expect(batches.map(\.name) == ["explore", "implement"])
        #expect(batches[0].workers.count == 2)
        #expect(batches[1].workers.count == 1)
        #expect(batches.allSatisfy { $0.rejected.isEmpty })

        // Every task became a real worker session, cap notwithstanding (3 workers + the supervisor).
        let workerIDs = batches.flatMap(\.workers).map(\.workerID)
        #expect(Set(workerIDs).count == 3)
        for workerID in workerIDs {
            #expect(store.summaries.contains { $0.id == workerID })
        }
        #expect(store.workerSummaries(for: parentID).count == 3)

        // The batch tags reached the coordinator, so a supervise call can wait on one group. Draining
        // reports both batches with the right worker counts.
        let drained = await store.superviseOrchestra(supervisor: parentID)
        let explore = drained.batches.first { $0.name == "explore" }
        let implement = drained.batches.first { $0.name == "implement" }
        #expect(explore != nil)
        #expect(implement != nil)
        #expect((explore?.running ?? 0) + (explore?.completed ?? 0) + (explore?.failed ?? 0) == 2)
        #expect((implement?.running ?? 0) + (implement?.completed ?? 0) + (implement?.failed ?? 0) == 1)

        await store.teardownOrchestra(supervisor: parentID)
    }

    /// Sequences are real dependency chains, not merely a visual grouping: all worker sessions are
    /// acknowledged up front, but each turn starts only after its predecessor reports and receives
    /// exactly that report in its prompt. Four steps pins that execution is iterative rather than a
    /// special-cased pair.
    @Test func delegatePlanSequencePassesReportsThroughArbitraryLengthChain() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let backends = LockedBox([SessionID: ScriptedBackend]())
        let store = makeStore(repo: repo) { session in
            let backend = ScriptedBackend { e, _ in
                e.emit(
                    .assistantText(
                        TextChunk(
                            messageID: "reply-\(session.id.rawValue)",
                            text: "Report from \(session.title)", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
            backends.set(backends.get().merging([session.id: backend]) { _, new in new })
            return backend
        }
        store.defaultOrchestraMaxConcurrentWorkers = 4

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session
        let labels = ["inspect", "design", "build", "review"]

        let result = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(
                plan: "an ordered implementation pipeline",
                sequences: [
                    OrchestraPlanSequence(
                        name: "pipeline", purpose: "inspect through review",
                        tasks: labels.map {
                            OrchestraPlanTask(task: $0, prompt: "Perform the \($0) step")
                        })
                ]),
            parent: parent, project: project)

        guard case .dispatched(let groups) = result,
            let sequence = groups.first, sequence.mode == .sequence
        else {
            Issue.record("expected a dispatched sequence, got \(result)")
            return
        }
        #expect(sequence.workers.map(\.task) == labels)
        #expect(sequence.workers.count == 4)
        #expect(sequence.workers[0].dependsOnWorkerID == nil)
        for index in 1..<sequence.workers.count {
            #expect(
                sequence.workers[index].dependsOnWorkerID
                    == sequence.workers[index - 1].workerID)
        }

        // Waiting on the sequence name waits for its whole registered chain, not just step one.
        let supervised = await store.superviseOrchestra(supervisor: parentID, batch: "pipeline")
        #expect(supervised.awaitedBatchComplete == true)
        #expect(supervised.remainingRunning == 0)

        let workerIDs = sequence.workers.map(\.workerID)
        for (index, workerID) in workerIDs.enumerated() {
            let summary = try #require(store.summaries.first { $0.id == workerID })
            #expect(summary.orchestraSequence?.name == "pipeline")
            #expect(summary.orchestraSequence?.step == index + 1)
            #expect(summary.orchestraSequence?.count == labels.count)
            #expect(
                summary.orchestraSequence?.dependsOnWorkerID
                    == sequence.workers[index].dependsOnWorkerID)

            let prompt = try #require(backends.get()[workerID]?.lastRun?.prompt.plainText)
            #expect(prompt.contains("Perform the \(labels[index]) step"))
            if index == 0 {
                #expect(!prompt.contains("<dependency_report>"))
            } else {
                #expect(prompt.contains("<dependency_report>"))
                #expect(prompt.contains("Report from \(labels[index - 1])"))
            }
        }

        await store.teardownOrchestra(supervisor: parentID)
    }

    /// A plan with no delegable task is refused outright rather than acknowledged, so the supervisor
    /// can't settle into a supervise loop waiting on workers that were never created.
    @Test func delegatePlanDeniesAPlanWithNoTasks() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "supervisor", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        let empty = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(plan: "do it", batches: []), parent: parent, project: project)
        guard case .denied = empty else {
            Issue.record("expected .denied for an empty plan, got \(empty)")
            return
        }

        // A batch whose every task is unusable is likewise a denial, not a half-dispatch: the spawner
        // refuses a blank prompt, so nothing was created and the supervisor is told so.
        let blank = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(
                plan: "do it",
                batches: [
                    OrchestraPlanBatch(
                        name: "explore", tasks: [OrchestraPlanTask(task: "noop", prompt: "   ")])
                ]),
            parent: parent, project: project)
        guard case .denied = blank else {
            Issue.record("expected .denied when no worker could spawn, got \(blank)")
            return
        }
        #expect(store.workerSummaries(for: parentID).isEmpty)
    }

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

    /// An empty prompt is refused rather than spawning an empty worker.
    @Test func blockingWorkerDeniesEmptyPrompt() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo) { _ in ScriptedBackend { _, _ in } }
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let parentID = try await store.createSession(in: project, title: "chat", prompt: "")
        let parent = try #require(await store.liveSnapshot(parentID)).session

        let result = await store.runBlockingWorker(
            OrchestraWorkerRequest(task: "noop", prompt: "   "),
            parent: parent, project: project)
        guard case .denied = result else {
            Issue.record("expected .denied, got \(result)")
            return
        }
    }

    /// Enforcement gate: on a Nucleic Control project, an ordinary (non-Orchestra) chat's run exposes
    /// the blocking worker spawner — so native Task/Agent is denied toward `nucleic_worker` — while
    /// the non-blocking Orchestra spawner stays absent (this isn't a supervisor).
    @Test func controlProjectExposesBlockingWorkerSpawnerNotOrchestra() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let backends = LockedBox([SessionID: ScriptedBackend]())
        let store = makeStore(repo: repo) { session in
            let backend = ScriptedBackend { e, _ in
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
            backends.set(backends.get().merging([session.id: backend]) { _, new in new })
            return backend
        }
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        #expect(project.isNucleicControlled)
        let id = try await store.createSession(in: project, title: "chat", prompt: "go")
        await waitFor { backends.get()[id]?.lastRun != nil }
        let run = try #require(backends.get()[id]?.lastRun)
        #expect(run.blockingWorkerSpawner != nil)
        #expect(run.orchestraWorkerSpawner == nil)
    }

    /// Off Nucleic Control, native Task/Agent stay untouched — no blocking spawner is exposed, so
    /// enforcement is scoped to Control projects.
    @Test func nonControlProjectDoesNotExposeBlockingWorkerSpawner() async throws {
        let repo = try await GitTestRepo()  // plain temp dir → not under the control base
        defer { repo.cleanup() }
        let backends = LockedBox([SessionID: ScriptedBackend]())
        let store = makeStore(repo: repo) { session in
            let backend = ScriptedBackend { e, _ in
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
            backends.set(backends.get().merging([session.id: backend]) { _, new in new })
            return backend
        }
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        #expect(!project.isNucleicControlled)
        let id = try await store.createSession(in: project, title: "chat", prompt: "go")
        await waitFor { backends.get()[id]?.lastRun != nil }
        let run = try #require(backends.get()[id]?.lastRun)
        #expect(run.blockingWorkerSpawner == nil)
    }
}
