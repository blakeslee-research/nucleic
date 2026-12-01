import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaNode
import HydrangeaTestSupport

@testable import NucleicCore

private struct FakeIntelligence: IntelligenceProviding {
    func summarize(session: Session, events: [AgentEvent]) async -> String { "FAKE SUMMARY" }
    func sessionName(fromFirstMessage message: String) async -> String? { "Title: \(message)" }
}

private final class CountingIntelligence: IntelligenceProviding, @unchecked Sendable {
    let calls = LockedBox(0)
    func summarize(session: Session, events: [AgentEvent]) async -> String {
        calls.set(calls.get() + 1)
        return "SUMMARY \(calls.get())"
    }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }
}

/// Exercises the Bash map→reduce path: each command is gisted (map), then the gist list is
/// merged into one line (reduce). The distinctive shapes let a test prove the per-command
/// gists flow through the merge as a list rather than the raw commands being re-summarized.
private struct MapReduceIntelligence: IntelligenceProviding {
    func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }
    func summarizeBashCommand(_ command: String) async -> String { "gist(\(command))" }
    func mergeBashSummaries(_ summaries: [String]) async -> String {
        "MERGED[" + summaries.joined(separator: " | ") + "]"
    }
}

/// Records every command handed to the Bash map step (in call order), so a test can prove
/// which commands were actually gisted — e.g. that a still-streaming command with no text
/// yet is NOT summarized. `mergeBashSummaries` mirrors `MapReduceIntelligence`.
private final class RecordingBashIntelligence: IntelligenceProviding, @unchecked Sendable {
    let gistedCommands = LockedBox([String]())
    func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }
    func summarizeBashCommand(_ command: String) async -> String {
        var list = gistedCommands.get(); list.append(command); gistedCommands.set(list)
        return "gist(\(command))"
    }
    func mergeBashSummaries(_ summaries: [String]) async -> String {
        "MERGED[" + summaries.joined(separator: " | ") + "]"
    }
}

/// A one-shot gate: `wait()` suspends until `open()` (and returns immediately once open).
private actor TestGate {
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

/// Holds Hydrashell's first durable read until the test releases it. This makes the transcript's
/// readiness edge observable without relying on database size or wall-clock timing.
private final class GatedHydrashellPersistence: HydrashellEventPersisting, @unchecked Sendable {
    private let readStarted = TestGate()
    private let releaseRead = TestGate()

    func waitUntilReadStarts() async { await readStarted.wait() }
    func release() async { await releaseRead.open() }

    func saveHydrashellEvents(_ records: [HydrashellEventRecord], retention: HydrashellRetention) async throws {}

    func loadHydrashellEvents(
        sessionID: SessionID, excludingLaunch: String, limit: Int
    ) async throws -> [HydrashellEventRecord] {
        []
    }

    func hydrashellEventTotals(
        sessionID: SessionID, excludingLaunch: String
    ) async throws -> [HydrashellEvent.Kind: Int] {
        await readStarted.open()
        await releaseRead.wait()
        return [:]
    }

    func deleteHydrashellEvents(sessionID: SessionID) async throws {}
}

/// Counts group-gist passes STARTED, per group, and holds each in flight on a gate — so a
/// test can keep a pass running while it triggers more regenerations, the window in which the
/// duplicate-enqueue bug fired.
private final class GatedGistIntelligence: IntelligenceProviding, @unchecked Sendable {
    private let starts = LockedBox([String: Int]())
    private let gate = TestGate()
    func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }
    func summarizeTodos(_ items: [String], group: String) async -> String {
        var counts = starts.get(); counts[group, default: 0] += 1; starts.set(counts)
        await gate.wait()
        return "GIST(\(group))"
    }
    func startCount(_ group: String) -> Int { starts.get()[group, default: 0] }
    func release() async { await gate.open() }
}

/// Counts group-gist passes per group (completing each immediately) and triages every group
/// into REVERSE capture order — so a group of ≥2 ideas flips its display order the moment
/// triage lands. Lets a test prove the gist's de-dup fingerprint ignores a pure reorder of an
/// otherwise-unchanged idea set.
private final class ReorderingGistIntelligence: IntelligenceProviding, @unchecked Sendable {
    private let starts = LockedBox([String: Int]())
    func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }
    func summarizeTodos(_ items: [String], group: String) async -> String {
        var counts = starts.get(); counts[group, default: 0] += 1; starts.set(counts)
        return "GIST(\(group))"
    }
    func triageTodos(_ items: [TriageInput], group: String) async -> [TriageItem] {
        // Rank last-captured first (rank 0 = top) so a ≥2-idea group's display order flips.
        let n = items.count
        return items.enumerated().map {
            TriageItem(id: $0.element.id, level: .medium, rank: n - 1 - $0.offset, reason: nil)
        }
    }
    func startCount(_ group: String) -> Int { starts.get()[group, default: 0] }
}

/// Returns a fixed trunk-change summary regardless of input, so a test can prove the whole-trunk
/// promote commits the running summary as its message (rather than the legacy fixed line).
private struct FixedTrunkSummaryIntelligence: IntelligenceProviding {
    func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }
    func updateTrunkSummary(previous: String, with digest: String) async -> String {
        "Add the made.txt fixture"
    }
}

@MainActor
// Serialized: every test here drives an @MainActor AppStore and polls async state via
// `waitFor`, so they can't truly run in parallel anyway — parallel scheduling only adds
// main-actor contention that stretches turn pipelines past the poll timeouts and flakes
// the timing-based assertions.
// `.isolatedContainerSettings`: these tests construct an AppStore whose spawn gate reads
// ContainerServiceSettings — pin them to a clean task-local suite with the service overridden off,
// never the process-global domain.
@Suite("AppStore — object-graph root", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreTests {
    private func makeStore(
        repo: GitTestRepo,
        hydrashellEventLog: HydrashellEventLog? = nil,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
    ) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            hydrashellEventLog: hydrashellEventLog,
            now: now
        ) { session in
            // A scripted agent that writes a file into its worktree, then finishes.
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-app", model: "m", cwd: wtPath, toolNames: ["Write"])))
                let file = (wtPath as NSString).appendingPathComponent("made.txt")
                try? "by agent\n".write(toFile: file, atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "made.txt", kind: .add)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    @Test func repeatedNewChatShortcutAlwaysCreatesFreshPresentationRequest() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        store.presentNewChatComposer(background: true)
        let first = try #require(store.newChatComposerRequest)
        #expect(first.background)
        #expect(!first.ephemeral)

        // Model the failure that motivated the request identity: presentation was rejected or
        // torn down, but SwiftUI never cleared the non-nil binding. A second shortcut must still
        // mutate observed state instead of redundantly assigning `true` to `true`.
        store.presentNewChatComposer(background: false)
        let second = try #require(store.newChatComposerRequest)
        #expect(second.id != first.id)
        #expect(!second.background)
        #expect(!second.ephemeral)

        store.presentNewChatComposer(background: true, ephemeral: true)
        let scratch = try #require(store.newChatComposerRequest)
        #expect(scratch.id != second.id)
        #expect(scratch.background)
        #expect(scratch.ephemeral)
    }

    @Test func pendingModelSelectionRevealsTranscriptBeforeStartingSelectedBackend() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let selectionGate = TestGate()
        let backends = LockedBox([ScriptedBackend]())
        let database = try GRDBMetadataStore(path: nil)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: transcriptsDir
        ) { _ in
            let backend = ScriptedBackend { emitter, _ in
                emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
            var created = backends.get()
            created.append(backend)
            backends.set(created)
            return backend
        }
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let routing = RoutingNote(
            purpose: .review, level: .deep, reason: "Review · Deep. delayed test route")

        let id = try #require(await store.startChatAwaitingModelSelection(
            in: project, message: "Review the authentication flow",
            resolveModel: {
                await selectionGate.wait()
                return PendingChatModelSelection(
                    model: "gpt-6.1-sol", effort: "max", routing: routing)
            }))

        // Creation does not wait for the model: the new empty transcript is selected while the
        // provisional backend remains completely unstarted.
        #expect(store.openSessionID == id)
        #expect(store.isAwaitingModelSelection(id))
        let pending = try #require(await store.liveSnapshot(id))
        #expect(pending.session.status == .awaitingInput)
        #expect(await store.liveTranscript(id) == [])
        let provisionalBackend = try #require(backends.get().first)
        #expect(provisionalBackend.lastRun == nil)

        await selectionGate.open()
        await waitFor {
            !store.isAwaitingModelSelection(id)
                && backends.get().contains { $0.lastRun?.model == "gpt-6.1-sol" }
        }
        await store.awaitOpenSessionSettled()

        let activated = try #require(await store.liveSnapshot(id))
        #expect(activated.session.backend == .codex)
        #expect(activated.session.model == "gpt-6.1-sol")
        #expect(activated.session.effort == "max")
        #expect(activated.session.routedPurpose == PromptPurpose.review.rawValue)
        #expect(provisionalBackend.shutdownCount == 1)
        let selectedBackend = try #require(backends.get().last)
        #expect(selectedBackend.lastRun?.prompt.plainText == "Review the authentication flow")
        #expect(selectedBackend.lastRun?.model == "gpt-6.1-sol")
        #expect(selectedBackend.lastRun?.effort == "max")

        let (header, events) = try TranscriptReader(
            url: URL(fileURLWithPath: activated.session.transcriptPath)).read()
        #expect(header.backend == .codex)
        #expect(header.model == "gpt-6.1-sol")
        #expect(events.contains { event in
            if case .userText(let text) = event.kind {
                return text.text == "Review the authentication flow"
            }
            return false
        })
    }

    @Test func remoteIntelligenceStartPreservesDisplayedConcretePair() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        try await store.startChat(StartChatRequest(
            projectID: project.id,
            message: "Review the authentication flow",
            model: "gpt-6-luna",
            effort: "high",
            intelligence: IntelligenceLevel.deep.rawValue))

        let summary = try #require(store.summaries.first { $0.projectID == project.id })
        let snapshot = try #require(await store.liveSnapshot(summary.id))
        #expect(snapshot.session.model == "gpt-6-luna")
        #expect(snapshot.session.effort == "high")
        #expect(snapshot.session.routedLevel == IntelligenceLevel.deep.rawValue)
        #expect(snapshot.session.routedReason?.contains("Remote Intelligence preview") == true)
    }

    /// A peer Mac's composer sends the purpose its classifier routed on. The owner records that
    /// purpose rather than re-running its own heuristic, which reads this prompt as a review.
    @Test func remoteIntelligenceStartRecordsTheRequestersPurpose() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        try await store.startChat(StartChatRequest(
            projectID: project.id,
            message: "Review the authentication flow",
            model: "gpt-6-luna",
            effort: "high",
            intelligence: IntelligenceLevel.deep.rawValue,
            purpose: PromptPurpose.frontendImpl.rawValue))

        let summary = try #require(store.summaries.first { $0.projectID == project.id })
        let snapshot = try #require(await store.liveSnapshot(summary.id))
        #expect(snapshot.session.model == "gpt-6-luna")
        #expect(snapshot.session.effort == "high")
        #expect(snapshot.session.routedLevel == IntelligenceLevel.deep.rawValue)
        #expect(snapshot.session.routedPurpose == PromptPurpose.frontendImpl.rawValue)
        #expect(snapshot.session.routedReason?.contains("requesting composer") == true)
    }

    /// The remote surface's own start (`ClientMsg.startChatDirect`, SDK design §7.2(b)) answers
    /// with the id of the session it actually created — the `SyncHostBridge` default can only say
    /// "started", which is why `AppStore` overrides it.
    @Test func directRemoteStartAnswersWithTheCreatedSession() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        // The start arrives on a pinned connection: the phone is a paired member.
        store.pairedDevices = [PairedDevice(
            deviceID: "phone-1", label: "iPhone", staticPublicKey: Data(),
            pairedAt: Date(timeIntervalSince1970: 1), kind: .iphone)]

        let started = await store.startChatDirect(
            StartChatRequest(projectID: project.id, message: "Start from the phone"),
            requestID: "req-1", from: "phone-1")

        #expect(started.requestID == "req-1")
        #expect(started.error == nil)
        let summary = try #require(store.summaries.first { $0.projectID == project.id })
        #expect(started.sessionID == summary.id)
    }

    /// …and a start that can't happen comes back as a rendered failure rather than the silence the
    /// v1 shared frame gave a phone composer.
    @Test func directRemoteStartReportsAnUnknownProject() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        // The start arrives on a pinned connection: the phone is a paired member.
        store.pairedDevices = [PairedDevice(
            deviceID: "phone-1", label: "iPhone", staticPublicKey: Data(),
            pairedAt: Date(timeIntervalSince1970: 1), kind: .iphone)]

        let started = await store.startChatDirect(
            StartChatRequest(projectID: ProjectID(rawValue: "gone"), message: "Start from the phone"),
            requestID: "req-2", from: "phone-1")

        #expect(started.requestID == "req-2")
        #expect(started.sessionID == nil)
        #expect(started.error == "no such project")
        #expect(store.summaries.isEmpty)
    }

    /// Async analogue of `waitFor`, for conditions that must hop to an actor (e.g. the
    /// `lockQueueSnapshot()` accessor) and so can't run in `waitFor`'s synchronous closure.
    private func waitForAsync(_ condition: @escaping () async -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while await !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// Await `operation`, returning `nil` if it doesn't finish within `timeoutMs`. Used to await a
    /// lock waiter (`arbitrate`) whose grant depends on the release-reconcile poll: the waiter has no
    /// timeout of its own, so if a regression stops the poll from releasing, awaiting it directly
    /// would hang the whole `swift test` run forever. This bounds the wait so it fails fast instead.
    /// Deliberately does NOT use `withTaskGroup` to race a sleep against `operation`.
    ///
    /// That is the obvious spelling and it does not work here: `withTaskGroup` awaits every child
    /// before it returns, and the thing these call sites await — `Task.value` for a lock waiter —
    /// is not cancellable (a non-throwing `Task.value` ignores the *awaiter's* cancellation and
    /// only returns when the task itself finishes, which for a parked `arbitrate` is never). So
    /// `cancelAll()` cancelled nothing that could act on it, the group blocked on the stuck child,
    /// and the timeout was decorative — a regression in a release path hung `swift test` outright
    /// instead of failing. Cost real debugging time; hence this note.
    ///
    /// Instead: run `operation` in a detached task that publishes into a box, poll the box, and on
    /// expiry abandon the task and return nil. Nothing is ever awaited that can't finish.
    private func withTimeout<T: Sendable>(
        _ timeoutMs: Int = 5000, _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let box = LockedBox<T?>(nil)
        let work = Task { box.set(await operation()) }
        defer { work.cancel() }  // best-effort; an uncancellable waiter is simply abandoned
        var elapsed = 0
        while elapsed < timeoutMs {
            if let value = box.get() { return value }
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
        return box.get()  // one last read, so a just-completed operation isn't reported as a timeout
    }

    /// Autoship transcript notes (e.g. "merging into main…", "merged into main · abc1234")
    /// in event order — the `Autoship:`-prefixed notes `handleShipUpdate` logs.
    private func autoshipNotes(_ events: [AgentEvent]) -> [String] {
        events.compactMap {
            if case .note(let n) = $0.kind, n.isAutoship { return n.text } else { return nil }
        }
    }

    /// Answering an approval rides the mesh: the `responded` bookend casts onto the activity
    /// channel (mesh-wide, alongside the `needsApproval` request) and the answer shows in the
    /// Hydrangea Mesh Viewer as an `approval` diagnostics row.
    @Test func approvalResponseCastsAndLogsToMesh() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir, now: now
        ) { session in
            ScriptedBackend { e, approvals in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-approval", model: "m",
                    cwd: session.worktreePath ?? "/tmp", toolNames: ["Write"])))
                let req = ApprovalRequest(
                    id: .generate(), sessionID: e.sessionID, toolCallID: "t1", toolName: "Write",
                    input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
                    createdAt: now())
                e.emit(.approvalRequested(req))
                let resolved = await approvals.waitForDecision(req)
                e.emit(.approvalResolved(resolved))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "approve me", prompt: "go")
        store.openSessionID = sessionID

        // Wait until the request has surfaced (the coordinator's waiter is registered), then
        // answer it exactly as the approval bar does.
        await waitFor { !store.openApprovals.isEmpty }
        let approvalID = try #require(store.openApprovals.first?.id)
        await store.respondToApproval(approvalID, .allow(), inSession: sessionID)

        // The response rides the activity channel (mesh-wide) as a `responded` feed item…
        await waitFor { store.activityFeed.contains { $0.event.kind == .responded } }
        let responded = try #require(store.activityFeed.first { $0.event.kind == .responded })
        #expect(responded.event.approvalID == approvalID)
        #expect(responded.event.detail == "Approved: Write a.txt")
        // …and shows in the Hydrangea Mesh Viewer as an `approval` diagnostics row.
        #expect(store.meshDiagnostics.events.contains {
            $0.category == .approval && $0.message.contains("approved")
        })
    }

    /// Answering retires the card on the click, not on the round-trip. The request stays in the
    /// controller's pending set until the blocked tool handler's `approvalResolved` travels all the
    /// way back (backend → run stream → ingest → projector → main actor), so a snapshot-driven
    /// refresh landing in that window must not keep — or put back — a card the user already
    /// answered. That resurrection is what made Allow look dead until the user switched chats and
    /// returned, which is exactly the reload this test performs mid-flight.
    @Test func answeredApprovalRetiresBeforeItsResolutionLands() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // Held between the decision reaching the backend and its `approvalResolved` being emitted —
        // the in-flight window the UI has to cover on its own.
        let resolution = TestGate()
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir, now: now
        ) { session in
            ScriptedBackend { e, approvals in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-approval-lag", model: "m",
                    cwd: session.worktreePath ?? "/tmp", toolNames: ["Write"])))
                let req = ApprovalRequest(
                    id: .generate(), sessionID: e.sessionID, toolCallID: "t1", toolName: "Write",
                    input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
                    createdAt: now())
                e.emit(.approvalRequested(req))
                let resolved = await approvals.waitForDecision(req)
                await resolution.wait()
                e.emit(.approvalResolved(resolved))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "approve me", prompt: "go")
        store.openSessionID = sessionID

        await waitFor { !store.openApprovals.isEmpty }
        let approvalID = try #require(store.openApprovals.first?.id)
        await store.respondToOpenApproval(approvalID, .allow())

        // The bar is gone the moment the answer is handed off — the resolution is still gated.
        #expect(store.openApprovals.isEmpty)
        #expect(await store.liveSnapshot(sessionID)?.pendingApprovals.count == 1)

        // Switching away and back reloads `openApprovals` straight from the controller snapshot,
        // which still lists the answered request. It must not come back.
        store.openSessionID = nil
        store.openSessionID = sessionID
        await waitFor { store.openSession != nil }
        #expect(store.openApprovals.isEmpty)

        // Once the real resolution lands, the controller agrees and the run finishes.
        await resolution.open()
        await waitForAsync { await store.liveSnapshot(sessionID)?.pendingApprovals.isEmpty == true }
        #expect(store.openApprovals.isEmpty)
    }

    /// A worker's interactive request belongs in the Orchestra supervisor's chat, not only in the
    /// worker viewer. Preserve the request's worker session id so answering the projected card
    /// resolves the worker backend (including for a nested worker), then retires it in the parent.
    @Test func nestedWorkerQuestionSurfacesAndResolvesInRootChat() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir, now: now
        ) { session in
            ScriptedBackend { e, approvals in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-worker-question", model: "m",
                    cwd: session.worktreePath ?? "/tmp", toolNames: [AskUserQuestion.toolName])))
                let request = ApprovalRequest(
                    id: .generate(), sessionID: e.sessionID, toolCallID: "question-1",
                    toolName: AskUserQuestion.toolName,
                    input: .object([
                        "questions": .array([
                            .object([
                                "header": .string("Choice"),
                                "question": .string("Which path should I take?"),
                                "multiSelect": .bool(false),
                                "options": .array([
                                    .object(["label": .string("Fast"),
                                             "description": .string("Use the fast path")]),
                                    .object(["label": .string("Safe"),
                                             "description": .string("Use the safe path")]),
                                ]),
                            ]),
                        ]),
                    ]),
                    title: "Answer a question", risk: .readOnly, createdAt: now())
                e.emit(.approvalRequested(request))
                let resolved = await approvals.waitForDecision(request)
                e.emit(.approvalResolved(resolved))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let root = try await store.createSession(
            in: project, title: "supervisor", prompt: "")
        let intermediate = try await store.createSession(
            in: project, title: "research worker", prompt: "", spawnedBy: root)
        store.openSessionID = root
        let nested = try await store.createSession(
            in: project, title: "decision worker", prompt: "ask", spawnedBy: intermediate)

        await waitFor { store.openApprovals.first?.sessionID == nested }
        let request = try #require(store.openApprovals.first)
        #expect(request.toolName == AskUserQuestion.toolName)
        #expect(store.workerTitle(for: request) == "decision worker")

        let updated = AskUserQuestion.updatedInput(
            original: request.input,
            selections: ["Which path should I take?": ["Safe"]])
        await store.respondToOpenApproval(request.id, .allow(updatedInput: updated))

        #expect(store.openApprovals.isEmpty)
        await waitForAsync { await store.liveSnapshot(nested)?.pendingApprovals.isEmpty == true }
        #expect(await store.liveSnapshot(nested)?.pendingApprovals.isEmpty == true)
    }

    /// A blocked Orchestra worker has to light up its supervisor's sidebar row. The worker is
    /// hidden from the list (`isWorker`) and its request is answered in the supervisor's
    /// composer, so the supervisor's row is the *only* place the run can read as "waiting on you" —
    /// and before `workerApprovalCount` it read "Running" with no attention wash, because the
    /// summary only ever counted a chat's own pending approvals.
    @Test func supervisorRowSignalsAttentionWhileItsWorkerIsBlocked() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        // Holds the supervisor's own turn open for the whole test, so it sits `.running` — the
        // state a real supervisor is in while it waits on a worker, and one that carries no
        // attention of its own. Anything the row shows below therefore came from the worker.
        let supervisorChurn = TestGate()
        let supervisorTurn = TestGate()
        defer { Task { await supervisorChurn.open(); await supervisorTurn.open() } }
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: now
        ) { session in
            let isWorker = session.spawnedBySessionID != nil
            return ScriptedBackend { e, approvals in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-worker-block", model: "m",
                    cwd: session.worktreePath ?? "/tmp", toolNames: ["Write"])))
                if isWorker {
                    let request = ApprovalRequest(
                        id: .generate(), sessionID: e.sessionID, toolCallID: "t1",
                        toolName: "Write", input: .object(["path": .string("a.txt")]),
                        title: "Write a.txt", risk: .write, createdAt: now())
                    e.emit(.approvalRequested(request))
                    let resolved = await approvals.waitForDecision(request)
                    e.emit(.approvalResolved(resolved))
                } else {
                    await supervisorChurn.wait()
                    e.emit(.assistantText(TextChunk(
                        messageID: "supervisor-progress", text: "Still supervising.",
                        isPartial: true)))
                    await supervisorTurn.wait()
                }
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisor = try await store.createSession(
            in: project, title: "supervisor", prompt: "delegate this")
        await waitFor { store.summaries.first { $0.id == supervisor }?.status == .running }
        // A supervisor mid-turn pulls no eye on its own — the baseline the assertions below move.
        #expect(store.summaries.first { $0.id == supervisor }?.needsAttention == false)
        let worker = try await store.createSession(
            in: project, title: "worker", prompt: "write", spawnedBy: supervisor)

        // Nothing is open: the row markers are maintained for every parent, not just the open one.
        await waitFor { store.summaries.first { $0.id == supervisor }?.workerApprovalCount == 1 }
        let blocked = try #require(store.summaries.first { $0.id == supervisor })
        #expect(blocked.status == .running)  // its *own* state still reads as working
        #expect(blocked.pendingApprovalCount == 0)  // the request belongs to the worker
        #expect(blocked.blockingApprovalCount == 1)  // …but the user answers it here
        #expect(blocked.workerAttentionCount == 1)
        #expect(blocked.needsAttention)  // the amber wash + pause icon the sidebar draws
        #expect(blocked.statusLabel == "Subagent Needs Approval")  // instead of "Running"

        // A fresh supervisor event rebuilds its raw summary. The derived worker alarm must be
        // reapplied rather than reset to zero until that worker is actually answered.
        store.openSessionID = supervisor
        // Wait for the *selection* to land, not for the run to go quiet. `awaitOpenSessionSettled`
        // joins the open session's run task (`SessionController.join`), and this supervisor's turn
        // is deliberately parked on `supervisorChurn` — which only the next line opens. Settling
        // here would deadlock on a gate this test itself holds shut. Transcript readiness is the
        // barrier that actually matters: it means the reload is done, so the assistant chunk
        // emitted below can only arrive through the live fan-out being tested.
        await waitFor { store.openTranscriptReadySessionID == supervisor }
        await supervisorChurn.open()
        await waitFor {
            store.openTranscript.contains {
                if case .assistantText(let text) = $0.kind {
                    return text.messageID == "supervisor-progress"
                }
                return false
            }
        }
        #expect(store.summaries.first { $0.id == supervisor }?.workerApprovalCount == 1)
        #expect(store.summaries.first { $0.id == supervisor }?.needsAttention == true)

        // Answering in the supervisor's composer retires the markers with the card, on the click —
        // not on the backend round-trip, or the row keeps pulsing at an already-answered user.
        await waitFor { store.openApprovals.first?.sessionID == worker }
        let requestID = try #require(store.openApprovals.first?.id)
        await store.respondToOpenApproval(requestID, .allow())

        let answered = try #require(store.summaries.first { $0.id == supervisor })
        #expect(answered.workerApprovalCount == 0)
        #expect(!answered.needsAttention)
        await waitForAsync { await store.liveSnapshot(worker)?.pendingApprovals.isEmpty == true }
        #expect(store.summaries.first { $0.id == supervisor }?.workerApprovalCount == 0)
    }

    /// A worker that merely stops between turns — here, a turn that ran out of room while asking
    /// the user to choose between two approaches — must NOT light its supervisor's row. The user
    /// has no way to answer it: a worker chat has no composer and the question was never routed
    /// into an approval card, so "Worker Needs You" would be a block with no resolution behind it
    /// (the stuck-worker bug). Only its supervisor's *agent* can continue it, via `nucleic_supervise`
    /// or a re-bind. (The worker's ending is deliberately *not* clean: a worker that returns cleanly
    /// is Done by design, so it can never be the subject of this rollup — see the backend below.)
    @Test func supervisorRowIgnoresWorkerStoppedBetweenTurns() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let supervisorTurn = TestGate()
        defer { Task { await supervisorTurn.open() } }
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: now
        ) { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-worker-question", model: "m",
                    cwd: session.worktreePath ?? "/tmp", toolNames: [])))
                if session.spawnedBySessionID == nil {
                    await supervisorTurn.wait()
                    e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                    e.emit(.runFinished(RunFinished(outcome: .completed)))
                } else {
                    e.emit(.assistantText(TextChunk(
                        messageID: "worker-question",
                        text: "I found two valid approaches. Which would you prefer?",
                        isPartial: false)))
                    e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                    // Not `.completed`: a managed worker owns one autonomous turn, so a *clean*
                    // return is stamped Done by design — question or not — and short-circuits the
                    // disposition classifier entirely (`AppStore.classifyDisposition`). A worker
                    // whose turn ran out of room mid-thought is the state this test is about: it
                    // still reaches the classifier, which reads the trailing question and leaves
                    // the worker awaiting the user with no approval card of its own.
                    e.emit(.runFinished(RunFinished(outcome: .maxTurns)))
                }
            }
        }
        let alarmEdges = LockedBox([Bool]())
        store.chatAlarmHook = { active in
            var edges = alarmEdges.get(); edges.append(active); alarmEdges.set(edges)
        }

        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisor = try await store.createSession(
            in: project, title: "supervisor", prompt: "delegate this")
        await waitFor { store.summaries.first { $0.id == supervisor }?.status == .running }
        let worker = try await store.createSession(
            in: project, title: "worker", prompt: "compare", spawnedBy: supervisor)

        await waitFor {
            store.summaries.first { $0.id == worker }?.disposition == .awaitingInput
        }
        let quiet = try #require(store.summaries.first { $0.id == supervisor })
        #expect(quiet.pendingApprovalCount == 0)
        #expect(quiet.workerApprovalCount == 0)
        #expect(quiet.workerAttentionCount == 0)
        #expect(quiet.needsAttention == false)
        #expect(quiet.statusLabel != "Subagent Needs You")
        // …and no audible cue was raised for a block the user can't reach.
        #expect(alarmEdges.get().contains(true) == false)

        // Settling the child changes nothing on the parent row: it was never lit.
        await store.markSessionDone(worker)
        #expect(store.summaries.first { $0.id == supervisor }?.workerAttentionCount == 0)
        #expect(store.summaries.first { $0.id == supervisor }?.needsAttention == false)
    }

    /// The observer must be attached to the controller's fan-out *before* the opening turn
    /// starts. `createSession` calls `observe` and then `controller.start`, and `subscribe()`
    /// never replays — so when the attach happened asynchronously, a run that finished first
    /// (a scripted backend finishes in microseconds) took its events with it: `lastSeq` had
    /// moved but nothing was ever ingested, and `awaitOpenSessionSettled` waited on a
    /// watermark that could not arrive. Repeated because the failure was a lost race, not a
    /// certainty — one pass proves little, ten on a loaded machine proves the ordering.
    /// The time limit is the backstop for the wedged case.
    @Test(.timeLimit(.minutes(3))) func everyEventOfAnInstantRunIsObserved() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }

        for attempt in 1...10 {
            let store = makeStore(repo: repo)
            let project = await store.addProject(
                name: "demo-\(attempt)", rootPath: repo.root, defaultBranch: "main")
            let projectID = try #require(project?.id)
            let sessionID = try await store.createSession(
                in: store.project(projectID)!, title: "instant", prompt: "go")
            store.openSessionID = sessionID
            await store.awaitOpenSessionSettled()

            // The settle helper is deadline-bounded now, so a missed attach no longer hangs —
            // it returns early and this assertion names the failure instead.
            let lastSeq = try #require(await store.liveSnapshot(sessionID)?.session.lastSeq)
            #expect(store.observedSeq(sessionID) == lastSeq, "attempt \(attempt) lost events")
            #expect(!store.openTranscript.isEmpty, "attempt \(attempt) ingested no transcript")
        }
    }

    @Test func createSessionRunsAndSummarizes() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)

        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "make a file", prompt: "go")
        store.openSessionID = sessionID

        // Wait for the run to be fully observed (terminal event ingested into the
        // transcript), then settle the live diffstat deterministically (the in-stream
        // refresh is best-effort and can be skipped under heavy parallel git load).
        await store.awaitOpenSessionSettled()
        await store.refreshOpenStatus()

        let summary = try #require(store.summaries.first)
        #expect(summary.title == "make a file")
        #expect(summary.status == .awaitingInput)  // conversational: ready for next message
        #expect((summary.diffStat?.filesChanged ?? 0) >= 1)
        #expect(store.summaries(for: projectID).count == 1)

        // Open transcript was populated for the selected session.
        #expect(!store.openTranscript.isEmpty)
        #expect(store.openTranscript.contains {
            if case .runFinished = $0.kind { return true } else { return false }
        })
        // The agent's file is in the worktree.
        #expect(FileManager.default.fileExists(
            atPath: (repo.root as NSString)
                .appendingPathComponent(".nucleic/worktrees/make-a-file/made.txt")))
    }

    @Test func reopenedTranscriptBecomesReadyWithItsTrailingLogEntry() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let sessionID = try await store.createSession(
            in: project, title: "ship me", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        await store.noteToOpenSession(
            NoteEvent.autoshipPrefix + " merged into main", icon: "checkmark.circle")
        store.openSessionID = nil
        #expect(store.openTranscriptReadySessionID == nil)
        store.openSessionID = sessionID
        #expect(store.openTranscriptReadySessionID == nil)

        await store.awaitOpenSessionSettled()

        #expect(store.openTranscriptReadySessionID == sessionID)
        let finalEvent = try #require(store.openTranscript.last)
        guard case .note(let note) = finalEvent.kind else {
            Issue.record("expected the trailing autoship note to be the final loaded event")
            return
        }
        #expect(note.text.contains("merged into main"))
    }

    @Test func transcriptBecomesReadyBeforeHydrashellHistoryFinishesLoading() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let hydrashellPersistence = GatedHydrashellPersistence()
        let hydrashellLog = HydrashellEventLog(store: hydrashellPersistence, launchID: "readiness-test")
        let store = makeStore(repo: repo, hydrashellEventLog: hydrashellLog)
        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let sessionID = try await store.createSession(
            in: project, title: "long history", prompt: "go")

        store.openSessionID = sessionID
        // Hydrashell hydration is the final phase of reloadOpen and is now blocked inside its first
        // database read. Reaching that call proves every preceding post-open operation finished;
        // transcript readiness must already have crossed before this unrelated panel I/O.
        await hydrashellPersistence.waitUntilReadStarts()
        #expect(store.openTranscriptReadySessionID == sessionID)
        #expect(!store.openTranscript.isEmpty)

        await hydrashellPersistence.release()
        await store.awaitOpenSessionSettled()
    }

    // MARK: - Ephemeral (out-of-project / Scratch) chats

    @Test func ephemeralChatUsesReservedProjectAndScratchDir() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        // A real project exists, to prove the ephemeral chat doesn't attach to it.
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)

        let id = try #require(await store.startEphemeralChat(message: "hello scratch"))

        // Carries the reserved project id, and is excluded from every project-facing surface.
        let summary = try #require(store.summaries.first { $0.id == id })
        #expect(summary.projectID == AppStore.ephemeralProjectID)
        #expect(!store.projects.contains { $0.id == AppStore.ephemeralProjectID })
        #expect(!store.sidebarProjects.contains { $0.id == AppStore.ephemeralProjectID })
        #expect(store.summaries(for: projectID).isEmpty)

        // Local-only: never surfaced to phones/peers.
        let wire = await store.sessionSummaries()
        #expect(!wire.contains { $0.sessionID == id })

        // Runs in a per-session, git-init'd scratch dir under <support>/scratch — no worktree/ship.
        let snap = try #require(await store.liveSnapshot(id))
        let scratchDir = EphemeralScratch.dir(base: store.ephemeralScratchBase, session: id).path
        #expect(snap.session.worktreePath == scratchDir)
        #expect(snap.session.autoShip == false)
        #expect(snap.session.baseSHA == nil)  // no worktree ⇒ no fork point
        #expect(FileManager.default.fileExists(atPath: scratchDir))
        #expect(FileManager.default.fileExists(
            atPath: (scratchDir as NSString).appendingPathComponent(".git")))
    }

    @Test func ephemeralOpeningMessageMaterializesAttachmentsInScratchDir() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let bytes = Data("scratch attachment".utf8)

        let id = try #require(await store.startEphemeralChat(
            message: "inspect this",
            attachments: [PendingAttachment(filename: "notes.txt", data: bytes)]))
        let snapshot = try #require(await store.liveSnapshot(id))
        let worktreePath = try #require(snapshot.session.worktreePath)
        let attachmentDir = URL(fileURLWithPath: worktreePath)
            .appendingPathComponent(AttachmentMaterializer.directory)
        let files = try FileManager.default.contentsOfDirectory(
            at: attachmentDir, includingPropertiesForKeys: nil)

        #expect(files.count == 1)
        #expect(files[0].lastPathComponent.hasSuffix("-notes.txt"))
        #expect(try Data(contentsOf: files[0]) == bytes)

        let userText = await store.liveTranscript(id).compactMap { event -> String? in
            guard case .userText(let chunk) = event.kind else { return nil }
            return chunk.text
        }.first
        let split = AttachmentMaterializer.split(augmentedMessage: try #require(userText))
        #expect(split.text == "inspect this")
        #expect(split.attachmentPaths.count == 1)
        #expect(split.attachmentPaths[0].hasSuffix("-notes.txt"))
    }

    @Test func ephemeralFollowupAllowsAttachmentOnlyMessage() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let bytes = Data([0x00, 0x7f, 0xa5, 0xff])
        let id = try #require(await store.startEphemeralChat(message: ""))

        await store.sendToSession(
            id, "", attachments: [PendingAttachment(filename: "bytes.bin", data: bytes)])

        let snapshot = try #require(await store.liveSnapshot(id))
        let worktreePath = try #require(snapshot.session.worktreePath)
        let attachmentDir = URL(fileURLWithPath: worktreePath)
            .appendingPathComponent(AttachmentMaterializer.directory)
        let files = try FileManager.default.contentsOfDirectory(
            at: attachmentDir, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        #expect(try Data(contentsOf: files[0]) == bytes)

        let userText = await store.liveTranscript(id).compactMap { event -> String? in
            guard case .userText(let chunk) = event.kind else { return nil }
            return chunk.text
        }.first
        let split = AttachmentMaterializer.split(augmentedMessage: try #require(userText))
        #expect(split.text.isEmpty)
        #expect(split.attachmentPaths.count == 1)
        #expect(split.attachmentPaths[0].hasSuffix("-bytes.bin"))
    }

    @Test func concurrentEphemeralChatsGetDistinctScratchDirs() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let a = try #require(await store.startEphemeralChat(message: "one"))
        let b = try #require(await store.startEphemeralChat(message: "two"))
        #expect(a != b)
        let dirA = EphemeralScratch.dir(base: store.ephemeralScratchBase, session: a).path
        let dirB = EphemeralScratch.dir(base: store.ephemeralScratchBase, session: b).path
        #expect(dirA != dirB)
        #expect(FileManager.default.fileExists(atPath: dirA))
        #expect(FileManager.default.fileExists(atPath: dirB))
    }

    @Test func trulyEphemeralChatDiscardedOnWindowClose() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let id = try #require(await store.startEphemeralChat(message: "throwaway"))
        let scratchDir = EphemeralScratch.dir(base: store.ephemeralScratchBase, session: id).path
        #expect(FileManager.default.fileExists(atPath: scratchDir))

        // Mark truly ephemeral, then close its window → session, transcript, and scratch dir gone.
        store.setEphemeralPersistence(id, saved: false)
        await store.handleEphemeralWindowClosed(id)

        #expect(!store.summaries.contains { $0.id == id })
        #expect(await store.liveSnapshot(id) == nil)
        #expect(!FileManager.default.fileExists(atPath: scratchDir))
    }

    @Test func savedEphemeralChatKeptOnWindowClose() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let id = try #require(await store.startEphemeralChat(message: "keep me"))
        let scratchDir = EphemeralScratch.dir(base: store.ephemeralScratchBase, session: id).path

        // Saved (the default) → closing the window keeps everything.
        #expect(store.isEphemeralSaved(id))
        await store.handleEphemeralWindowClosed(id)

        #expect(store.summaries.contains { $0.id == id })
        #expect(FileManager.default.fileExists(atPath: scratchDir))
    }

    // MARK: - nvrsion (NVRSION) — shared-trunk mode, end to end

    /// Turn a control project into an nvrsion project and return the refreshed `Project`.
    private func enableNvrsion(_ store: AppStore, _ project: Project) async -> Project {
        var p = project
        p.nvrsion = ProjectNvrsion(enabled: true)
        await store.updateProject(p)
        return store.project(project.id) ?? p
    }

    @Test func nvrsionLandsEditOnTrunkAndMakesNoPerSessionWorktree() async throws {
        let repo = try await GitTestRepo(controlled: true)  // nvrsion is Control-only (NVRSION §10)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)
        #expect(project.nvrsionActive)

        let session = try await store.createSession(in: project, title: "make a file", prompt: "go")
        store.openSessionID = session
        await store.awaitOpenSessionSettled()

        let trunkPath = project.resolvedTrunkPath
        // The scripted edit (made.txt) landed on `nucleic/trunk` as a path-scoped, attributed commit.
        let names = try await repo.run(["show", "--name-only", "--format=", "HEAD"], in: trunkPath).stdout
        #expect(names.contains("made.txt"))
        // The land is logged into the session's chat (nvrsion's in-chat ops log, the analog of
        // autoship's commit/merge notes), tagged with the shared nvrsion prefix.
        #expect(store.openTranscript.contains {
            if case .note(let n) = $0.kind { return n.isNvrsion && n.text.contains("landed made.txt") }
            return false
        })
        let body = try await repo.run(["log", "-1", "--format=%B", "HEAD"], in: trunkPath).stdout
        #expect(body.contains("Nucleic-Session: \(session.rawValue)"))
        // No isolated per-session worktree/branch — only the shared trunk branch exists.
        let branches = try await repo.run(["branch", "--list"]).stdout
        #expect(branches.contains("nucleic/trunk"))
        #expect(!branches.contains("make-a-file"))
        // And no per-session worktree directory was created under .nucleic/worktrees.
        #expect(!FileManager.default.fileExists(
            atPath: (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/make-a-file")))
    }

    @Test func nvrsionSessionsShareTheOneTrunkLockDomain() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        let a = try await store.createSession(in: project, title: "alpha", prompt: "go")
        let b = try await store.createSession(in: project, title: "bravo", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == a }?.status == .awaitingInput
                && store.summaries.first { $0.id == b }?.status == .awaitingInput
        }

        // A acquires shared.txt. Because every nvrsion session shares ONE lock domain (the trunk),
        // B asking for the same file must queue — not proceed independently.
        #expect(await store.arbitrate(sessionID: a, task: "edit", files: ["shared.txt"]).resolution == .proceed)
        let arbitration = Task { await store.arbitrate(sessionID: b, task: "edit", files: ["shared.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(b) }
        #expect(store.sessionsWaitingForAccess.contains(b))

        // Releasing A grants B — proving they contended in the same domain.
        await store.forceReleaseLocks(a)
        // Bounded: a regression that stops the release from granting must FAIL this test, not
        // hang the whole suite — the waiter itself has no timeout by design (LOCKING §4.2).
        let granted = await withTimeout { await arbitration.value }
        #expect(granted?.resolution == .proceed)
    }

    /// If an agent turn ends while its edit gate is still queued, the queue becomes an
    /// availability monitor. Granting that exact attempt silently resumes the native conversation
    /// so the intended edit is retried instead of disappearing with the timed-out tool request.
    @Test func stoppedLockWaitRestartsWhenLockBecomesAvailable() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let stopWaitingTurn = TestGate()
        let askerBackend = LockedBox<ScriptedBackend?>(nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let turn = LockedBox(0)
            let worktree = session.worktreePath ?? ""
            let backend = ScriptedBackend { emitter, _ in
                let number = turn.get() + 1
                turn.set(number)
                emitter.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "lock-monitor", model: "m", cwd: worktree,
                    toolNames: ["Write"])))
                if session.title == "asker", number == 1 {
                    await stopWaitingTurn.wait()
                    emitter.emit(.assistantText(TextChunk(
                        messageID: "gave-up", text: "The lock wait took too long; stopping.",
                        isPartial: false)))
                } else if session.title == "asker" {
                    try? "retried after wake\n".write(
                        toFile: (worktree as NSString).appendingPathComponent("shared.txt"),
                        atomically: true, encoding: .utf8)
                    emitter.emit(.fileChange(FileChange(path: "shared.txt", kind: .add)))
                }
                emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
            if session.title == "asker" { askerBackend.set(backend) }
            return backend
        }
        await store.activateConflictArbitration()
        let recoveryCoordinator = ConflictCoordinator()
        await recoveryCoordinator.setArbiter(store)
        let created = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)
        let holder = try await store.createSession(in: project, title: "holder", prompt: "")
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor { store.summaries.first { $0.id == asker }?.status == .running }

        #expect(await recoveryCoordinator.arbitrate(
            sessionID: asker, task: "prepare another edit", files: ["owned.txt"]
        ).resolution == .proceed)
        #expect(await store.arbitrate(
            sessionID: holder, task: "hold shared", files: ["shared.txt"]).resolution == .proceed)
        let arbitration = Task {
            await recoveryCoordinator.arbitrate(
                sessionID: asker, task: "replace the shared greeting", files: ["shared.txt"])
        }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }

        await stopWaitingTurn.open()
        await waitFor {
            store.summaries.first { $0.id == asker }?.disposition == .waitingBackground
        }
        #expect(store.sessionsWaitingForAccess.contains(asker))
        let heldWhileWaiting = await store.lockQueueSnapshot()
        #expect(heldWhileWaiting.files.first { $0.path == "owned.txt" }?.holders.contains {
            $0.sessionID == asker
        } == true)

        // Lock recovery is a first-class background monitor, not an ordinary clean turn awaiting
        // classification. Let every turn-end pipeline settle and verify the structural state is
        // both displayed and persisted; it must not become Done, demand attention, or qualify for
        // automatic archival merely because the provider's original turn ended.
        await store.awaitOpenSessionSettled()
        let monitoring = try #require(store.summaries.first { $0.id == asker })
        #expect(monitoring.status == .awaitingInput)
        #expect(monitoring.disposition == .waitingBackground)
        #expect(monitoring.statusLabel == "Monitoring…")
        #expect(!monitoring.isCompleted)
        #expect(!monitoring.needsAttention)
        let persisted = try #require(
            await store.sessions(for: project.id).first { $0.id == asker })
        #expect(persisted.lastTurnDisposition == .waitingBackground)
        store.openProject(project.id)  // ensure chat selection cannot be what spares this session
        store.autoArchiveIdleInterval = 0
        await store.sweepAutoArchive()
        #expect(store.summaries.first { $0.id == asker }?.archived == false)

        await store.forceReleaseLocks(holder)
        #expect((await withTimeout { await arbitration.value })?.resolution == .proceed)
        let worktree = try #require(
            await store.sessions(for: project.id).first { $0.id == asker }?.worktreePath)
        await waitFor { repo.read("shared.txt", in: worktree) == "retried after wake\n" }
        #expect(repo.read("shared.txt", in: worktree) == "retried after wake\n")
        let prompt = askerBackend.get()?.lastResume?.prompt?.plainText ?? ""
        #expect(prompt.contains("[Nucleic lock monitor]"))
        #expect(prompt.contains("replace the shared greeting"))
        #expect(prompt.contains("Re-read"))
    }

    /// A contended edit parks LOUDLY: the blocked chat gets a VISIBLE transcript note (not the
    /// default-hidden `lockEvent` class) naming the contended file and the holding chat, plus
    /// banner state (`lockWaits`) carrying files + holders for the in-chat contention banner.
    /// The wait itself is unbounded — an hour-long hold is legitimate — so the escape hatch is
    /// the manual release the note/banner point at, exercised here to end the wait.
    @Test func contendedEditParksWithAVisibleWaitingNote() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // Empty prompts → controllers exist without racing an agent turn.
        let a = try await store.createSession(in: project, title: "alpha", prompt: "")
        let b = try await store.createSession(in: project, title: "bravo", prompt: "")

        #expect(await store.arbitrate(sessionID: a, task: "edit", files: ["shared.txt"]).resolution == .proceed)
        let arbitration = Task { await store.arbitrate(sessionID: b, task: "edit", files: ["shared.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(b) }

        // The banner state names what b waits on and who holds it.
        let wait = try #require(store.lockWaits[b])
        #expect(wait.files == ["shared.txt"])
        #expect(wait.holders.map(\.sessionID) == [a])
        #expect(wait.holders.map(\.title) == ["alpha"])

        // And the park is a visible line in b's transcript — not hidden behind the lock-events
        // filter — naming the file and the holding chat.
        store.openSessionID = b
        await store.awaitOpenSessionSettled()
        #expect(store.openTranscript.contains {
            if case .note(let n) = $0.kind {
                return !n.lockEvent && n.text.contains("Waiting for access to shared.txt")
                    && n.text.contains("alpha")
            }
            return false
        })

        // The escape hatch the note/banner point at: releasing the holder grants b.
        await store.forceReleaseLocks(a)
        // Bounded: a regression that stops the release from granting must FAIL this test, not
        // hang the whole suite — the waiter itself has no timeout by design (LOCKING §4.2).
        let granted = await withTimeout { await arbitration.value }
        #expect(granted?.resolution == .proceed)
        #expect(store.lockWaits[b] == nil)
    }

    /// Contention is a LINE, not a pair: with two chats queued behind a holder, the first releases
    /// to the front of the queue — and the chat still waiting is now blocked by that *new* holder.
    /// Its banner state must follow the lock down the queue rather than freezing on whoever held
    /// the file when it parked (a name that is, by then, simply wrong — and a "Release locks"
    /// button aimed at locks nobody holds).
    @Test func aQueuedChatsBannerNamesTheCurrentHolderNotTheOneItParkedBehind() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)  // the pass that re-derives the holders
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        let a = try await store.createSession(in: project, title: "alpha", prompt: "")
        let b = try await store.createSession(in: project, title: "bravo", prompt: "")
        let c = try await store.createSession(in: project, title: "charlie", prompt: "")

        // alpha holds shared.txt; bravo and charlie both queue behind it.
        #expect(await store.arbitrate(sessionID: a, task: "edit", files: ["shared.txt"]).resolution == .proceed)
        let bravo = Task { await store.arbitrate(sessionID: b, task: "edit", files: ["shared.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(b) }
        let charlie = Task { await store.arbitrate(sessionID: c, task: "edit", files: ["shared.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(c) }
        #expect(store.lockWaits[c]?.holders.map(\.title) == ["alpha"])
        let parkedAt = try #require(store.lockWaits[c]?.since)

        // alpha releases: bravo (the queue's head) is granted, and charlie keeps waiting — now on
        // bravo. The banner must say "bravo", and the release hatch must aim at bravo's locks.
        await store.forceReleaseLocks(a)
        let bravoGranted = await withTimeout { await bravo.value }
        #expect(bravoGranted?.resolution == .proceed)
        await waitFor { store.lockWaits[c]?.holders.map(\.title) == ["bravo"] }
        #expect(store.lockWaits[c]?.holders.map(\.sessionID) == [b])
        #expect(store.lockWaits[c]?.files == ["shared.txt"])
        // The wait's own clock is charlie's, not the holder's — a new blocker taking over does
        // not restart how long charlie has been queued.
        #expect(store.lockWaits[c]?.since == parkedAt)

        // And releasing the *current* holder is what finally grants charlie.
        await store.forceReleaseLocks(b)
        let charlieGranted = await withTimeout { await charlie.value }
        #expect(charlieGranted?.resolution == .proceed)
        #expect(store.lockWaits[c] == nil)
    }

    // MARK: - Host-command concurrency (HOST_EXEC §concurrency) — own-worktree exemption

    @Test func hostCommandGateExemptsSessionsInTheirOwnWorktree() async throws {
        // Classic (per-session-worktree) sessions each build in their own checkout, so two similar
        // host commands must NOT flag each other: the gate is skipped up front and nothing is
        // registered, leaving each invisible to the other (HOST_EXEC §concurrency, own-worktree
        // exemption). This is the case the user asked us to stop warning about.
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        // Empty prompt → no agent run, so the worktrees/controllers exist without racing a turn.
        let a = try await store.createSession(in: created, title: "alpha", prompt: "")
        let b = try await store.createSession(in: created, title: "bravo", prompt: "")

        // A "starts" a build: cleared, and — being in its own worktree — registers no slot.
        #expect(await store.beginHostCommand(sessionID: a, command: "swift build", override: false) == .clear)
        #expect(store.runningHostCommands.isEmpty)
        // B starts a similar build: still cleared (A is invisible, and B is itself exempt).
        #expect(
            await store.beginHostCommand(
                sessionID: b, command: "swift build && swift test", override: false) == .clear)
        #expect(store.runningHostCommands.isEmpty)
    }

    @Test func hostCommandGateStillFlagsSharedTrunkSessions() async throws {
        // nvrsion sessions share the one trunk build directory, so two builds there DO contend —
        // the gate still fires and names the other session (HOST_EXEC §concurrency). Proves the
        // exemption is scoped to *own*-worktree sessions, not a blanket disable.
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)
        #expect(project.nvrsionActive)

        let a = try await store.createSession(in: project, title: "alpha", prompt: "")
        let b = try await store.createSession(in: project, title: "bravo", prompt: "")

        // A claims a slot for its build; being on the shared trunk it IS registered.
        #expect(await store.beginHostCommand(sessionID: a, command: "swift build", override: false) == .clear)
        #expect(store.runningHostCommands[a] != nil)
        // B's different-toolchain build on the same trunk conflicts, naming A.
        guard case .conflict(let conflicts) = await store.beginHostCommand(
            sessionID: b, command: "cargo build", override: false)
        else { Issue.record("expected a conflict on the shared trunk"); return }
        #expect(conflicts.contains { $0.sessionID == a })
    }

    @Test func nvrsionKeepWarmSweepReleasesAnIdleHeldLock() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = makeStore(repo: repo, now: clock.now)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // A session that doesn't run (empty prompt) — so no turn-end clears the warm set under us.
        let a = try await store.createSession(in: project, title: "alpha", prompt: "")
        // It holds shared.txt (acquired via arbitrate); mark it warm with a 1s window, as a land would.
        #expect(await store.arbitrate(sessionID: a, task: "edit", files: ["shared.txt"]).resolution == .proceed)
        await store.nvrsionGovernor.warmed(a, "shared.txt", idleSeconds: 1)

        // Before the window elapses, the sweep keeps the lock held (keep-warm).
        #expect(await store.runNvrsionSweep() == false)
        let held = await store.lockQueueSnapshot()
        #expect(held.files.contains { $0.path == "shared.txt" && $0.holders.contains { $0.sessionID == a } })

        // Past the window, the sweep releases it without waiting for the turn to end (NVRSION §4).
        clock.advance(2)
        #expect(await store.runNvrsionSweep() == true)
        let freed = await store.lockQueueSnapshot()
        #expect(!freed.files.contains { $0.path == "shared.txt" })
    }

    @Test func nvrsionPromoteShipsTrunkWorkToTheRealBranch() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // Nothing landed yet → the sidebar Integrate button rests at its checkmark.
        #expect(store.nvrsionHasPendingIntegration(project.id) == false)

        // A scripted session lands made.txt on the trunk.
        let session = try await store.createSession(in: project, title: "alpha", prompt: "go")
        store.openSessionID = session
        await store.awaitOpenSessionSettled()

        // The landed edit flips the button to its up-arrow — there's work to integrate.
        #expect(store.nvrsionHasPendingIntegration(project.id) == true)

        let mainBefore = try await repo.revParse("refs/heads/main")
        // Promote → the real branch (main) gets the trunk's work as one squashed commit.
        #expect(await store.promoteNvrsionTrunk(project.id) == true)
        #expect(try await repo.revParse("refs/heads/main") != mainBefore)
        #expect(repo.read("made.txt", in: repo.root) == "by agent\n")
        // And once promoted, it settles back to the checkmark — nothing left to integrate.
        #expect(store.nvrsionHasPendingIntegration(project.id) == false)

        // Nothing new on the trunk now → a second promote reports nothing-to-promote.
        #expect(await store.promoteNvrsionTrunk(project.id) == false)
        #expect(store.lastError?.contains("Nothing on the nvrsion trunk") == true)
    }

    @Test func nvrsionPromoteCommitMessageIsTheRunningChangeSummary() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.intelligence = FixedTrunkSummaryIntelligence()  // deterministic per-turn fold
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // A scripted session lands made.txt; at turn-end its contribution folds into the trunk's
        // running change summary (here the stub returns a fixed line).
        let session = try await store.createSession(in: project, title: "alpha", prompt: "go")
        store.openSessionID = session
        await store.awaitOpenSessionSettled()

        // Promote captions the squashed commit with the running summary as `nvrsion: <summary>` —
        // not the legacy fixed "promote trunk to main" line.
        #expect(await store.promoteNvrsionTrunk(project.id) == true)
        let body = try await repo.run(["log", "-1", "--format=%B", "main"]).stdout
        #expect(body.contains("nvrsion: Add the made.txt fixture"))
        #expect(!body.contains("promote trunk to main"))
    }

    @Test func nvrsionPromoteMessageFormatsSummaryAndFallsBack() {
        // A summary becomes the `nvrsion: <summary>` subject, with internal newlines collapsed.
        #expect(AppStore.nvrsionPromoteMessage(summary: "Add a\n  Fix b", base: "main")
            == "nvrsion: Add a Fix b")
        // An empty/blank summary falls back to the legacy fixed line.
        #expect(AppStore.nvrsionPromoteMessage(summary: "   ", base: "main")
            == "nvrsion: promote trunk to main")
    }

    @Test func nvrsionTrunkAutoIntegratesOnceTheProjectFallsQuiet() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // A scripted session lands made.txt on the trunk and then finishes its turn.
        let session = try await store.createSession(in: project, title: "alpha", prompt: "go")
        store.openSessionID = session
        await store.awaitOpenSessionSettled()

        // There's work to integrate and no chat is mid-turn → integration is available, so the
        // auto-integrate countdown is armed (we don't wait out the real 3 s — we fire it directly).
        #expect(store.nvrsionHasPendingIntegration(project.id) == true)
        #expect(store.nvrsionIntegrationAvailable(project.id) == true)
        #expect(store.nvrsionAutoIntegrationArmed(project.id) == true)

        // The countdown elapses → it promotes on its own, exactly as the manual button would.
        let mainBefore = try await repo.revParse("refs/heads/main")
        await store.fireNvrsionAutoIntegration(project.id)
        #expect(try await repo.revParse("refs/heads/main") != mainBefore)
        #expect(repo.read("made.txt", in: repo.root) == "by agent\n")
        // Promoted → nothing left to integrate and the countdown is stood down.
        #expect(store.nvrsionHasPendingIntegration(project.id) == false)
        #expect(store.nvrsionIntegrationAvailable(project.id) == false)
        #expect(store.nvrsionAutoIntegrationArmed(project.id) == false)
    }

    @Test func nvrsionAutoIntegrateFlagsAConflictAndStandsDown() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // A scripted session lands made.txt="by agent\n" on the trunk and finishes.
        let session = try await store.createSession(in: project, title: "alpha", prompt: "go")
        store.openSessionID = session
        await store.awaitOpenSessionSettled()
        #expect(store.nvrsionHasPendingIntegration(project.id) == true)

        // Meanwhile the real branch grows a *different* made.txt — so squashing the trunk into main
        // will conflict add/add.
        try repo.write("made.txt", "hand edit\n")
        try await repo.run(["add", "made.txt"])
        try await repo.run(["-c", "commit.gpgsign=false", "commit", "-m", "hand edit"])
        let mainConflicted = try await repo.revParse("refs/heads/main")

        // The countdown fires → the promote conflicts. Integration couldn't run automatically, so the
        // project is flagged (sidebar shows a red ✗), main is untouched, and the work still pends.
        await store.fireNvrsionAutoIntegration(project.id)
        #expect(store.nvrsionIntegrationFailure(project.id)?.contains("conflicted") == true)
        #expect(try await repo.revParse("refs/heads/main") == mainConflicted)  // promote rolled back
        #expect(store.nvrsionHasPendingIntegration(project.id) == true)

        // While flagged the countdown stands down — it must not auto-retry a wedged promote.
        await store.refreshNvrsionPending(project.id)
        #expect(store.nvrsionAutoIntegrationArmed(project.id) == false)

        // Resolve the conflict on the base branch (drop the hand edit), then a manual retry succeeds
        // and clears the flag — the sidebar drops the red ✗.
        try await repo.run(["reset", "--hard", "HEAD~1"])
        #expect(await store.promoteNvrsionTrunk(project.id) == true)
        #expect(store.nvrsionIntegrationFailure(project.id) == nil)
        #expect(store.nvrsionHasPendingIntegration(project.id) == false)
        #expect(repo.read("made.txt", in: repo.root) == "by agent\n")
    }

    @Test func nvrsionAutoIntegrateStaysDownWithNothingToIntegrate() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // A quiet project with nothing landed on its trunk is not integratable, so the countdown
        // never arms and firing it is a harmless no-op (the gate the running-chat case also relies on).
        #expect(store.nvrsionHasPendingIntegration(project.id) == false)
        #expect(store.nvrsionIntegrationAvailable(project.id) == false)
        #expect(store.nvrsionAutoIntegrationArmed(project.id) == false)

        let mainBefore = try await repo.revParse("refs/heads/main")
        await store.fireNvrsionAutoIntegration(project.id)
        #expect(try await repo.revParse("refs/heads/main") == mainBefore)
    }

    @Test func nvrsionPrelandHookRejectsAnEditFromLanding() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        // Enable nvrsion with a pre-land hook that always fails.
        var p = created
        p.nvrsion = ProjectNvrsion(enabled: true, prelandHook: "exit 1")
        await store.updateProject(p)
        let project = try #require(store.project(created.id))
        #expect(project.nvrsionActive)

        let session = try await store.createSession(in: project, title: "alpha", prompt: "go")
        store.openSessionID = session
        await store.awaitOpenSessionSettled()

        // The scripted edit was rejected by the hook, so it never landed on the trunk.
        let trunkPath = project.resolvedTrunkPath
        let inTrunk = try await repo.run(["cat-file", "-e", "HEAD:made.txt"], in: trunkPath)
        #expect(inTrunk.status != 0)  // made.txt is not in the trunk's committed tree
        // And a rejection note was posted.
        #expect(store.openTranscript.contains {
            if case .note(let n) = $0.kind { return n.text.contains("pre-land check rejected") }
            return false
        })
    }

    /// A store whose scripted agent writes a file named after the chat's title (so two chats land
    /// *disjoint* files on the shared trunk), and — for any title in `slowTitles` — stays mid-turn
    /// (lands its file, then blocks without finishing) so a sibling can be promoted while it "works".
    private func makeStorePerSessionFileStore(
        repo: GitTestRepo, slowTitles: Set<String> = []
    ) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir, now: now
        ) { session in
            let wtPath = session.worktreePath ?? ""
            let title = session.title
            let isSlow = slowTitles.contains(title)
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-\(title)", model: "m", cwd: wtPath, toolNames: ["Write"])))
                let rel = "\(title).txt"
                try? "by \(title)\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent(rel),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: rel, kind: .add)))
                if isSlow {
                    // Stay mid-turn: never emit turnCompleted/runFinished. Cancellation-aware sleep
                    // so shutdown unblocks it cleanly at teardown.
                    try? await Task.sleep(for: .seconds(3600))
                    return
                }
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    @Test func nvrsionPromotesOneChatWithoutWaitingOnALongRunningSibling() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        // bravo never finishes its turn — it stands in for the "very long session" the user shouldn't
        // have to wait on before integrating alpha's finished work.
        let store = makeStorePerSessionFileStore(repo: repo, slowTitles: ["bravo"])
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)
        let trunkPath = project.resolvedTrunkPath

        // alpha lands alpha.txt and finishes its turn.
        let alpha = try await store.createSession(in: project, title: "alpha", prompt: "go")
        store.openSessionID = alpha
        await store.awaitOpenSessionSettled()

        // bravo lands bravo.txt but keeps working (mid-turn) — wait until its file is on the trunk.
        let bravo = try await store.createSession(in: project, title: "bravo", prompt: "go")
        await waitForAsync {
            ((try? await repo.run(["cat-file", "-e", "HEAD:bravo.txt"], in: trunkPath))?.status ?? 1) == 0
        }
        // A long-running sibling means the *whole-trunk* integrate is unavailable (it would squash
        // bravo's half-written work) — this is exactly the wait the per-chat promote removes.
        #expect(store.isAnySessionRunning(in: project.id) == true)
        #expect(store.nvrsionIntegrationAvailable(project.id) == false)

        let mainBefore = try await repo.revParse("refs/heads/main")
        // Promote ONLY alpha — it ships even though bravo is still working.
        #expect(await store.promoteNvrsionSession(alpha) == true)
        #expect(try await repo.revParse("refs/heads/main") != mainBefore)
        #expect(repo.read("alpha.txt", in: repo.root) == "by alpha\n")
        #expect(repo.read("bravo.txt", in: repo.root) == nil)   // bravo's work did NOT ship
        // bravo's landed work is untouched on the trunk, and its lock/keep-warm state is intact —
        // the per-chat promote never reset or rewrote the trunk branch.
        #expect(repo.read("bravo.txt", in: trunkPath) == "by bravo\n")
        #expect(store.isAnySessionRunning(in: project.id) == true)
        #expect(store.nvrsionHasPendingIntegration(project.id) == true)  // bravo still pending

        // Trying to promote bravo while it's mid-turn is refused (don't ship a half-written change),
        // without disturbing anything — the gate is on *this* chat's turn, not the project's.
        #expect(await store.promoteNvrsionSession(bravo) == false)
        #expect(store.lastError?.contains("still working") == true)
    }

    @Test func nvrsionPerChatPromoteReportsNothingWhenTheChatHasNoTrunkWork() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStorePerSessionFileStore(repo: repo)
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)

        // alpha lands work; a second, never-prompted chat lands nothing.
        let alpha = try await store.createSession(in: project, title: "alpha", prompt: "go")
        store.openSessionID = alpha
        await store.awaitOpenSessionSettled()
        let idle = try await store.createSession(in: project, title: "idle", prompt: "")

        // Promoting the idle chat ships nothing and says so; alpha's work stays pending.
        #expect(await store.promoteNvrsionSession(idle) == false)
        #expect(store.lastError?.contains("nothing on the nvrsion trunk") == true)
        #expect(store.nvrsionHasPendingIntegration(project.id) == true)
    }

    /// Regression: a session that writes a file *outside* the trunk worktree — e.g. a plan or
    /// memory file under the app-support `claude-home` dir — must NOT be landed. Agents report
    /// absolute paths, and one outside the trunk can't reduce to a repo-relative pathspec; handing
    /// it to `git add` drew `pathspec '…' did not match any file(s) known to git` and surfaced a
    /// spurious "nvrsion could not land" note. The out-of-trunk edit is now ignored, while a real
    /// in-trunk edit in the same turn still lands cleanly.
    @Test func nvrsionIgnoresEditsOutsideTheTrunkWorktree() async throws {
        let repo = try await GitTestRepo(controlled: true)  // nvrsion is Control-only (NVRSION §10)
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // A claude-home-style plan path under app-support — absolute, but NOT under the trunk.
        let outsidePlan = (repo.container as NSString)
            .appendingPathComponent("claude-home/plans/tidy-plotting-yeti.md")
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                // A real in-trunk edit — lands.
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent("made.txt"),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "made.txt", kind: .add)))
                // The agent also writes a plan under claude-home (outside the trunk) — must be ignored.
                e.emit(.fileChange(FileChange(path: outsidePlan, kind: .add)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let created = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let project = await enableNvrsion(store, created)
        #expect(project.nvrsionActive)

        let session = try await store.createSession(in: project, title: "make a file", prompt: "go")
        store.openSessionID = session
        await store.awaitOpenSessionSettled()

        let trunkPath = project.resolvedTrunkPath
        // The in-trunk edit landed as a path-scoped commit; the out-of-trunk plan did not.
        let names = try await repo.run(["show", "--name-only", "--format=", "HEAD"], in: trunkPath).stdout
        #expect(names.contains("made.txt"))
        #expect(!names.contains("tidy-plotting-yeti.md"))
        // And no spurious land-failure note was surfaced for the out-of-trunk write.
        #expect(!store.openTranscript.contains {
            if case .note(let n) = $0.kind { return n.text.contains("could not land") }
            return false
        })
    }

    @Test func nvrsionCanBeEnabledWithIdleChatsAndExistingSessionsKeepTheirMode() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project0 = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        // A worktree-mode chat (nvrsion off) finishes its turn and rests at awaitingInput
        // ("complete"). It made its own isolated per-session worktree branch.
        let legacy = try await store.createSession(in: project0, title: "legacy", prompt: "go")
        await waitFor { store.summaries.first { $0.id == legacy }?.status == .awaitingInput }
        #expect(try await repo.run(["branch", "--list"]).stdout.contains("nucleic/legacy"))

        // Enabling nvrsion is ALLOWED despite the idle chat — there is no flip-safety block, because
        // a session's mode is fixed at creation (the user's reported bug: "complete" chats blocked it).
        let project = await enableNvrsion(store, project0)
        #expect(project.nvrsionActive)

        // A NEW chat uses the shared trunk; the existing chat keeps its worktree, so the two models
        // never mix on live work.
        let fresh = try await store.createSession(in: project, title: "fresh", prompt: "go")
        await waitFor { store.summaries.first { $0.id == fresh }?.status == .awaitingInput }
        let branches = try await repo.run(["branch", "--list"]).stdout
        #expect(branches.contains("nucleic/legacy"))   // legacy still on its own worktree branch
        #expect(branches.contains("nucleic/trunk"))    // fresh's edit landed on the shared trunk
        #expect(!branches.contains("nucleic/fresh"))   // fresh made NO per-session worktree
    }

    @Test func archivedWorktreeCleanupReclaimsPastThresholdThenRestoresOnUnarchive() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let store = makeStore(repo: repo, now: { clock.get() })

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "make a file", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/make-a-file")
        #expect(FileManager.default.fileExists(atPath: wtPath))

        #expect(store.archivedWorktreeCleanupInterval
            == AppStore.defaultArchivedWorktreeCleanupInterval)
        // The scripted turn emits no assistant prose, so classification leaves the disposition
        // nil — hand-mark the chat Done first, since the sweep only reclaims Done chats.
        await store.markSessionDone(sessionID)
        await store.setSessionArchived(sessionID, true)

        // Just archived (archivedAt == now): under the threshold, so the worktree stays.
        await store.sweepArchivedWorktrees()
        #expect(FileManager.default.fileExists(atPath: wtPath))

        // Exactly one day later it has reached the threshold — the checkout is reclaimed,
        // while the branch is kept.
        clock.set(t0.addingTimeInterval(AppStore.defaultArchivedWorktreeCleanupInterval))
        await store.sweepArchivedWorktrees()
        #expect(!FileManager.default.fileExists(atPath: wtPath))
        let branch = try await repo.run(["rev-parse", "--verify", "--quiet", "refs/heads/nucleic/make-a-file"])
        #expect(branch.ok)

        // Unarchiving re-creates the worktree, with the agent's (WIP-committed) file restored.
        await store.setSessionArchived(sessionID, false)
        #expect(FileManager.default.fileExists(atPath: wtPath))
        #expect(FileManager.default.fileExists(
            atPath: (wtPath as NSString).appendingPathComponent("made.txt")))
    }

    @Test func archivedWorktreeCleanupSparesChatsWhoseWorkIsNotDone() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let store = makeStore(repo: repo, now: { clock.get() })

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "unfinished", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/unfinished")
        #expect(FileManager.default.fileExists(atPath: wtPath))

        // Archived while its work is NOT done (the scripted turn emits no prose, so the
        // disposition never classified `.completed`): even far past the threshold, the sweep
        // leaves the checkout alone — reclaim-and-WIP-commit is reserved for Done chats.
        await store.setSessionArchived(sessionID, true)
        clock.set(t0.addingTimeInterval(AppStore.defaultArchivedWorktreeCleanupInterval * 3))
        await store.sweepArchivedWorktrees()
        #expect(FileManager.default.fileExists(atPath: wtPath))

        // Marking the chat Done makes it eligible — the next sweep reclaims it.
        await store.markSessionDone(sessionID)
        await store.sweepArchivedWorktrees()
        #expect(!FileManager.default.fileExists(atPath: wtPath))
    }

    /// The sweep must never pull the checkout out from under the chat on screen. Archiving the
    /// open chat closes it, so "open" and "archived" look mutually exclusive — but an archived
    /// chat is an ordinary clickable sidebar row, and opening one from the Archived group makes
    /// it the open chat while it stays archived. Reclaiming it there leaves the user reading and
    /// typing into a chat whose working directory (and whose agent's cwd) no longer exists.
    @Test func archivedWorktreeCleanupSparesTheChatThatIsOpen() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let store = makeStore(repo: repo, now: { clock.get() })

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "make a file", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/make-a-file")
        await store.markSessionDone(sessionID)
        await store.setSessionArchived(sessionID, true)
        // Archiving closed it — the ordering that was already safe.
        #expect(store.openSessionID == nil)

        // The user clicks the row under Archived. `openSession` doesn't unarchive, so the chat is
        // now both open and archived, and past the reclaim threshold.
        let summary = try #require(store.summaries.first { $0.id == sessionID })
        store.openSession(summary)
        #expect(store.openSessionID == sessionID)
        clock.set(t0.addingTimeInterval(AppStore.defaultArchivedWorktreeCleanupInterval * 3))

        await store.sweepArchivedWorktrees()
        #expect(FileManager.default.fileExists(atPath: wtPath))
        #expect(FileManager.default.fileExists(
            atPath: (wtPath as NSString).appendingPathComponent("made.txt")))

        // Nothing is lost by waiting: it's eligible again the moment the user looks elsewhere.
        store.openSessionID = nil
        await store.sweepArchivedWorktrees()
        #expect(!FileManager.default.fileExists(atPath: wtPath))
    }

    /// Report a Problem is pressed precisely when a chat is broken, so no single broken component
    /// may sink the capture. With the checkout reclaimed out from under it — the worst case the
    /// sweep above can produce — the report still comes back, carrying the session, the
    /// transcript, and an explicit issue for the part that couldn't be gathered. A `nil` here is
    /// what the button feels like when it "does nothing".
    @Test func problemReportSurvivesAReclaimedWorktree() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let store = makeStore(repo: repo, now: { clock.get() })

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "make a file", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/make-a-file")
        await store.markSessionDone(sessionID)
        await store.setSessionArchived(sessionID, true)
        clock.set(t0.addingTimeInterval(AppStore.defaultArchivedWorktreeCleanupInterval))
        await store.sweepArchivedWorktrees()
        #expect(!FileManager.default.fileExists(atPath: wtPath))

        store.openSessionID = sessionID
        let report = try #require(await store.diagnosticReportForOpenSession())
        #expect(report.session.id == sessionID)
        #expect(!report.transcript.normalizedEvents.isEmpty)
        // The one component that genuinely can't be captured says so, as data.
        #expect(report.workingTree.status != .captured)
        #expect(report.workingTree.unavailableReason != nil)
    }

    @Test func archivedWorktreeCleanupDisabledByNeverSetting() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "keep me", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/keep-me")
        store.archivedWorktreeCleanupInterval = nil  // "Never"
        await store.setSessionArchived(sessionID, true)
        await store.sweepArchivedWorktrees()

        #expect(FileManager.default.fileExists(atPath: wtPath))  // nothing reclaimed
    }

    /// The opt-in branch-deleting policy end to end: with it on, the sweep takes the branch as
    /// well as the checkout, and unarchiving can only hand back an empty worktree at the chat's
    /// base commit — with `lastError` telling the user so rather than letting them find out
    /// from a missing file.
    @Test func archivedWorktreeCleanupDeletesBranchWhenOptedIn() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let store = makeStore(repo: repo, now: { clock.get() })

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "make a file", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/make-a-file")
        #expect(FileManager.default.fileExists(atPath: wtPath))
        // Off by default — the toggle, not the timer, is what destroys work.
        #expect(store.archivedWorktreeCleanupDeletesBranch == false)
        store.archivedWorktreeCleanupDeletesBranch = true

        await store.markSessionDone(sessionID)
        await store.setSessionArchived(sessionID, true)
        clock.set(t0.addingTimeInterval(AppStore.defaultArchivedWorktreeCleanupInterval))
        await store.sweepArchivedWorktrees()

        #expect(!FileManager.default.fileExists(atPath: wtPath))
        let branch = try await repo.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/nucleic/make-a-file"])
        #expect(!branch.ok)  // the branch went with the checkout

        // Unarchiving no longer substitutes an empty checkout at the base commit: with the branch
        // gone, only Hydrangea Copies can reconstruct the work, and there is no node here. So the
        // path stays absent — and the failure has to be spoken, naming the branch, rather than
        // leaving the unarchive with neither a worktree nor a word about why.
        await store.setSessionArchived(sessionID, false)
        #expect(!FileManager.default.fileExists(atPath: wtPath))
        #expect(!FileManager.default.fileExists(
            atPath: (wtPath as NSString).appendingPathComponent("made.txt")))
        #expect(store.lastError?.contains("nucleic/make-a-file") == true)
    }

    /// A chat whose checkout was already reclaimed under the old (branch-keeping) default is
    /// still owed its branch once the policy is turned on — the sweep must not skip it just
    /// because there's no worktree left on disk to remove.
    @Test func archivedWorktreeCleanupCatchesUpBranchesOfAlreadyReclaimedChats() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let store = makeStore(repo: repo, now: { clock.get() })

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "make a file", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/make-a-file")
        await store.markSessionDone(sessionID)
        await store.setSessionArchived(sessionID, true)
        clock.set(t0.addingTimeInterval(AppStore.defaultArchivedWorktreeCleanupInterval))

        // First sweep under the default: checkout reclaimed, branch kept.
        await store.sweepArchivedWorktrees()
        #expect(!FileManager.default.fileExists(atPath: wtPath))
        #expect(try await repo.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/nucleic/make-a-file"]).ok)

        // The user turns the toggle on afterwards; the next sweep finishes the job.
        store.archivedWorktreeCleanupDeletesBranch = true
        await store.sweepArchivedWorktrees()
        #expect(try await repo.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/nucleic/make-a-file"]).ok == false)
    }

    /// End-to-end idle-chat storage compression (the Hydrangea "All Copies" role): the sweep packs
    /// a long-idle chat's `sessions/<id>/` into `sessions/<id>.tar.gz`, the sidebar row
    /// survives, and opening the chat unpacks everything byte-identically. Both gates hold it
    /// off: a live controller (however idle the chat), and the nil-interval default the
    /// Optimized-storage role leaves in place.
    @Test func sessionStorageCompressionPacksIdleChatsAndOpenRestores() async throws {
        // Archive mutations are off by default (SessionStorageContainmentTests); this test is
        // the one that keeps the compress/unpack code itself covered, so it opts in. The
        // process-wide domain, not a task-local: the open path hydrates on detached tasks.
        UserDefaults.standard.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
        defer { UserDefaults.standard.removeObject(forKey: SessionStorageSettings.archiveMutationsKey) }
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let worktrees = GitWorktreeManager(now: { clock.get() })
        // Text-only turn: no file writes, so the chat carries no diff and stays out of the
        // launch eager-recovery set — the lazy path a genuinely week-idle chat takes.
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "",
                    toolNames: [])))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "Fixed the bug and added a test. All tests pass.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let sessionID: SessionID
        let db = try GRDBMetadataStore(path: dbPath)
        do {
            let store = AppStore(
                database: db, worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
            let project = await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main")!
            sessionID = try await store.createSession(in: project, title: "old-chat", prompt: "go")
            await waitFor { store.summaries.first { $0.id == sessionID }?.status == .awaitingInput }
            // Let the turn's async classification land before touching the clock — its
            // `setDisposition` bumps `updatedAt`, and a bump stamped after the jump below
            // would make the chat look freshly active to the idle cutoff.
            await waitFor {
                store.summaries.first { $0.id == sessionID }?.disposition == .completed
            }

            // A chat with a live controller is never compressed, however idle it looks.
            store.sessionStorageCompressionInterval = 7 * 86_400
            clock.set(t0.addingTimeInterval(8 * 86_400))
            await store.sweepCompressibleSessionStorage()
            try? await Task.sleep(for: .milliseconds(300))
            #expect(FileManager.default.fileExists(
                atPath: transcriptsDir.appendingPathComponent(sessionID.rawValue).path))
        }

        // Pin the idle stamp: whatever housekeeping the first store's teardown may still have
        // written, the relaunch phase must see a chat that's been idle since t0.
        var stored = try #require(await db.loadSession(id: sessionID))
        stored.updatedAt = t0
        try await db.saveSession(stored)

        // Relaunch: the row loads lightweight (no controller), the idle chat now eligible.
        let store2 = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()
        #expect(!store2.hasControllerForTesting(sessionID))

        let dir = transcriptsDir.appendingPathComponent(sessionID.rawValue, isDirectory: true)
        let archive = URL(fileURLWithPath: dir.path + ".tar.gz")
        let originalTranscript = try Data(
            contentsOf: dir.appendingPathComponent("transcript.jsonl"))

        // With no interval pushed (the Optimized-storage default), the sweep is a no-op.
        await store2.sweepCompressibleSessionStorage()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(!FileManager.default.fileExists(atPath: archive.path))

        // The "All Copies" role pushes an interval → the idle chat packs away.
        store2.sessionStorageCompressionInterval = 7 * 86_400
        await store2.sweepCompressibleSessionStorage()
        await waitFor({
            FileManager.default.fileExists(atPath: archive.path)
                && !FileManager.default.fileExists(atPath: dir.path)
        }, timeoutMs: 8000)
        #expect(FileManager.default.fileExists(atPath: archive.path))
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        // Only the file storage moved — the sidebar row is untouched.
        #expect(store2.summaries.contains { $0.id == sessionID })

        // Opening the chat unpacks it transparently: the directory returns byte-identical,
        // the archive is consumed, and the controller hydrates from the restored transcript.
        store2.openSessionID = sessionID
        await waitFor({ store2.openTranscriptReadySessionID == sessionID }, timeoutMs: 8000)
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(!FileManager.default.fileExists(atPath: archive.path))
        #expect(try Data(contentsOf: dir.appendingPathComponent("transcript.jsonl"))
            == originalTranscript)
        #expect(store2.hasControllerForTesting(sessionID))
    }

    /// Settings → Disk Space → "Clean Up", end to end on the case it exists for: a Mac where the
    /// background compression sweep is switched off (the Optimized-storage role pushes no
    /// interval), carrying a backlog deeper than one background pass would ever clear.
    ///
    /// Two things are pinned. The interval the button passes down overrides the nil the background
    /// gate leaves in place — the gate answers "should this Mac compress on its own?", which is a
    /// different question from "may the user ask for it" — and the pass *loops* rather than
    /// stopping at the per-sweep cap, so a backlog drains in one press instead of over hours. The
    /// chats themselves survive: every sidebar row is still there afterwards.
    @Test func manualReclamationDrainsCompressionBacklogTheBackgroundSweepSkips() async throws {
        UserDefaults.standard.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
        defer { UserDefaults.standard.removeObject(forKey: SessionStorageSettings.archiveMutationsKey) }
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let worktrees = GitWorktreeManager(now: { clock.get() })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "",
                    toolNames: [])))
                e.emit(.assistantText(TextChunk(
                    messageID: "a", text: "Done.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        // More chats than one background pass compresses (`maxCompressionsPerSweep` is 4), so a
        // single capped sweep provably cannot finish what the manual pass must.
        let backlog = 7
        var sessionIDs: [SessionID] = []
        let db = try GRDBMetadataStore(path: dbPath)
        do {
            let store = AppStore(
                database: db, worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
            let project = await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main")!
            for index in 0..<backlog {
                let id = try await store.createSession(
                    in: project, title: "old-\(index)", prompt: "go")
                sessionIDs.append(id)
                await waitFor { store.summaries.first { $0.id == id }?.status == .awaitingInput }
                await waitFor {
                    store.summaries.first { $0.id == id }?.disposition == .completed
                }
            }
        }

        // Pin every chat's idle stamp past whatever the first store's teardown wrote.
        for id in sessionIDs {
            var stored = try #require(await db.loadSession(id: id))
            stored.updatedAt = t0
            try await db.saveSession(stored)
        }
        clock.set(t0.addingTimeInterval(30 * 86_400))

        let store2 = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()

        let archives = sessionIDs.map { id in
            URL(fileURLWithPath: transcriptsDir.appendingPathComponent(id.rawValue).path
                + ".tar.gz")
        }
        func packedCount() -> Int {
            archives.count { FileManager.default.fileExists(atPath: $0.path) }
        }

        // The Optimized-storage role pushes no interval, so background maintenance packs nothing
        // however long these chats sit — this is the backlog that never drains on its own.
        await store2.sweepCompressibleSessionStorage()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(packedCount() == 0)

        // The button supplies the interval and loops until the backlog is gone.
        store2.reclaimStorageNow(compressionInterval: 7 * 86_400)
        await waitFor({ store2.storageReclamation.finishedAt != nil }, timeoutMs: 60_000)
        #expect(!store2.storageReclamation.inProgress)
        #expect(packedCount() == backlog)
        #expect(store2.storageReclamation.sessionsCompressed == backlog)
        // Storage moved; not one chat was deleted.
        #expect(Set(store2.summaries.map(\.id)) == Set(sessionIDs))
    }

    @Test func runtimePruneMigratesHistoricStorageAndSkipsUnsafeSessions() async throws {
        UserDefaults.standard.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
        defer { UserDefaults.standard.removeObject(forKey: SessionStorageSettings.archiveMutationsKey) }
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let db = try GRDBMetadataStore(path: nil)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"), isDirectory: true)
        let store = AppStore(
            database: db, worktrees: GitWorktreeManager(now: { clock.get() }),
            transcriptsDir: transcriptsDir, now: { clock.get() }
        ) { _ in ScriptedBackend { _, _ in } }
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        func seedColdSession(_ title: String) async throws -> SessionID {
            let id = SessionID.generate()
            let dir = transcriptsDir.appendingPathComponent(id.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent("claude-home/.codex/.tmp", isDirectory: true),
                withIntermediateDirectories: true)
            try Data("cache".utf8).write(
                to: dir.appendingPathComponent("claude-home/.codex/.tmp/bundle"))
            try Data("canonical".utf8).write(to: dir.appendingPathComponent("transcript.jsonl"))
            try await db.saveSession(Session(
                id: id, projectID: project.id, backend: .codex, title: title,
                status: .finished,
                transcriptPath: dir.appendingPathComponent("transcript.jsonl").path,
                createdAt: t0, updatedAt: t0))
            return id
        }

        let eligible = try await seedColdSession("eligible")
        let compressed = try await seedColdSession("compressed")
        let opened = try await seedColdSession("open")
        let transferring = try await seedColdSession("transfer")
        let compressedDir = transcriptsDir.appendingPathComponent(
            compressed.rawValue, isDirectory: true)
        try SessionStorageArchiver.compress(sessionDir: compressedDir)
        #expect(SessionStorageArchiver.isArchived(sessionDir: compressedDir))
        let live = try await store.createSession(
            in: project, title: "live", model: "gpt-6.1-sol", useWorktree: false,
            startRun: false)
        let liveRuntime = transcriptsDir.appendingPathComponent(
            "\(live.rawValue)/claude-home/.codex/.tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: liveRuntime, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: liveRuntime.appendingPathComponent("bundle"))
        #expect(store.hasControllerForTesting(live))

        store.openSessionID = opened
        try await db.beginTransfer(SessionTransferLock(
            transferID: "runtime-prune-transfer", sessionID: transferring,
            direction: .outbound, peerDeviceID: "peer", state: .streaming,
            createdAt: t0, updatedAt: t0))
        clock.set(t0.addingTimeInterval(8 * 86_400))
        store.sessionRuntimePruneInterval = 7 * 86_400
        await store.sweepPrunableSessionRuntime()

        func runtimeExists(_ id: SessionID) -> Bool {
            FileManager.default.fileExists(atPath: transcriptsDir.appendingPathComponent(
                "\(id.rawValue)/claude-home/.codex/.tmp/bundle").path)
        }
        await waitFor { !runtimeExists(eligible) }
        await waitFor {
            SessionStorageArchiver.isArchived(sessionDir: compressedDir)
                && !SessionStorageArchiver.containsPrunableCodexRuntime(sessionDir: compressedDir)
        }
        #expect(!runtimeExists(eligible))
        #expect(SessionStorageArchiver.isArchived(sessionDir: compressedDir))
        #expect(!SessionStorageArchiver.containsPrunableCodexRuntime(sessionDir: compressedDir))
        #expect(runtimeExists(opened))
        #expect(runtimeExists(transferring))
        #expect(runtimeExists(live))
        #expect(FileManager.default.fileExists(atPath: transcriptsDir.appendingPathComponent(
            "\(eligible.rawValue)/transcript.jsonl").path))
        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: compressedDir))
        #expect(FileManager.default.fileExists(
            atPath: compressedDir.appendingPathComponent("transcript.jsonl").path))
    }

    @Test func archiveSlimSweepRewritesLegacyArchivesOnceAndWritesMarker() async throws {
        UserDefaults.standard.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
        defer { UserDefaults.standard.removeObject(forKey: SessionStorageSettings.archiveMutationsKey) }
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let db = try GRDBMetadataStore(path: nil)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"), isDirectory: true)
        let store = AppStore(
            database: db, worktrees: GitWorktreeManager(now: { t0 }),
            transcriptsDir: transcriptsDir, now: { t0 }
        ) { _ in ScriptedBackend { _, _ in } }
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        /// A session packed by an older build: whole-directory tar, plugin payload included.
        func seedLegacyArchive(_ title: String) async throws -> URL {
            let id = SessionID.generate()
            let dir = transcriptsDir.appendingPathComponent(id.rawValue, isDirectory: true)
            let payload = dir.appendingPathComponent("claude-home/plugins/cache/p", isDirectory: true)
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            try Data("payload".utf8).write(to: payload.appendingPathComponent("x"))
            try Data("canonical".utf8).write(to: dir.appendingPathComponent("transcript.jsonl"))
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = [
                "-czf", SessionStorageArchiver.archiveURL(forSessionDir: dir).path,
                "-C", transcriptsDir.path, id.rawValue,
            ]
            try tar.run()
            tar.waitUntilExit()
            try FileManager.default.removeItem(at: dir)
            try await db.saveSession(Session(
                id: id, projectID: project.id, backend: .claudeCode, title: title,
                status: .finished,
                transcriptPath: dir.appendingPathComponent("transcript.jsonl").path,
                createdAt: t0, updatedAt: t0))
            return dir
        }

        let eligible = try await seedLegacyArchive("eligible")
        let held = try await seedLegacyArchive("transfer")
        let marker = transcriptsDir.appendingPathComponent(
            ".archive-slim-v\(SessionStorageArchiver.archiveSlimVersion)")
        // An in-flight transfer (not an open chat — opening one unpacks it) holds a session out.
        try await db.beginTransfer(SessionTransferLock(
            transferID: "archive-slim-transfer", sessionID: SessionID(rawValue: held.lastPathComponent),
            direction: .outbound, peerDeviceID: "peer", state: .streaming,
            createdAt: t0, updatedAt: t0))

        await store.sweepSlimmableSessionArchives()
        await waitFor { !SessionStorageArchiver.containsSlimmableContent(sessionDir: eligible) }
        #expect(SessionStorageArchiver.isArchived(sessionDir: eligible))
        // The held chat is skipped, so the pass isn't done and the marker is withheld.
        #expect(SessionStorageArchiver.containsSlimmableContent(sessionDir: held))
        await store.sweepSlimmableSessionArchives()
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        try await db.clearTransfer(transferID: "archive-slim-transfer")
        await store.sweepSlimmableSessionArchives()
        await waitFor { !SessionStorageArchiver.containsSlimmableContent(sessionDir: held) }
        #expect(SessionStorageArchiver.isArchived(sessionDir: held))
        // The marker lands on the first pass that sees the rewrite settled.
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: marker.path) {
            await store.sweepSlimmableSessionArchives()
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        // Done for good: later passes do no work at all.
        #expect(!(await store.sweepSlimmableSessionArchives()).madeProgress)
        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: eligible))
        #expect(try String(contentsOf: eligible.appendingPathComponent("transcript.jsonl"), encoding: .utf8)
                == "canonical")
        #expect(!FileManager.default.fileExists(
            atPath: eligible.appendingPathComponent("claude-home/plugins/cache").path))
    }

    @Test func deleteSessionPurgesTranscriptStorage() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "gone", prompt: "go")
        await waitFor { store.summaries.first { $0.id == sessionID }?.status == .awaitingInput }

        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let dir = transcriptsDir.appendingPathComponent(sessionID.rawValue, isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: dir.path))

        // Delete is permanent: the DB row goes AND the transcript directory goes with it —
        // the old behavior left `sessions/<id>/` orphaned on disk forever.
        await store.deleteSession(sessionID)
        #expect(!store.summaries.contains { $0.id == sessionID })
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    /// Retention (`sweepExpiredSessionData`) on an Optimized-storage Mac: an archived chat past
    /// the window is deleted outright — while favorites, recently-archived chats, and the
    /// "Never" default are all spared.
    @Test func retentionDeletesExpiredArchivedChatsOnOptimizedStorage() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let store = makeStore(repo: repo, now: { clock.get() })
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let expired = try await store.createSession(in: project, title: "expired", prompt: "go")
        let pinned = try await store.createSession(in: project, title: "pinned", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == expired }?.status == .awaitingInput
                && store.summaries.first { $0.id == pinned }?.status == .awaitingInput
        }
        await store.setSessionFavorite(pinned, true)
        await store.setSessionArchived(expired, true)
        await store.setSessionArchived(pinned, true)

        // Way past any window, but with the "Never" default the sweep is a no-op.
        clock.set(t0.addingTimeInterval(90 * 86_400))
        await store.sweepExpiredSessionData()
        #expect(store.summaries.contains { $0.id == expired })

        // Opted in at one month (Optimized storage — `hydrangeaFullStorageEnabled` false default):
        // the expired chat is deleted outright; the favorite is spared however old it gets.
        store.sessionDataRetentionInterval = 30 * 86_400
        await store.sweepExpiredSessionData()
        #expect(!store.summaries.contains { $0.id == expired })
        #expect(store.summaries.contains { $0.id == pinned })

        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        #expect(!FileManager.default.fileExists(
            atPath: transcriptsDir.appendingPathComponent(expired.rawValue).path))
    }

    /// Retention on a full-storage ("All Copies") Mac: the same expired archived chat is
    /// compressed in place instead of deleted — the row survives, the data stays recoverable.
    @Test func retentionCompressesInsteadOfDeletingOnFullStorage() async throws {
        // Archive mutations are off by default; opt in so the compress branch stays covered.
        UserDefaults.standard.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
        defer { UserDefaults.standard.removeObject(forKey: SessionStorageSettings.archiveMutationsKey) }
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let worktrees = GitWorktreeManager(now: { clock.get() })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "",
                    toolNames: [])))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let sessionID: SessionID
        do {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            sessionID = try await store.createSession(in: project, title: "kept", prompt: "go")
            await waitFor { store.summaries.first { $0.id == sessionID }?.status == .awaitingInput }
            // Let the turn's async classification land before archiving — a late
            // `setDisposition` persist would otherwise overwrite the archived row and leave the
            // chat ineligible for the sweep below.
            await waitFor {
                store.summaries.first { $0.id == sessionID }?.disposition == .completed
            }
            await store.setSessionArchived(sessionID, true)
        }

        // Relaunch far past the window: no controller, retention on, full storage on.
        clock.set(t0.addingTimeInterval(45 * 86_400))
        let store2 = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()
        #expect(!store2.hasControllerForTesting(sessionID))

        store2.sessionDataRetentionInterval = 30 * 86_400
        store2.hydrangeaFullStorageEnabled = true
        await store2.sweepExpiredSessionData()

        let dir = transcriptsDir.appendingPathComponent(sessionID.rawValue, isDirectory: true)
        let archive = URL(fileURLWithPath: dir.path + ".tar.gz")
        await waitFor({
            FileManager.default.fileExists(atPath: archive.path)
                && !FileManager.default.fileExists(atPath: dir.path)
        }, timeoutMs: 8000)
        #expect(FileManager.default.fileExists(atPath: archive.path))
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        // Compressed, never deleted: the chat itself is still there to reopen.
        #expect(store2.summaries.contains { $0.id == sessionID })
    }

    // MARK: - Orchestra worker lifecycle (cascade + orphan sweep)

    @Test func deleteSupervisorCascadesToItsWorkers() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let supervisor = try await store.createSession(in: project, title: "boss", prompt: "go")
        let worker = try await store.createSession(
            in: project, title: "minion", prompt: "go", spawnedBy: supervisor)
        await waitFor { store.summaries.first { $0.id == worker }?.status == .awaitingInput }
        #expect(store.workerSummaries(for: supervisor).map(\.id) == [worker])
        let workerWorktree = (repo.root as NSString)
            .appendingPathComponent(".nucleic/worktrees/minion")
        #expect(FileManager.default.fileExists(atPath: workerWorktree))

        await store.deleteSession(supervisor)

        // The worker went with its supervisor: row, summary, and worktree all gone.
        #expect(!store.summaries.contains { $0.id == supervisor })
        #expect(!store.summaries.contains { $0.id == worker })
        #expect(!FileManager.default.fileExists(atPath: workerWorktree))
    }

    @Test func archiveSupervisorArchivesItsWorkersButUnarchiveLeavesThemPutAway() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let supervisor = try await store.createSession(in: project, title: "boss", prompt: "go")
        let worker = try await store.createSession(
            in: project, title: "minion", prompt: "go", spawnedBy: supervisor)
        await waitFor { store.summaries.first { $0.id == worker }?.status == .awaitingInput }

        await store.setSessionArchived(supervisor, true)
        #expect(store.summaries.first { $0.id == worker }?.archived == true)
        // Still listed by the parent's Workers panel (it doesn't filter archived).
        #expect(store.workerSummaries(for: supervisor).map(\.id) == [worker])

        // Unarchiving the supervisor deliberately leaves the finished worker put away.
        await store.setSessionArchived(supervisor, false)
        #expect(store.summaries.first { $0.id == supervisor }?.archived == false)
        #expect(store.summaries.first { $0.id == worker }?.archived == true)
    }

    @Test func orchestraWorkerLandsOnDoneUntilSupervisorArchivesIt() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let supervisor = try await store.createSession(in: project, title: "boss", prompt: "go")
        await waitFor { store.summaries.first { $0.id == supervisor }?.status == .awaitingInput }
        let parent = try #require(await store.liveSnapshot(supervisor)).session

        // The spawn is non-blocking: it returns a worker_id right away while the worker runs.
        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "scan", prompt: "check it"),
            parent: parent, project: project)

        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        let workerSummary = try #require(store.summaries.first { $0.id == workerID })
        #expect(workerSummary.spawnedBySessionID == supervisor)

        // A successful autonomous worker turn is Done without relying on the interactive-chat
        // classifier, and remains visible/unarchived so the supervisor can re-bind it if useful.
        await waitFor {
            store.summaries.first { $0.id == workerID }?.disposition == .completed
        }
        #expect(store.summaries.first { $0.id == workerID }?.isCompleted == true)
        #expect(store.summaries.first { $0.id == workerID }?.archived == false)
        store.autoArchiveIdleInterval = 0
        await store.sweepAutoArchive()
        #expect(store.summaries.first { $0.id == workerID }?.archived == false)

        // Retirement is explicit and ownership-checked.
        let stranger = try await store.createSession(in: project, title: "stranger", prompt: "")
        #expect(
            await store.archiveOrchestraSubsession(supervisor: stranger, worker: workerID)
                == .denied(message: "Worker \(workerID.rawValue) was not spawned by this supervisor."))
        #expect(
            await store.archiveOrchestraSubsession(supervisor: supervisor, worker: workerID)
                == .archived(workerID: workerID))
        #expect(store.summaries.first { $0.id == workerID }?.archived == true)
    }

    @Test func nestedWorkersRollUpUnderTheRootSupervisor() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))

        // Root → worker A → worker B: B is spawned by a session that is itself a worker, so the
        // whole tree must roll up under the root, not stop at A.
        let root = try await store.createSession(in: project, title: "boss", prompt: "go")
        let workerA = try await store.createSession(
            in: project, title: "minion-a", prompt: "go", spawnedBy: root)
        await waitFor { store.summaries.first { $0.id == workerA }?.status == .awaitingInput }
        let workerB = try await store.createSession(
            in: project, title: "minion-b", prompt: "go", spawnedBy: workerA)
        await waitFor { store.summaries.first { $0.id == workerB }?.status == .awaitingInput }

        // Tag: the direct spawner is preserved, and the root is propagated down the chain.
        let a = try #require(store.summaries.first { $0.id == workerA })
        let b = try #require(store.summaries.first { $0.id == workerB })
        #expect(a.spawnedBySessionID == root)
        #expect(a.rootSpawnedBySessionID == root)  // a direct worker's root is its supervisor
        #expect(b.spawnedBySessionID == workerA)    // direct spawner unchanged
        #expect(b.rootSpawnedBySessionID == root)   // …but it still rolls up under the root

        // List: the root's Workers panel shows the entire tree; an intermediate worker shows
        // only its own direct children.
        // (Set-compared: under the fixed test clock A and B share a `createdAt`, so their sort
        // order isn't meaningful — only membership is.)
        #expect(Set(store.workerSummaries(for: root).map(\.id)) == [workerA, workerB])
        #expect(store.workerSummaries(for: workerA).map(\.id) == [workerB])

        // Cascade still reaps the whole tree when the root goes away (recurses via the direct tag).
        await store.deleteSession(root)
        #expect(!store.summaries.contains { $0.id == root })
        #expect(!store.summaries.contains { $0.id == workerA })
        #expect(!store.summaries.contains { $0.id == workerB })
    }

    @Test func loadSessionsSweepsWorkersOrphanedByAMissingSupervisor() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let worktrees = GitWorktreeManager(now: now)
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        // First launch: two supervisors, one worker each. Supervisor one's DB row is then
        // deleted OUT FROM UNDER its worker (straight through the metadata store, the way a
        // pre-cascade delete or a bypassing path left orphans behind).
        let orphaned: SessionID
        let kept: SessionID
        let liveSupervisor: SessionID
        do {
            let db = try GRDBMetadataStore(path: dbPath)
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: now, backendFactory: makeBackend)
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            let deadSupervisor = try await store.createSession(
                in: project, title: "boss-one", prompt: "go")
            liveSupervisor = try await store.createSession(
                in: project, title: "boss-two", prompt: "go")
            orphaned = try await store.createSession(
                in: project, title: "orphan", prompt: "go", spawnedBy: deadSupervisor)
            kept = try await store.createSession(
                in: project, title: "kept", prompt: "go", spawnedBy: liveSupervisor)
            await waitFor {
                [deadSupervisor, liveSupervisor, orphaned, kept].allSatisfy { id in
                    store.summaries.first { $0.id == id }?.status == .awaitingInput
                }
            }
            try await db.deleteSession(id: deadSupervisor)
        }

        let orphanWorktree = (repo.root as NSString)
            .appendingPathComponent(".nucleic/worktrees/orphan")
        let keptWorktree = (repo.root as NSString)
            .appendingPathComponent(".nucleic/worktrees/kept")
        #expect(FileManager.default.fileExists(atPath: orphanWorktree))

        // Second launch over the same DB: the sweep deletes the unreachable worker — row,
        // summary, and worktree — while the live supervisor's worker is untouched.
        let db2 = try GRDBMetadataStore(path: dbPath)
        let store2 = AppStore(
            database: db2, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: now, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()

        #expect(!store2.summaries.contains { $0.id == orphaned })
        #expect(store2.summaries.contains { $0.id == kept })
        #expect(store2.summaries.contains { $0.id == liveSupervisor })
        let rows = try await db2.loadAllSessions()
        #expect(!rows.contains { $0.id == orphaned })
        #expect(rows.contains { $0.id == kept })
        #expect(!FileManager.default.fileExists(atPath: orphanWorktree))
        #expect(FileManager.default.fileExists(atPath: keptWorktree))
    }

    /// Builds a store whose scripted agent emits one finished tool call per `(id, name,
    /// input)`, all in a row, so they coalesce into a single group.
    private func storeEmitting(
        _ calls: [(id: String, name: String, input: JSONValue)],
        repo: GitTestRepo
    ) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // Default intelligence is HeuristicIntelligence — deterministic merged lines.
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                for spec in calls {
                    let call = ToolCall(toolCallID: spec.id, name: spec.name, input: spec.input)
                    e.emit(.toolCallStarted(call))
                    e.emit(.toolCallCompleted(call))
                    e.emit(.toolResult(ToolResult(toolCallID: spec.id, content: "ok", isError: false)))
                }
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    private func openSettled(_ store: AppStore, repo: GitTestRepo, title: String) async throws {
        let project = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: store.project(project.id)!, title: title, prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()
    }

    @Test func consecutiveReadsCoalesceButAreNeverAISummarized() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = storeEmitting([
            ("t1", "Read", ["file_path": .string("A.swift")]),
            ("t2", "Read", ["file_path": .string("B.swift")]),
            ("t3", "Read", ["file_path": .string("C.swift")]),
        ], repo: repo)
        try await openSettled(store, repo: repo, title: "reads")

        // The three reads coalesce into one group, but Read is never AI-summarized, so no
        // summary is cached — the block renders the deterministic heuristic merge directly.
        let group = try #require(TranscriptProjection.toolGroups(store.openTranscript).first)
        #expect(group.calls.count == 3)
        #expect(store.bashBlockLine("t1") == nil)  // not a Bash block
        let familySignature = TranscriptProjection.toolGroupSignature(group.calls)
        #expect(store.toolFamilyLines(familySignature) == nil)  // Read is never AI-summarized
        #expect(HeuristicSummary.toolGroupLines(group.calls) == ["Read A.swift, B.swift, C.swift"])
    }

    @Test func consecutiveBashCallsGetACachedMergedSummary() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = storeEmitting([
            ("t1", "Bash", ["command": .string("swift build")]),
            ("t2", "Bash", ["command": .string("swift test")]),
        ], repo: repo)
        try await openSettled(store, repo: repo, title: "builds")

        // A Bash run IS AI-eligible: each command is gisted (map) and the block's gist list
        // is merged into one live line (reduce), keyed by the block's stable id (the first
        // call's). HeuristicIntelligence backs it here, producing the deterministic line.
        let group = try #require(TranscriptProjection.toolGroups(store.openTranscript).first)
        #expect(group.calls.count == 2)
        let line = try #require(store.bashBlockLine("t1"))
        #expect(line == "Ran swift build, swift test")
    }

    @Test func loneBashCallGetsACachedSummaryJustLikeAGroup() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        // A single Bash call doesn't coalesce into a group (it stays a lone `.tool`), but it
        // is summarized exactly as a one-call group would be — keyed by its own id — so the
        // standalone row shows the model line, not a raw "Bash <command>".
        let store = storeEmitting([
            ("t1", "Bash", ["command": .string("swift build")]),
        ], repo: repo)
        try await openSettled(store, repo: repo, title: "build")

        // It is NOT a group (no run of ≥2)…
        #expect(TranscriptProjection.toolGroups(store.openTranscript).isEmpty)
        // …yet it IS a summarizable unit, and gets a cached line keyed by its id.
        #expect(TranscriptProjection.summarizableUnits(store.openTranscript).count == 1)
        #expect(store.bashBlockLine("t1") == "Ran swift build")
    }

    @Test func bashBlockLineIsTheReduceOverPerCommandGists() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = storeEmitting([
            ("t1", "Bash", ["command": .string("swift build")]),
            ("t2", "Bash", ["command": .string("swift test")]),
        ], repo: repo)
        store.intelligence = MapReduceIntelligence()
        try await openSettled(store, repo: repo, title: "builds")

        // The block's line is the reduce over the per-command gists (map), in order — proving
        // the additive list-of-summaries is what gets merged, not the raw commands.
        #expect(store.bashBlockLine("t1") == "MERGED[gist(swift build) | gist(swift test)]")
    }

    @Test func bashBlockLineGrowsAdditivelyAsCommandsLand() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = storeEmitting([
            ("t1", "Bash", ["command": .string("git add -A")]),
            ("t2", "Bash", ["command": .string("git commit -m x")]),
            ("t3", "Bash", ["command": .string("git push")]),
        ], repo: repo)
        store.intelligence = MapReduceIntelligence()
        try await openSettled(store, repo: repo, title: "ship")

        // Every command that landed is folded into the one block line, in run order.
        #expect(store.bashBlockLine("t1")
            == "MERGED[gist(git add -A) | gist(git commit -m x) | gist(git push)]")
    }

    @Test func runningBashCommandIsNotGistedUntilItsCommandTextArrives() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let intel = RecordingBashIntelligence()
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                // Faithful to the real Claude stream (ClaudeStreamDecoder): a tool_use block
                // is announced with EMPTY input, the command streams in via input deltas the
                // projection ignores, and the authoritative full input lands on completion.
                let started = ToolCall(toolCallID: "t1", name: "Bash", input: .object([:]))
                let completed = ToolCall(
                    toolCallID: "t1", name: "Bash", input: ["command": .string("swift build")])
                e.emit(.toolCallStarted(started))
                // Let a display refresh (and its tool-summary pass) fire on the empty-input
                // running command before its real text arrives.
                try? await Task.sleep(for: .milliseconds(250))
                e.emit(.toolCallCompleted(completed))
                e.emit(.toolResult(ToolResult(toolCallID: "t1", content: "ok", isError: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        store.intelligence = intel
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: store.project(project.id)!, title: "build", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()
        await waitFor { store.bashBlockLine("t1") == "MERGED[gist(swift build)]" }

        // The block settles on the real command's gist…
        #expect(store.bashBlockLine("t1") == "MERGED[gist(swift build)]")
        // …and the engine must never have gisted the empty running command: doing so is
        // wasted model work whose result is immediately GC'd when the signature flips from
        // the empty input to the real one, and it flashes a summary of a `""` command.
        #expect(!intel.gistedCommands.get().contains(""))
        #expect(intel.gistedCommands.get() == ["swift build"])
    }

    @Test func openingAChatFromAPriorRunSkipsAISummaryOfItsHistory() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                for (id, cmd) in [("t1", "swift build"), ("t2", "swift test")] {
                    let call = ToolCall(toolCallID: id, name: "Bash", input: ["command": .string(cmd)])
                    e.emit(.toolCallStarted(call))
                    e.emit(.toolCallCompleted(call))
                    e.emit(.toolResult(ToolResult(toolCallID: id, content: "ok", isError: false)))
                }
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        // First launch: a chat created + run this session has only live activity, so its
        // Bash group IS summarized.
        let sessionID: SessionID
        do {
            let db = try GRDBMetadataStore(path: dbPath)
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
            sessionID = try await store.createSession(in: project, title: "builds", prompt: "go")
            store.openSessionID = sessionID
            await store.awaitOpenSessionSettled()
            _ = try #require(TranscriptProjection.toolGroups(store.openTranscript).first)
            #expect(store.bashBlockLine("t1") != nil)  // live activity → summarized
        }

        // Second launch: a fresh store over the same DB + transcripts. The chat is now
        // pre-existing history, so opening it must NOT AI-summarize its tool groups.
        let db2 = try GRDBMetadataStore(path: dbPath)
        let store2 = AppStore(
            database: db2, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        // A distinguishable AI backend: had history been AI-summarized, the line would be
        // "MERGED[…]" rather than the deterministic heuristic.
        store2.intelligence = MapReduceIntelligence()
        await store2.loadProjects()
        await store2.loadSessions()
        store2.openSessionID = sessionID
        await waitFor { !store2.openTranscript.isEmpty }
        let group = try #require(TranscriptProjection.toolGroups(store2.openTranscript).first)
        #expect(group.calls.count == 2)
        // History fires no AI work: the line comes back from the persisted cache (the first
        // launch's heuristic-backed line), not from `MapReduceIntelligence` — which would have
        // written "MERGED[…]" had the reopen re-summarized.
        await waitFor { store2.bashBlockLine("t1") != nil }
        #expect(store2.bashBlockLine("t1") == "Ran swift build, swift test")
    }

    @Test func bashSummariesPersistAcrossLaunches() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                for (id, cmd) in [("t1", "swift build"), ("t2", "swift test")] {
                    let call = ToolCall(toolCallID: id, name: "Bash", input: ["command": .string(cmd)])
                    e.emit(.toolCallStarted(call))
                    e.emit(.toolCallCompleted(call))
                    e.emit(.toolResult(ToolResult(toolCallID: id, content: "ok", isError: false)))
                }
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        // First launch: the block is summarized live, producing a distinctive AI line.
        let sessionID: SessionID
        do {
            let db = try GRDBMetadataStore(path: dbPath)
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
            store.intelligence = MapReduceIntelligence()
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
            sessionID = try await store.createSession(in: project, title: "builds", prompt: "go")
            store.openSessionID = sessionID
            await store.awaitOpenSessionSettled()
            #expect(store.bashBlockLine("t1") == "MERGED[gist(swift build) | gist(swift test)]")

            // Reopening within the same run also reuses the cache rather than re-summarizing:
            // this chat was created this run, so it has no "history" baseline to skip on — the
            // persisted lines are the only thing standing between a reopen and a fresh
            // map→reduce over the whole transcript.
            store.openSessionID = nil
            store.openSessionID = sessionID
            await store.awaitOpenSessionSettled()
            #expect(store.bashBlockLine("t1") == "MERGED[gist(swift build) | gist(swift test)]")
        }

        // Second launch: a fresh store over the same DB + transcripts, with an intelligence
        // that would produce a *different* line if anything re-summarized. The cached line
        // comes back verbatim, and no model call is made.
        let db2 = try GRDBMetadataStore(path: dbPath)
        let store2 = AppStore(
            database: db2, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        let intel = RecordingBashIntelligence()
        store2.intelligence = intel
        await store2.loadProjects()
        await store2.loadSessions()
        store2.openSessionID = sessionID
        await waitFor { store2.bashBlockLine("t1") != nil }
        #expect(store2.bashBlockLine("t1") == "MERGED[gist(swift build) | gist(swift test)]")
        #expect(intel.gistedCommands.get().isEmpty)
    }

    @Test func todoDispatchSpawnsAndOpensSession() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // Capture an unassigned idea.
        let todo = try #require(await store.addTodo("make a file"))
        #expect(store.openTodos.count == 1)
        #expect(todo.projectID == nil)

        // Dispatch it into the project.
        let sessionID = try #require(await store.dispatchTodo(todo.id, in: project))
        #expect(store.openSessionID == sessionID)

        // The idea leaves the open list, now tagged + linked to the run.
        #expect(store.openTodos.isEmpty)
        let dispatched = try #require(store.todos.first { $0.id == todo.id })
        #expect(dispatched.status == .dispatched)
        #expect(dispatched.projectID == project.id)
        #expect(dispatched.dispatchedSessionID == sessionID)

        // The agent actually ran for the dispatched session.
        await waitFor { store.summaries.first { $0.id == sessionID }?.status == .awaitingInput }
        #expect(store.summaries.contains { $0.id == sessionID })

        // Persisted across a reload.
        await store.loadTodos()
        #expect(store.todos.first { $0.id == todo.id }?.status == .dispatched)
    }

    @Test func todoEditDeleteAndComplete() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let a = try #require(await store.addTodo("first"))
        let b = try #require(await store.addTodo("second"))
        #expect(store.openTodos.count == 2)

        // Blank text is ignored.
        #expect(await store.addTodo("   ") == nil)
        #expect(store.openTodos.count == 2)

        await store.updateTodo(a.id, text: "edited", projectID: project.id)
        #expect(store.todos.first { $0.id == a.id }?.text == "edited")
        #expect(store.todos.first { $0.id == a.id }?.projectID == project.id)

        await store.setTodoStatus(b.id, .done)
        #expect(store.openTodos.map(\.id) == [a.id])  // done drops from the open list

        await store.deleteTodo(a.id)
        #expect(store.todos.contains { $0.id == a.id } == false)
    }

    @Test func longTodoGetsItemSummaryShortDoesNot() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let long = try #require(await store.addTodo(
            "refactor the authentication module so it issues short-lived tokens and refreshes them automatically before they expire"))
        let short = try #require(await store.addTodo("fix typo"))

        // Per-item summaries are generated asynchronously (heuristic, no model here).
        await waitFor {
            store.todos.first { $0.id == long.id }?.summary != nil
                && store.todos.first { $0.id == short.id }?.summary != nil
        }
        let longTodo = try #require(store.todos.first { $0.id == long.id })
        let shortTodo = try #require(store.todos.first { $0.id == short.id })
        #expect(longTodo.summary?.isEmpty == false)      // long → a distinct summary
        #expect(longTodo.summary != longTodo.text)
        #expect(shortTodo.summary == "")                 // short → no distinct summary

        // Persisted: a reload keeps the generated summary (no re-summarize needed).
        await store.loadTodos()
        #expect(store.todos.first { $0.id == long.id }?.summary?.isEmpty == false)
        #expect(store.todos.first { $0.id == short.id }?.summary == "")
    }

    @Test func openTodosSortedOldestFirst() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString).appendingPathComponent("t")),
            now: { let date = clock.get(); clock.set(date.addingTimeInterval(1)); return date }
        ) { _ in ScriptedBackend { _, _ in } }

        let first = try #require(await store.addTodo("first in"))
        let second = try #require(await store.addTodo("second in"))
        let third = try #require(await store.addTodo("third in"))
        // First-in at the top.
        #expect(store.openTodos.map(\.id) == [first.id, second.id, third.id])

        // Grouping preserves oldest-first within a group.
        let project = await store.addProject(name: "p", rootPath: repo.root, defaultBranch: "main")!
        await store.updateTodo(third.id, projectID: project.id)
        await store.updateTodo(first.id, projectID: project.id)
        #expect(store.todoGroups.first?.todos.map(\.id) == [first.id, third.id])
    }

    @Test func triageRanksEachProjectIndependently() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let alpha = try #require(await store.addProject(
            name: "alpha", rootPath: repo.root, defaultBranch: "main"))

        // Two buckets: a project, and the unassigned group. Each gets a clearly-urgent and a
        // clearly-calm idea.
        let urgentA = try #require(await store.addTodo(
            "production outage: users hit a crash, data loss", projectID: alpha.id))
        let calmA = try #require(await store.addTodo("rename a variable", projectID: alpha.id))
        let urgentU = try #require(await store.addTodo(
            "production outage: users hit a crash, data loss"))  // unassigned
        let calmU = try #require(await store.addTodo("rename a variable"))  // unassigned

        // Each bucket is triaged on its own, so each has its OWN rank-0 top idea — proof the
        // passes are per-project, not one global ranking (which would assign four unique
        // ranks 0…3 with a single rank-0 across the whole backlog).
        await waitFor {
            !store.triaging
                && store.triageItem(for: urgentA.id)?.rank == 0
                && store.triageItem(for: urgentU.id)?.rank == 0
        }
        #expect(store.triageItem(for: calmA.id)?.rank == 1)
        #expect(store.triageItem(for: calmU.id)?.rank == 1)
        #expect(store.triageLevel(for: urgentA.id) == .critical)
        #expect(store.triageLevel(for: urgentU.id) == .critical)
    }

    @Test func groupGistIsNotReEnqueuedWhileInFlight() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let gist = GatedGistIntelligence()
        store.intelligence = gist
        let alpha = try #require(await store.addProject(
            name: "alpha", rootPath: repo.root, defaultBranch: "main"))

        // Add an idea to project alpha: its group-gist pass starts and blocks in flight (the
        // gate is never opened until the end), so its summary hasn't landed yet.
        _ = try #require(await store.addTodo("refactor the auth module to use tokens", projectID: alpha.id))
        await waitFor { gist.startCount(alpha.id.rawValue) == 1 }

        // Add an idea to a DIFFERENT group (unassigned). This re-runs regenerateTodoSummaries
        // while alpha's gist is still in flight. alpha's ideas are unchanged, so it must NOT
        // enqueue a second identical pass; the unassigned group legitimately starts its own.
        _ = try #require(await store.addTodo("an unfiled stray idea"))
        await waitFor { gist.startCount("") == 1 }
        // Let any (buggy) duplicate alpha pass start before asserting it didn't.
        try? await Task.sleep(for: .milliseconds(50))

        // The fix: alpha's gist ran exactly once despite the second regeneration. Before the
        // fix, the in-flight window re-enqueued an identical pass and this was 2 — wasted
        // on-device model work and the duplicate history entries the user saw.
        #expect(gist.startCount(alpha.id.rawValue) == 1)

        await gist.release()  // let the in-flight passes finish so nothing dangles
    }

    @Test func groupGistIgnoresPureTriageReorder() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        // Distinct, increasing timestamps so capture order is deterministic ([a, b]) and the
        // triage reorder ([b, a]) is a real flip — not a sort tie on equal `createdAt`.
        let tick = LockedBox(0)
        let store = makeStore(repo: repo) {
            let v = tick.get(); tick.set(v + 1)
            return Date(timeIntervalSince1970: 1_700_000_000 + Double(v))
        }
        let intel = ReorderingGistIntelligence()
        store.intelligence = intel
        store.enableTriageSort()  // display order follows triage rank, so a reorder bites

        let alpha = try #require(await store.addProject(
            name: "alpha", rootPath: repo.root, defaultBranch: "main"))

        // Two ideas in alpha. Each add re-gists the (genuinely changed) set, so alpha's gist
        // runs exactly twice — that's the baseline the reorder must not push past.
        let a = try #require(await store.addTodo("refactor the auth module", projectID: alpha.id))
        let b = try #require(await store.addTodo("rename the session token", projectID: alpha.id))
        await waitFor { intel.startCount(alpha.id.rawValue) == 2 }

        // Let triage flip alpha's display order to [b, a] (last-captured ranked top).
        await waitFor {
            store.triageItem(for: b.id)?.rank == 0 && store.triageItem(for: a.id)?.rank == 1
        }

        // Touch a DIFFERENT group (unassigned). This regenerates every group's gist — alpha's
        // ideas are UNCHANGED, only reordered, so it must NOT re-gist.
        _ = try #require(await store.addTodo("an unfiled stray idea"))
        await waitFor { intel.startCount("") == 1 }
        try? await Task.sleep(for: .milliseconds(50))  // let any (buggy) reorder re-gist start

        // The fix: the de-dup fingerprint is order-independent, so the reorder didn't re-fire
        // alpha's gist. Before the fix, hashing the reordered texts made this 3 — wasted
        // on-device model work on an idea set that never changed.
        #expect(intel.startCount(alpha.id.rawValue) == 2)
    }

    @Test func triageReordersOpenTodosByImpactAndTogglesBack() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString).appendingPathComponent("t")),
            now: { let date = clock.get(); clock.set(date.addingTimeInterval(1)); return date }
        ) { _ in ScriptedBackend { _, _ in } }

        let calm = try #require(await store.addTodo("rename a variable"))
        let urgent = try #require(await store.addTodo("production outage: users hit a crash, data loss"))
        let impactful = try #require(await store.addTodo("refactor the billing architecture for scale"))

        // FIFO and unsorted until the user flips on impact order.
        #expect(store.openTodos.map(\.id) == [calm.id, urgent.id, impactful.id])
        #expect(store.triageSortEnabled == false)

        // Triage runs in the background on add (default HeuristicIntelligence) and is
        // stored on each idea — no pass on the button click. Wait for the final pass
        // (over all three) to settle before asserting the steady-state ranking.
        await waitFor { !store.triaging && store.triageLevel(for: calm.id) == .low }

        // Flipping on impact order just re-sorts using the stored verdicts.
        store.enableTriageSort()
        #expect(store.triageSortEnabled)
        // Critical/urgent floats to the top; the calm rename sinks to the bottom.
        #expect(store.openTodos.first?.id == urgent.id)
        #expect(store.openTodos.last?.id == calm.id)
        #expect(store.triageLevel(for: urgent.id) == .critical)
        #expect(store.triageLevel(for: calm.id) == .low)

        // Toggling triage off restores FIFO (verdicts are kept around).
        store.clearTriageSort()
        #expect(store.openTodos.map(\.id) == [calm.id, urgent.id, impactful.id])
        #expect(store.triageLevel(for: urgent.id) == .critical)

        // The stored verdicts survive a reload.
        await store.loadTodos()
        #expect(store.triageLevel(for: urgent.id) == .critical)
        #expect(store.triageLevel(for: calm.id) == .low)
    }

    @Test func editingTodoTextRegeneratesSummary() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let todo = try #require(await store.addTodo(
            "draft a long detailed plan for migrating the database to the new schema safely"))
        await waitFor { store.todo(todo.id)?.summary?.isEmpty == false }
        let original = try #require(store.todo(todo.id)?.summary)

        // Editing the text updates it and regenerates the summary from the new text.
        await store.updateTodo(todo.id, text:
            "investigate and fix the flaky integration tests that fail intermittently on CI")
        #expect(store.todo(todo.id)?.text.contains("flaky") == true)
        await waitFor { store.todo(todo.id)?.summary?.isEmpty == false }
        #expect(store.todo(todo.id)?.summary != original)
    }

    @Test func quickTodoSeedsCurrentProjectContext() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "alpha", rootPath: repo.root, defaultBranch: "main")!

        // On the home dashboard there is no context — a plain global capture.
        store.presentQuickTodo()
        #expect(store.quickTodoPresented)
        #expect(store.quickTodoProjectID == nil)

        // Inside a session, Cmd-T pre-tags that session's project.
        let sessionID = try await store.createSession(in: project, title: "work", prompt: "go")
        store.openSessionID = sessionID
        await waitFor { store.openSession?.projectID == project.id }
        store.presentQuickTodo()
        #expect(store.quickTodoProjectID == project.id)

        // On the project overview page, the same project is seeded.
        store.openProject(project.id)
        store.presentQuickTodo()
        #expect(store.quickTodoProjectID == project.id)

        // An explicit unfiled capture still wins.
        store.presentQuickTodo(projectID: nil)
        #expect(store.quickTodoProjectID == nil)
    }

    @Test func moveTodoReassignsProject() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "alpha", rootPath: repo.root, defaultBranch: "main")!

        let todo = try #require(await store.addTodo("misfiled idea"))  // unassigned
        #expect(store.todoGroups.first?.projectID == nil)

        // Unassigned → project.
        await store.moveTodo(todo.id, toProject: project.id)
        #expect(store.todos.first { $0.id == todo.id }?.projectID == project.id)
        #expect(store.todoGroups.count == 1)
        #expect(store.todoGroups.first?.projectID == project.id)

        // Project → unassigned (unfiled).
        await store.moveTodo(todo.id, toProject: nil)
        #expect(store.todos.first { $0.id == todo.id }?.projectID == nil)
        #expect(store.todoGroups.first?.projectID == nil)

        // Persisted across a reload.
        await store.loadTodos()
        #expect(store.todos.first { $0.id == todo.id }?.projectID == nil)
    }

    @Test func todosGroupByProjectWithSummaries() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "alpha", rootPath: repo.root, defaultBranch: "main")!

        await store.addTodo("refactor the auth module to use tokens", projectID: project.id)
        await store.addTodo("add a dark mode toggle to settings", projectID: project.id)
        await store.addTodo("an unfiled stray idea")  // unassigned

        let groups = store.todoGroups
        #expect(groups.count == 2)
        // Project group first, unassigned bucket last.
        #expect(groups.first?.projectID == project.id)
        #expect(groups.first?.projectName == "alpha")
        #expect(groups.first?.todos.count == 2)
        #expect(groups.last?.projectID == nil)
        #expect(groups.last?.projectName == "Unassigned")
        #expect(groups.last?.todos.count == 1)

        // Summaries land asynchronously (heuristic gist when no model is configured).
        await waitFor { store.todoGroups.allSatisfy { !$0.summary.isEmpty } }
        #expect(store.todoGroups.first?.summary.contains("2 ideas") == true)
        // A single-idea group shows the idea itself, not an "N ideas:" rollup.
        #expect(store.todoGroups.last?.summary.contains("ideas:") == false)
    }

    @Test func deletingProjectUnassignsItsTodos() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "alpha", rootPath: repo.root, defaultBranch: "main")!
        let todo = try #require(await store.addTodo("keep this idea", projectID: project.id))
        #expect(store.todoGroups.first?.projectID == project.id)

        await store.deleteProject(project.id)

        // The idea survives the project's deletion, now unassigned.
        #expect(store.todos.first { $0.id == todo.id }?.projectID == nil)
        #expect(store.todoGroups.count == 1)
        #expect(store.todoGroups.first?.projectID == nil)
        #expect(store.todoGroups.first?.projectName == "Unassigned")
    }

    @Test func integrateOpenSessionLandsToMain() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let sessionID = try await store.createSession(in: project, title: "ship it", prompt: "go")
        store.openSessionID = sessionID
        await waitFor { store.summaries.first?.status == .awaitingInput }

        let result = await store.integrateOpenSession(strategy: .squash)
        guard case .clean = result else {
            Issue.record("expected clean integration, got \(String(describing: result))")
            return
        }
        #expect(repo.read("made.txt") == "by agent\n")
    }

    @Test func waitForAccessGrantsOnceConflictingWorkMerges() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)  // detect landed/lifecycle promptly
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // `doer` writes made.txt and acquires its lock; `asker` wants the same file.
        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == doer }?.status == .awaitingInput
                && store.summaries.first { $0.id == asker }?.status == .awaitingInput
        }
        #expect(await store.arbitrate(sessionID: doer, task: "edit made", files: ["made.txt"]).resolution == .proceed)

        // The asker's lock request auto-queues: made.txt is held by the doer.
        let arbitration = Task { await store.arbitrate(sessionID: asker, task: "edit made", files: ["made.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }
        #expect(store.sessionsWaitingForAccess.contains(asker))

        // The doer merges into its parent, releasing its lock; the waiter is then granted.
        store.openSessionID = doer
        guard case .clean = await store.integrateOpenSession(strategy: .squash) else {
            Issue.record("expected the doer to integrate cleanly")
            return
        }

        // Bounded: a regression that stops the release from granting must FAIL this test, not
        // hang the whole suite — the waiter itself has no timeout by design (LOCKING §4.2).
        let granted = await withTimeout { await arbitration.value }
        #expect(granted?.resolution == .proceed)
        await waitFor { store.sessionsWaitingForAccess.isEmpty }
        #expect(store.sessionsWaitingForAccess.isEmpty)
    }

    @Test func forceReleaseGrantsWaiterWithoutMerging() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // `doer` writes made.txt and acquires its lock; `asker` wants the same file.
        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == doer }?.status == .awaitingInput
                && store.summaries.first { $0.id == asker }?.status == .awaitingInput
        }
        #expect(await store.arbitrate(sessionID: doer, task: "edit made", files: ["made.txt"]).resolution == .proceed)

        // The asker's lock request auto-queues behind the held lock.
        let arbitration = Task { await store.arbitrate(sessionID: asker, task: "edit made", files: ["made.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }

        // The doer's lock persists (no merge). Force-releasing it grants the waiter.
        await store.forceReleaseLocks(doer)

        // Bounded: a regression that stops the release from granting must FAIL this test, not
        // hang the whole suite — the waiter itself has no timeout by design (LOCKING §4.2).
        let granted = await withTimeout { await arbitration.value }
        #expect(granted?.resolution == .proceed)
        await waitFor { store.sessionsWaitingForAccess.isEmpty }
        #expect(store.sessionsWaitingForAccess.isEmpty)
    }

    @Test func lockQueueSnapshotReportsHoldersAndWaiters() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == doer }?.status == .awaitingInput
                && store.summaries.first { $0.id == asker }?.status == .awaitingInput
        }
        // Real content in the doer's worktree, so the turn-end sweep sees genuine work and keeps
        // the lock instead of releasing it as untouched.
        let doerWorktree = try #require(
            await store.sessions(for: project.id).first { $0.id == doer }?.worktreePath)
        try "work in progress\n".write(
            toFile: (doerWorktree as NSString).appendingPathComponent("made.txt"),
            atomically: true, encoding: .utf8)

        // The doer acquires made.txt; the snapshot shows it as the holder, no waiters yet.
        #expect(await store.arbitrate(sessionID: doer, task: "edit made", files: ["made.txt"]).resolution == .proceed)
        let held = await store.lockQueueSnapshot()
        let madeHeld = held.files.first { $0.path == "made.txt" }
        #expect(madeHeld?.holders.contains { $0.sessionID == doer } == true)
        #expect(madeHeld?.waiters.isEmpty == true)
        #expect(held.waiters.isEmpty)

        // The asker auto-queues behind the held lock.
        let arbitration = Task { await store.arbitrate(sessionID: asker, task: "edit made", files: ["made.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }

        // The waiter row appears a beat after the pre-flight flag; poll on the wall clock.
        var queued = await store.lockQueueSnapshot()
        let queuedDeadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !queued.waiters.contains(where: { $0.sessionID == asker }),
              ContinuousClock.now < queuedDeadline {
            try? await Task.sleep(for: .milliseconds(10))
            queued = await store.lockQueueSnapshot()
        }

        // Now the snapshot shows the doer holding made.txt and the asker waiting on it.
        let madeQueued = try #require(queued.files.first { $0.path == "made.txt" })
        #expect(madeQueued.holders.contains { $0.sessionID == doer })
        #expect(madeQueued.waiters.contains { $0.sessionID == asker })
        let waiter = try #require(queued.waiters.first { $0.sessionID == asker })
        #expect(waiter.wantedFiles.contains("made.txt"))
        #expect(waiter.blockedBy.contains { $0.sessionID == doer })

        // Clean up the blocked arbitration so the task doesn't outlive the test.
        await store.forceReleaseLocks(doer)
        // Bounded: see the grant sites — a stuck waiter must not hang the suite.
        _ = await withTimeout { await arbitration.value }
    }

    /// A session can have concurrent edit gates: a broad request may park behind one file while a
    /// narrower request acquires another file from that batch. The control-panel projection must
    /// not render the newly held file as also waited-for by its own holder.
    @Test func lockQueueSnapshotExcludesPathsTheWaiterNowHolds() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let blocker = try await store.createSession(in: project, title: "blocker", prompt: "go")
        let worker = try await store.createSession(in: project, title: "worker", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == blocker }?.status == .awaitingInput
                && store.summaries.first { $0.id == worker }?.status == .awaitingInput
        }
        // Both chats' turns have just ended, and every turn end fires a *detached* lock sweep
        // (`classifyDisposition` → `releaseCompletedSessionLocks`) that reaps held paths the agent
        // never actually wrote. It is not ordered against the status flip this test waits on, so it
        // can land in the middle of the assertions below — freeing `blocked.txt`, granting the
        // parked batch its full delta, and erasing the very waiter row this test is about. Give
        // both held paths real unmerged content, which is what a lock that outlives a turn always
        // has in practice: the sweep then classifies nothing as landed and keeps every lock
        // (`HeldPathDisposition`), whenever it happens to run.
        for (session, file) in [(blocker, "blocked.txt"), (worker, "free.txt")] {
            let worktree = try #require(
                await store.sessions(for: project.id).first { $0.id == session }?.worktreePath)
            try "work in progress\n".write(
                to: URL(fileURLWithPath: worktree).appendingPathComponent(file),
                atomically: true, encoding: .utf8)
        }

        #expect(
            await store.arbitrate(sessionID: blocker, task: "block", files: ["blocked.txt"])
                .resolution == .proceed)
        let batch = Task {
            await store.arbitrate(
                sessionID: worker, task: "batch", files: ["blocked.txt", "free.txt"])
        }
        await waitFor { store.sessionsWaitingForAccess.contains(worker) }

        #expect(
            await store.arbitrate(sessionID: worker, task: "free", files: ["free.txt"])
                .resolution == .proceed)
        // `sessionsWaitingForAccess` is set from the host's *pre-flight* `wouldBlock`, before the
        // batch task reaches the suspending `acquire` that actually enqueues it — so the waiter row
        // the snapshot renders appears a beat later. Poll for it rather than assuming that beat has
        // passed.
        var snapshot = await store.lockQueueSnapshot()
        var elapsed = 0
        while !snapshot.waiters.contains(where: { $0.sessionID == worker }), elapsed < 3000 {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
            snapshot = await store.lockQueueSnapshot()
        }
        let free = try #require(snapshot.files.first { $0.path == "free.txt" })
        #expect(free.holders.contains { $0.sessionID == worker })
        #expect(!free.waiters.contains { $0.sessionID == worker })
        let waiting = try #require(snapshot.waiters.first { $0.sessionID == worker })
        #expect(waiting.wantedFiles == ["blocked.txt"])

        await store.forceReleaseLocks(blocker)
        _ = await withTimeout { await batch.value }
    }

    @Test func archivingReleasesLocksAndGrantsWaiter() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)  // the reconcile poll releases archived holders
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == doer }?.status == .awaitingInput
                && store.summaries.first { $0.id == asker }?.status == .awaitingInput
        }
        #expect(await store.arbitrate(sessionID: doer, task: "edit made", files: ["made.txt"]).resolution == .proceed)

        // The asker's lock request auto-queues behind the held lock.
        let arbitration = Task { await store.arbitrate(sessionID: asker, task: "edit made", files: ["made.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }

        // Archiving the doer releases its lock (via the reconcile poll), granting the waiter.
        await store.setSessionArchived(doer, true)

        // Bounded: a regression that stops the release from granting must FAIL this test, not
        // hang the whole suite — the waiter itself has no timeout by design (LOCKING §4.2).
        let granted = await withTimeout { await arbitration.value }
        #expect(granted?.resolution == .proceed)
        await waitFor { store.sessionsWaitingForAccess.isEmpty }
        #expect(store.sessionsWaitingForAccess.isEmpty)
    }

    /// The headline fix: a lock releases when its file lands in the parent by ANY means — not
    /// just a Nucleic-mediated merge. Here the doer's change stops differing from the parent (as
    /// an agent's own `git merge` would), and the reconcile poll detects it and grants the waiter
    /// without Nucleic performing any merge.
    @Test func reconcilePollReleasesWhenWorkLandsOutsideNucleic() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == doer }?.status == .awaitingInput
                && store.summaries.first { $0.id == asker }?.status == .awaitingInput
        }
        #expect(await store.arbitrate(sessionID: doer, task: "edit made", files: ["made.txt"]).resolution == .proceed)

        let arbitration = Task { await store.arbitrate(sessionID: asker, task: "edit made", files: ["made.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }

        // The doer's work actually LANDS in the parent, exactly as the agent's own `git merge`
        // would: commit on its branch, then merge that branch into main. (Deleting the file
        // instead — which this test used to do — merely *discards* the work: the parent never
        // moves, and that is no longer read as a landing. See LOCKING §4.4.)
        store.openSessionID = doer
        await waitFor { store.openSession?.id == doer }
        let worktree = try #require(store.openSession?.worktreePath)
        let branch = try #require(store.openSession?.branch)
        try await repo.run(["add", "-A"], in: worktree)
        try await repo.run(["commit", "-m", "agent work"], in: worktree)
        try await repo.plain(["merge", "--no-edit", "--no-ff", branch])  // into main, in the repo root

        // The reconcile poll detects the file landed and grants the waiter — no mediated merge ran.
        // Bounded so a regression that stops the poll from releasing fails the test rather than
        // hanging the whole suite (the waiter itself has no timeout).
        let outcome = await withTimeout { await arbitration.value }
        #expect(outcome?.resolution == .proceed)
        await waitFor { store.sessionsWaitingForAccess.isEmpty }
        #expect(store.sessionsWaitingForAccess.isEmpty)
    }

    @Test func lockingIsScopedToNucleicControl() async throws {
        // File locking now applies ONLY to Nucleic Control projects (that's the only place we
        // can reliably intercept `git merge` to unlock). A non-control project's arbitration
        // fails open and acquires nothing.
        let repo = try await GitTestRepo()  // NOT controlled
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "plain", rootPath: repo.root, defaultBranch: "main")!
        #expect(!project.isNucleicControlled)

        let s = try await store.createSession(in: project, title: "s", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }
        #expect(await store.arbitrate(sessionID: s, task: "edit made", files: ["made.txt"]).resolution == .noConflict)
        #expect(await store.lockQueueSnapshot().files.isEmpty)
    }

    @Test func observeGitOpReleasesLockOnObservedMerge() async throws {
        // The interceptor's certain `git merge` signal (`observeGitOp`) releases a holder's
        // landed locks immediately, without the background poll. The poll is parked far out, so
        // this isolates the interceptor-driven release.
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .seconds(3600)  // effectively disable the periodic poll
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor {
            store.summaries.first { $0.id == doer }?.status == .awaitingInput
                && store.summaries.first { $0.id == asker }?.status == .awaitingInput
        }
        #expect(await store.arbitrate(sessionID: doer, task: "edit made", files: ["made.txt"]).resolution == .proceed)
        let arbitration = Task { await store.arbitrate(sessionID: asker, task: "edit made", files: ["made.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }

        // doer's work lands in the parent, agent-merge style: commit on its branch, merge into
        // main. (Deleting the file would only *discard* it — the parent never moves, which is no
        // longer a landing, LOCKING §4.4.)
        store.openSessionID = doer
        await waitFor { store.openSession?.id == doer }
        let worktree = try #require(store.openSession?.worktreePath)
        let doerBranch = try #require(store.openSession?.branch)
        try await repo.run(["add", "-A"], in: worktree)
        try await repo.run(["commit", "-m", "agent work"], in: worktree)
        try await repo.plain(["merge", "--no-edit", "--no-ff", doerBranch])  // into main

        // The interceptor reports the agent's merge → the held-but-landed lock releases at once,
        // granting the waiter — the poll never fired.
        await store.observeGitOp(sessionID: doer, argv: ["merge", "made"], exitCode: 0)
        // Bounded: a regression that stops the release from granting must FAIL this test, not
        // hang the whole suite — the waiter itself has no timeout by design (LOCKING §4.2).
        let granted = await withTimeout { await arbitration.value }
        #expect(granted?.resolution == .proceed)
        #expect(store.sessionsWaitingForAccess.isEmpty)
        // `doer` never armed autoship, so an ordinary agent `git merge` must NOT conjure an
        // autoship ship status (which would put it in the Control panel's autoship list as
        // "Shipped"). The recovery write only applies to sessions participating in autoship.
        #expect(store.shipStatuses[doer] == nil)
    }

    @Test func agentMergeDoesNotDoublePostShippedNote() async throws {
        // Once a session's work is shipped (here by the autoship merge queue), a follow-up
        // agent sync-merge observed in-container must NOT re-post a duplicate "merged" note —
        // the queue ship and the interceptor share one dedup latch, cleared only by new edits.
        let repo = try await GitTestRepo(controlled: true)  // autoship + locking need Control
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            let name = session.title.replacingOccurrences(of: " ", with: "-") + ".txt"
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent(name),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: name, kind: .add)))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "Fixed the bug and added a test. All tests pass.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        await store.activateConflictArbitration()  // wires the autoship merge queue
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let landed = try await store.createSession(
            in: project, title: "landed", prompt: "go", useWorktree: true, autoShip: true)
        store.openSessionID = landed
        await store.awaitOpenSessionSettled()
        await waitFor({
            self.autoshipNotes(store.openTranscript).contains { $0.contains("merged into main") }
        }, timeoutMs: 8000)
        let mergedNotes = { self.autoshipNotes(store.openTranscript).filter { $0.contains("merged into") }.count }
        #expect(mergedNotes() == 1)

        // A follow-up agent sync-merge (no new edits) must not add a second shipped note.
        await store.observeGitOp(sessionID: landed, argv: ["merge", "main"], exitCode: 0)
        await store.observeGitOp(sessionID: landed, argv: ["merge", "main"], exitCode: 0)
        #expect(mergedNotes() == 1)
        // The ship status stays `.merged` for this armed session — the agent-merge recovery
        // reflects a landing without clobbering the queue's existing `.merged`.
        guard case .merged = store.shipStatuses[landed] else {
            Issue.record("expected shipStatuses[landed] == .merged, got \(String(describing: store.shipStatuses[landed]))")
            return
        }
    }

    @Test func autoshipRowRevertsToArmedOnNewWorkThenRetiresAfterTTL() async throws {
        // The Control panel's Autoship row is event-driven: it shows the recorded ship status
        // directly. After a ship the row reads "Shipped"; it reverts to "Armed" only when the agent
        // starts genuinely new, not-yet-landed work (an `arbitrate` grant clears the settled
        // status), then returns to "Shipped" when that work lands. Finally, a settled "Shipped" row
        // retires from the section once it has lingered past `autoshipShippedTTL`, so the list can't
        // grow without bound. (This replaces the old poll-derived demotion off hasTurnInFlight/held
        // locks, whose volatile sampling left rows inconsistently stuck between "Armed" and
        // "Shipped" — the reported bug.)
        let repo = try await GitTestRepo(controlled: true)  // autoship + locking need Control
        defer { repo.cleanup() }
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))  // drives the retire TTL
        let worktrees = GitWorktreeManager(now: { clock.get() })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir, now: { clock.get() }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend(multiTurn: { e, _, _ in
                // One shipping turn: write work and let the merge queue ship it → row "Shipped".
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent("made.txt"),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "made.txt", kind: .add)))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "Fixed the bug and added a test. All tests pass.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            })
        }
        store.autoshipShippedTTL = 300  // advance the test clock past this to retire the row
        await store.activateConflictArbitration()  // wires the autoship merge queue
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let landed = try await store.createSession(
            in: project, title: "landed", prompt: "go", useWorktree: true, autoShip: true)
        store.openSessionID = landed
        await store.awaitOpenSessionSettled()

        func row() async -> AutoshipEntry? {
            await store.controlSnapshot().autoship.first { $0.id == landed }
        }
        func isShipped() async -> Bool {
            if case .merged = (await row())?.status { return true } else { return false }
        }
        // "Armed" = the session is still in the section (autoship armed) but with no live status.
        func isArmed() async -> Bool {
            guard let r = await row() else { return false }
            return r.status == nil
        }

        // Turn 1 ships → the row settles on "Shipped".
        await waitForAsync({ await isShipped() }, timeoutMs: 8000)
        #expect(await isShipped())

        // The agent starts genuinely new work: it declares a file via `arbitrate`, which clears the
        // settled ship status. The row reverts to "Armed" (and the new file's lock is held).
        let worktree = try #require(store.openSession?.worktreePath)
        try "more\n".write(
            toFile: (worktree as NSString).appendingPathComponent("made2.txt"),
            atomically: true, encoding: .utf8)
        #expect(await store.arbitrate(
            sessionID: landed, task: "more", files: ["made2.txt"]).resolution == .proceed)
        #expect(await isArmed())
        #expect(!(await store.lockQueueSnapshot().files.isEmpty))  // armed because new work is locked

        // The new work lands (footprint empties, lock releases) → the row returns to "Shipped".
        try FileManager.default.removeItem(
            atPath: (worktree as NSString).appendingPathComponent("made2.txt"))
        await store.observeGitOp(sessionID: landed, argv: ["merge", "main"], exitCode: 0)
        await waitForAsync({ await isShipped() }, timeoutMs: 4000)
        #expect(await isShipped())

        // Past the TTL, the settled "Shipped" row retires from the section so it can't accumulate.
        clock.set(clock.get().addingTimeInterval(store.autoshipShippedTTL + 1))
        #expect(await row() == nil)
    }

    @Test func observeGitOpRecordsInterceptorEventForControlSessions() async throws {
        // Every mutating op the interceptor reports for a Control session lands in the activity
        // feed, newest-first, including non-zero exits (a failed op is itself worth surfacing).
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        await store.observeGitOp(sessionID: s, argv: ["commit", "-m", "Fix the bug"], exitCode: 0)
        #expect(store.gitInterceptorEvents.count == 1)
        let first = try #require(store.gitInterceptorEvents.first)
        #expect(first.kind == "commit")
        #expect(first.sessionID == s)
        #expect(first.sessionTitle == "doer")
        #expect(first.succeeded)

        // A failed op is recorded too, and ends up newest-first ahead of the commit.
        await store.observeGitOp(sessionID: s, argv: ["merge", "feature"], exitCode: 1)
        #expect(store.gitInterceptorEvents.count == 2)
        #expect(store.gitInterceptorEvents.first?.kind == "merge")
        #expect(store.gitInterceptorEvents.first?.succeeded == false)

        // A read-only op the shim wouldn't normally report is not fed even if it arrives.
        await store.observeGitOp(sessionID: s, argv: ["status"], exitCode: 0)
        #expect(store.gitInterceptorEvents.count == 2)
    }

    @Test func observeGitOpIgnoresNonControlSessions() async throws {
        // Locking + the activity feed are Control-only: a non-control session's git ops are
        // dropped entirely (the interceptor isn't even installed in non-control containers).
        let repo = try await GitTestRepo()  // not a Nucleic Control repo
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        await store.observeGitOp(sessionID: s, argv: ["commit", "-m", "x"], exitCode: 0)
        #expect(store.gitInterceptorEvents.isEmpty)
    }

    @Test func observeGhOpRecordsAgenticActionsForControlSessions() async throws {
        // The `gh` interceptor feeds the same Control activity feed as `git`, tagged `.gh`:
        // agentic GitHub actions (open/merge a PR) are recorded; reads (pr view) are dropped.
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        await store.observeGhOp(
            sessionID: s, argv: ["pr", "create", "--title", "Fix the bug"], exitCode: 0)
        #expect(store.gitInterceptorEvents.count == 1)
        let first = try #require(store.gitInterceptorEvents.first)
        #expect(first.tool == .gh)
        #expect(first.kind == "pr.create")
        #expect(first.label == "Open PR: Fix the bug")
        #expect(first.succeeded)

        // A merge is flagged as a merge landing and is newest-first.
        await store.observeGhOp(sessionID: s, argv: ["pr", "merge", "42"], exitCode: 0)
        #expect(store.gitInterceptorEvents.first?.kind == "pr.merge")
        #expect(store.gitInterceptorEvents.first?.isMerge == true)
        #expect(store.gitInterceptorEvents.count == 2)

        // A read (pr view) classifies to nil and never enters the feed.
        await store.observeGhOp(sessionID: s, argv: ["pr", "view", "42"], exitCode: 0)
        #expect(store.gitInterceptorEvents.count == 2)
    }

    @Test func observeCommandRecordsClassifiedEventsForControlSessions() async throws {
        // Every non-git command the interceptor reports for a Control session lands in the command
        // feed, classified (label/category/symbol), newest-first, with output preview + duration.
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        // A rich shim report (argv + captured output).
        await store.observeCommand(sessionID: s, call: Self.shimCall(
            command: "grep", argv: ["grep", "-rn", "TODO", "src"], exitCode: 0,
            durationMs: 12, stdout: "src/a.swift:3:// TODO\nsrc/b.swift:9:// TODO\n"))
        #expect(store.commandInterceptorEvents.count == 1)
        let first = try #require(store.commandInterceptorEvents.first)
        #expect(first.command == "grep")
        #expect(first.category == "search")
        #expect(first.label == #"Search for "TODO""#)
        #expect(first.sessionID == s)
        #expect(first.sessionTitle == "doer")
        #expect(first.durationMs == 12)
        #expect(first.outputPreview == "src/a.swift:3:// TODO")
        #expect(first.source == .shim)
        #expect(first.succeeded)

        // A failing tracer report (metadata only) ends up newest-first.
        await store.observeCommand(sessionID: s, call: Self.tracerCall(
            commandLine: "make build", cwd: "/repo", exitCode: 2, durationMs: 1500))
        #expect(store.commandInterceptorEvents.count == 2)
        #expect(store.commandInterceptorEvents.first?.command == "make")
        #expect(store.commandInterceptorEvents.first?.category == "build")
        #expect(store.commandInterceptorEvents.first?.succeeded == false)
        #expect(store.commandInterceptorEvents.first?.source == .tracer)
    }

    @Test func observeGhOpIgnoresNonControlSessions() async throws {
        let repo = try await GitTestRepo()  // not a Nucleic Control repo
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        await store.observeGhOp(sessionID: s, argv: ["pr", "create", "--title", "x"], exitCode: 0)
        #expect(store.gitInterceptorEvents.isEmpty)
    }

    @Test func observeCommandIgnoresNonControlSessions() async throws {
        // The command feed is Control-only, like the git feed.
        let repo = try await GitTestRepo()  // not a Nucleic Control repo
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        await store.observeCommand(sessionID: s, call: Self.shimCall(
            command: "cat", argv: ["cat", "f.txt"], exitCode: 0, durationMs: 1, stdout: "hi"))
        #expect(store.commandInterceptorEvents.isEmpty)
    }

    private static func shimCall(
        command: String, argv: [String], exitCode: Int, durationMs: Int, stdout: String
    ) -> MCPApprovalServer.CommandReportCall {
        MCPApprovalServer.CommandReportCall(
            command: command, argv: argv, commandLine: nil, cwd: "/repo", exitCode: exitCode,
            durationMs: durationMs, stdout: stdout, stderr: "", truncated: false,
            source: .shim, sessionID: nil)
    }

    private static func tracerCall(
        commandLine: String, cwd: String, exitCode: Int, durationMs: Int
    ) -> MCPApprovalServer.CommandReportCall {
        MCPApprovalServer.CommandReportCall(
            command: nil, argv: [], commandLine: commandLine, cwd: cwd, exitCode: exitCode,
            durationMs: durationMs, stdout: "", stderr: "", truncated: false,
            source: .tracer, sessionID: nil)
    }

    @Test func controlSnapshotAggregatesControlState() async throws {
        // The Control panel's one aggregator call gathers container counts, autoship entries, and
        // the activity feed for the Nucleic Control subsystem.
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let s = try await store.createSession(
            in: project, title: "ship me", prompt: "go", useWorktree: true, autoShip: true)
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        await store.observeGitOp(sessionID: s, argv: ["commit", "-m", "work"], exitCode: 0)

        let snap = await store.controlSnapshot()
        // No container manager is wired in tests, so the runtime probe is skipped (all false),
        // but the session/project counts come from the store's own state.
        #expect(snap.container.controlProjects == 1)
        #expect(snap.container.activeSessions >= 1)
        #expect(!snap.container.running)
        // The autoship-armed session appears (membership holds whether armed or already acted on).
        #expect(snap.autoship.contains { $0.id == s })
        // The observed commit is in the activity feed.
        #expect(snap.activity.contains { $0.kind == "commit" && $0.sessionID == s })
    }

    @Test func controlContainerRowsAttributeSessionsPerBox() async throws {
        // With Agent Lifecycle Protection on, each agent family runs in its own sandbox, so a
        // container row must tally only the chats that land in THAT box — the panel used to show one
        // app-wide count on every row. Same routing the spawn path uses, so the two can't drift.
        let claude = AppStore.controlBoxAttribution(backend: .claudeCode, status: .running, split: true)
        let codex = AppStore.controlBoxAttribution(backend: .codex, status: .running, split: true)
        #expect(claude.logicalName == ContainerManager.claudeControlContainerName)
        #expect(codex.logicalName == ContainerManager.codexControlContainerName)
        #expect(claude.logicalName != codex.logicalName)

        // Protection off: every backend shares the one primary container, so both land on one row.
        #expect(
            AppStore.controlBoxAttribution(backend: .claudeCode, status: .running, split: false)
                .logicalName == ContainerManager.sharedControlContainerName)
        #expect(
            AppStore.controlBoxAttribution(backend: .codex, status: .running, split: false)
                .logicalName == ContainerManager.sharedControlContainerName)

        // "Active" is an agent process, not a live chat: a turn in flight (or blocked on an approval)
        // counts; a chat parked waiting for the user does not.
        #expect(AppStore.controlBoxAttribution(
            backend: .claudeCode, status: .running, split: true).agentRunning)
        #expect(AppStore.controlBoxAttribution(
            backend: .claudeCode, status: .awaitingApproval, split: true).agentRunning)
        #expect(!AppStore.controlBoxAttribution(
            backend: .claudeCode, status: .awaitingInput, split: true).agentRunning)
        #expect(!AppStore.controlBoxAttribution(
            backend: .claudeCode, status: .finished, split: true).agentRunning)
    }

    /// Liveness regression (LOCKING §4.4): the release-reconcile driver must keep detecting
    /// landings across the lock system going fully idle. A lone holder (no waiter forcing the loop
    /// alive) acquires, its work lands by an agent-style merge, and the driver releases it with an
    /// empty queue — then, *after* the driver has parked idle, a second session repeats the cycle
    /// and is released too. The previous self-stopping loop decided to stop from a stale snapshot
    /// and could terminate holding a lock no one was watching for its landing, stranding it until a
    /// mediated merge or manual release; this proves the driver re-wakes on the next acquire.
    @Test func detectedReleaseSurvivesTheLockSystemGoingIdle() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // One full acquire → land → detected-release cycle for a lone holder (no contention).
        // Each round uses its own file, so round 2's content can't already be in main from round 1
        // (which would leave it never-divergent, hence never materialized, hence never released).
        func landAndExpectRelease(_ title: String) async throws {
            let path = "made-\(title).txt"
            let s = try await store.createSession(in: project, title: title, prompt: "go")
            await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }
            store.openSessionID = s
            await waitFor { store.openSession?.id == s }
            let worktree = try #require(store.openSession?.worktreePath)
            let branch = try #require(store.openSession?.branch)
            try repo.write(path, "by \(title)\n", in: worktree)
            #expect(await store.arbitrate(sessionID: s, task: "edit made", files: [path]).resolution == .proceed)
            // It holds the file and nobody is queued behind it.
            await waitForAsync { await store.lockQueueSnapshot().files.contains { $0.path == path } }
            // Its work LANDS in the parent, agent-merge style: commit on the branch, merge into
            // main. (A bare delete would only discard it — the parent wouldn't move, and that is
            // no longer a landing, LOCKING §4.4.)
            try await repo.run(["add", "-A"], in: worktree)
            try await repo.run(["commit", "-m", "work \(title)"], in: worktree)
            try await repo.plain(["merge", "--no-edit", "--no-ff", branch])  // into main, in the repo root
            // The driver detects the landing and releases — with an empty queue — then parks idle.
            await waitForAsync { await store.lockQueueSnapshot().files.isEmpty }
            #expect(await store.lockQueueSnapshot().files.isEmpty)
        }

        try await landAndExpectRelease("first")   // round 1: driver starts, releases, parks idle
        try await landAndExpectRelease("second")  // round 2 (post-idle): driver must re-wake & release
    }

    /// The reported leak (LOCKING §4.4): a *completed* chat (awaitingInput + disposition
    /// `.completed`, so not terminal/archived) kept locks on files it acquired through the edit gate
    /// but whose work had already landed — they released only via the background poll or a manual
    /// click. Completion now releases the landed ones immediately, while in-flight unmerged work
    /// stays locked until it merges. The poll is disabled here so this exercises *only* the
    /// completion-release path.
    @Test func completedChatReleasesLandedLocksButKeepsUnmergedWork() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .seconds(3600)  // isolate completion-release from the poll
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        // The chat declared two files: made.txt (which the scripted agent actually wrote → differs
        // from the parent → unmerged) and phantom.txt (never created → matches the parent → landed).
        #expect(await store.arbitrate(
            sessionID: s, task: "edit", files: ["made.txt", "phantom.txt"]).resolution == .proceed)
        await waitForAsync { await store.lockQueueSnapshot().files.count == 2 }

        // Completion releases the landed lock immediately; the unmerged in-flight file is retained
        // (it will release when it merges — never on a bare commit, LOCKING invariant 4).
        await store.releaseCompletedSessionLocks(s)

        await waitForAsync { await store.lockQueueSnapshot().files.map(\.path) == ["made.txt"] }
        let snap = await store.lockQueueSnapshot()
        #expect(snap.files.map(\.path) == ["made.txt"])                  // unmerged work kept
        #expect(!snap.files.contains { $0.path == "phantom.txt" })       // landed lock released
    }

    /// Regression: completion-release must fail CLOSED. The landed set is `held − unmerged`, so a
    /// git failure computing `unmergedFiles` (here: the parent ref it diffs against is gone) would,
    /// under a `try? … ?? []`, read as "nothing unmerged → everything landed" and dump every lock
    /// on work that never merged — defeating the lock. It must instead keep all locks held.
    @Test func completionKeepsAllLocksWhenLandedCheckFails() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .seconds(3600)  // isolate completion-release from the poll
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let s = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == s }?.status == .awaitingInput }

        #expect(await store.arbitrate(
            sessionID: s, task: "edit", files: ["made.txt", "phantom.txt"]).resolution == .proceed)
        await waitForAsync { await store.lockQueueSnapshot().files.count == 2 }

        // Break the parent ref the landed-check diffs against (parentRef = "main") so
        // `unmergedFiles()` throws. Free `main` from the main checkout first, then delete it.
        try await repo.run(["checkout", "-b", "parking"], in: repo.root)
        try await repo.run(["branch", "-D", "main"], in: repo.root)

        // Can't verify what landed → keep ALL locks (fail closed), release nothing.
        await store.releaseCompletedSessionLocks(s)

        let snap = await store.lockQueueSnapshot()
        #expect(Set(snap.files.map(\.path)) == ["made.txt", "phantom.txt"])
    }

    /// Regression (the reported non-nvrsion leak): the edit gate acquires a file's lock *before* the
    /// agent writes its change (LOCKING §4.5 arbitrate → then the CLI performs the edit), so in that
    /// window — and again while the agent is re-grounding an edit it hasn't re-issued — the held
    /// file's content still matches the parent. The content-based reconcile poll misreads that as
    /// "landed" and releases the lock mid-edit; a sibling then grabs the file and diverges, which is
    /// exactly the "released immediately after [starting an] edit instead of after autoship" leak that
    /// produces merge conflicts. A file whose edit has NOT yet materialized (never differed from the
    /// parent while held) has not landed and must stay held; only work that was observed to differ and
    /// then matched the parent (an actual merge) may release via the poll.
    @Test func heldLockSurvivesReconcileUntilItsEditMaterializes() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .seconds(3600)  // drive reconcile deterministically via observeGitOp
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // Seed a tracked file on main, then fork a session from it.
        try repo.write("shared.txt", "base\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "seed shared"])
        let a = try await store.createSession(
            in: project, title: "editor", prompt: "", startRun: false)
        await waitFor { store.summaries.first { $0.id == a }?.status == .awaitingInput }
        store.openSessionID = a
        await waitFor { store.openSession?.id == a }
        let worktree = try #require(store.openSession?.worktreePath)
        func heldShared() async -> Bool {
            await store.lockQueueSnapshot().files.contains { $0.path == "shared.txt" }
        }

        // The agent's edit gate acquires shared.txt BEFORE writing — the worktree copy still matches
        // the parent (the edit hasn't landed in the working tree yet).
        #expect(await store.arbitrate(sessionID: a, task: "edit", files: ["shared.txt"]).resolution == .proceed)
        await waitForAsync { await heldShared() }

        // A reconcile pass must NOT release it — the edit is in flight, not landed.
        await store.observeGitOp(sessionID: a, argv: ["commit", "-m", "noop"], exitCode: 0)
        #expect(await heldShared())  // still held pre-write

        // The agent now writes its change; the file differs from the parent and stays held.
        try repo.write("shared.txt", "edited by agent\n", in: worktree)
        await store.observeGitOp(sessionID: a, argv: ["commit", "-m", "noop"], exitCode: 0)
        #expect(await heldShared())  // held while unmerged

        // The work lands in the parent (agent-style merge): the file matches the parent again
        // *because the parent moved to the agent's content*, and its edit did materialize, so the
        // detected-landing release fires. (Merely rewriting the old content back would be a revert,
        // not a landing, and no longer releases — LOCKING §4.4.)
        let branchA = try #require(store.openSession?.branch)
        try await repo.run(["add", "-A"], in: worktree)
        try await repo.run(["commit", "-m", "agent edit"], in: worktree)
        try await repo.plain(["merge", "--no-edit", "--no-ff", branchA])  // into main
        await store.observeGitOp(sessionID: a, argv: ["merge", "main"], exitCode: 0)
        await waitForAsync { await !heldShared() }
        #expect(await !heldShared())  // released once landed
    }

    /// Persistence (LOCKING §6): on launch, held locks are rebuilt from git — a session that
    /// edited a file but never merged it still holds it, so a fresh session contends.
    @Test func reconstructLocksRestoresHeldFromGitOnLaunch() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.lockReconcileInterval = .milliseconds(20)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // The doer writes made.txt (unmerged) but never went through arbitrate.
        let doer = try await store.createSession(in: project, title: "doer", prompt: "go")
        await waitFor { store.summaries.first { $0.id == doer }?.status == .awaitingInput }

        // A launch reconstruction recognizes the doer as holding made.txt (its unmerged file).
        await store.reconstructLocks()
        let snap = await store.lockQueueSnapshot()
        #expect(snap.files.first { $0.path == "made.txt" }?.holders.contains { $0.sessionID == doer } == true)

        // A fresh session now contends and queues behind the reconstructed lock.
        let asker = try await store.createSession(in: project, title: "asker", prompt: "go")
        await waitFor { store.summaries.first { $0.id == asker }?.status == .awaitingInput }
        let arbitration = Task { await store.arbitrate(sessionID: asker, task: "edit made", files: ["made.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(asker) }
        #expect(store.sessionsWaitingForAccess.contains(asker))

        await store.forceReleaseLocks(doer)  // cleanup the blocked arbitration
        // Bounded: see the grant sites — a stuck waiter must not hang the suite.
        _ = await withTimeout { await arbitration.value }
    }

    /// Cascade (LOCKING §5.2): deleting a parent session re-targets its children to the
    /// grandparent (the parent's own parent); the lock domain `rootRef` is unchanged.
    @Test func cascadeRetargetsChildrenToGrandparentOnParentDelete() async throws {
        let repo = try await GitTestRepo(controlled: true)  // file locking applies only to Nucleic Control
        defer { repo.cleanup() }
        let db = try GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let backend: @Sendable (Session) -> any AgentBackend = { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        let store = AppStore(
            database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: backend)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let parent = try await store.createSession(in: project, title: "parent")
        let parentBranch = try #require(await db.loadSession(id: parent)?.branch)
        let child = try await store.createSession(in: project, title: "child", base: GitRef(parentBranch))
        let before = try #require(await db.loadSession(id: child))
        #expect(before.parentSessionID == parent)
        #expect(before.parentRef == parentBranch)
        #expect(before.rootRef == "main")

        // Delete the parent → the child re-targets to the grandparent (parent was top-level off "main").
        await store.deleteSession(parent)
        let after = try #require(await db.loadSession(id: child))
        #expect(after.parentRef == "main")        // grandparent ref
        #expect(after.parentSessionID == nil)     // grandparent is a project branch, no session
        #expect(after.rootRef == "main")          // lock domain unchanged
    }

    @Test func rejectsDuplicateProject() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let first = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        #expect(first != nil)
        let dup = await store.addProject(name: "demo-again", rootPath: repo.root, defaultBranch: "main")
        #expect(dup == nil)
        #expect(store.projects.count == 1)
        #expect(store.lastError != nil)
    }

    @Test func changingLastErrorClearsDeepLink() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        // An error that names a responsible chat carries a deep-link to it…
        store.lastError = "Autoship failed."
        store.lastErrorSessionID = SessionID(rawValue: "s1")
        #expect(store.lastErrorSessionID != nil)

        // …but a subsequent, unrelated error must not inherit that stale target.
        store.lastError = "Something else broke."
        #expect(store.lastErrorSessionID == nil)
    }

    @Test func renameSessionAndProject() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let sessionID = await store.newSession(in: project)!
        await store.renameOpenSession(to: "my-cool-chat")
        #expect(store.openSession?.title == "my-cool-chat")
        #expect(store.summaries.first { $0.id == sessionID }?.title == "my-cool-chat")

        await store.renameProject(project.id, to: "Renamed Project")
        #expect(store.projects.first?.name == "Renamed Project")
    }

    @Test func modelAndEffortPersist() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let sessionID = await store.newSession(in: project)!

        await store.setOpenSessionModel("opus")
        await store.setOpenSessionEffort("high")
        #expect(store.openSession?.model == "opus")
        #expect(store.openSession?.effort == "high")
        #expect(store.openSession?.id == sessionID)
    }

    @Test func intelligenceSummarizesAndAutoNamesFromFirstMessage() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.intelligence = FakeIntelligence()
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let sessionID = try await store.createSession(in: project, title: "amber-quiet-otter", prompt: "build a login screen")
        store.openSessionID = sessionID

        await waitFor { store.openSession?.title == "Title: build a login screen" }
        #expect(store.openSession?.title == "Title: build a login screen")
        #expect(store.summaries.first { $0.id == sessionID }?.title == "Title: build a login screen")

        await waitFor { store.openSummary == "FAKE SUMMARY" }
        #expect(store.openSummary == "FAKE SUMMARY")
    }

    /// Phase A (LOCKING §3): a session records its parent (release target) and root (lock
    /// domain). A top-level chat forks from the default branch, so both are that branch and it
    /// has no parent session. A nested child (forked from another session's branch) takes that
    /// branch as its parent, **inherits the tree's root** (not the immediate parent), links to
    /// the parent session — and all three survive a relaunch (migration v14 columns round-trip).
    @Test func parentAndRootRefsTrackTheTreeAndPersist() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let backend: @Sendable (Session) -> any AgentBackend = { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }

        let parentID: SessionID
        let childID: SessionID
        let parentBranch: String
        do {
            let db = try GRDBMetadataStore(path: dbPath)
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: backend)
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

            // Top-level: forks from the default branch ⇒ parentRef = rootRef = "main", no parent.
            parentID = try await store.createSession(in: project, title: "parent")
            let parent = try #require(await db.loadSession(id: parentID))
            #expect(parent.parentRef == "main")
            #expect(parent.rootRef == "main")
            #expect(parent.parentSessionID == nil)
            parentBranch = try #require(parent.branch)

            // Nested child: forks from the parent's branch ⇒ parentRef = that branch,
            // rootRef inherited ("main", NOT the immediate parent), parentSessionID = parent.
            childID = try await store.createSession(in: project, title: "child", base: GitRef(parentBranch))
            let child = try #require(await db.loadSession(id: childID))
            #expect(child.parentRef == parentBranch)
            #expect(child.rootRef == "main")
            #expect(child.parentSessionID == parentID)
        }

        // Relaunch on the same DB: the three columns round-trip (migration v14).
        let db2 = try GRDBMetadataStore(path: dbPath)
        let reloaded = try #require(await db2.loadSession(id: childID))
        #expect(reloaded.parentRef == parentBranch)
        #expect(reloaded.rootRef == "main")
        #expect(reloaded.parentSessionID == parentID)
    }

    @Test func sessionsReloadIntoSidebarAfterRelaunch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        // On-disk DB so a second store sees the first store's writes (a "relaunch").
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })

        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.assistantText(TextChunk(messageID: "a", text: "hello", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        // First "launch": create a project + a session that runs a turn.
        let sessionID: SessionID
        do {
            let db = try GRDBMetadataStore(path: dbPath)
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
            sessionID = try await store.createSession(in: project, title: "kept-chat", prompt: "hi")
            store.openSessionID = sessionID
            await waitFor { store.summaries.first?.status == .awaitingInput }
        }

        // Second "launch": a fresh store on the same DB + transcripts.
        let db2 = try GRDBMetadataStore(path: dbPath)
        let store2 = AppStore(
            database: db2, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()

        // The chat is back in the sidebar…
        let project = try #require(store2.projects.first)
        #expect(store2.summaries(for: project.id).map(\.id) == [sessionID])
        #expect(store2.summaries.first?.title == "kept-chat")
        // A settled chat is listable without decoding its canonical transcript or constructing a
        // controller merely to make it instantly resumable.
        #expect(!store2.hasControllerForTesting(sessionID))

        // …and opening it replays the prior transcript.
        store2.openSessionID = sessionID
        await waitFor { !store2.openTranscript.isEmpty }
        await waitFor { store2.openTranscriptReadySessionID == sessionID }
        await waitFor {
            store2.openTranscriptSettledHistory?.canonicalToolPayloadsHydrated == true
        }
        #expect(store2.hasControllerForTesting(sessionID))
        #expect(store2.openTranscriptSettledHistory?.watermarkSequence == store2.openTranscript.last?.seq)
        #expect(store2.openTranscript.contains {
            if case .assistantText(let c) = $0.kind { return c.text == "hello" } else { return false }
        })
    }

    @Test func launchHydratesOnlySessionsWithRecoveryObligations() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock: @Sendable () -> Date = { now }
        let worktrees = GitWorktreeManager(now: clock)
        let db = try GRDBMetadataStore(path: dbPath)

        let interruptedID: SessionID
        let approvalID: SessionID
        let lockBearingID: SessionID
        let settledID: SessionID
        do {
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: clock, backendFactory: { _ in
                    ScriptedBackend { _, _ in }
                })
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            interruptedID = try await store.createSession(in: project, title: "interrupted")
            approvalID = try await store.createSession(in: project, title: "approval")
            lockBearingID = try await store.createSession(in: project, title: "lock-bearing")
            settledID = try await store.createSession(in: project, title: "settled")
        }

        var interrupted = try #require(await db.loadSession(id: interruptedID))
        interrupted.status = .running
        try await db.saveSession(interrupted)
        var lockBearing = try #require(await db.loadSession(id: lockBearingID))
        lockBearing.diffStat = DiffStat(filesChanged: 1, added: 1, removed: 0)
        try await db.saveSession(lockBearing)
        try await db.saveApproval(ApprovalRequest(
            id: .generate(), sessionID: approvalID, toolCallID: "tool-1", toolName: "Write",
            input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
            createdAt: now))

        let reloaded = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir, now: clock,
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        await reloaded.loadProjects()
        await reloaded.loadSessions()

        #expect(reloaded.hasControllerForTesting(interruptedID))
        #expect(reloaded.hasControllerForTesting(approvalID))
        #expect(reloaded.hasControllerForTesting(lockBearingID))
        #expect(!reloaded.hasControllerForTesting(settledID))
        #expect(reloaded.summaries.first { $0.id == interruptedID }?.status == .awaitingInput)
        // The pending approval's waiter died with the previous process, so the relaunch retires it
        // (denied by "system") instead of presenting a card whose buttons can only fail with
        // "No outstanding approval".
        #expect(reloaded.summaries.first { $0.id == approvalID }?.pendingApprovalCount == 0)
        #expect(await reloaded.liveSnapshot(approvalID)?.pendingApprovals.isEmpty == true)
        #expect(try await db.pendingApprovals(sessionID: approvalID).isEmpty)
    }

    /// Cold launch publishes rows before controllers exist. If all ordinary decode slots are busy,
    /// clicking a queued prior chat must create a foreground lane rather than waiting for an
    /// unrelated long transcript to release one of those slots.
    @Test func selectedStartupTranscriptBypassesBusyBackgroundHydration() async throws {
        let background = SessionID(rawValue: "background-long")
        let selected = SessionID(rawValue: "selected-chat")
        let releaseBackground = DispatchSemaphore(value: 0)
        let starts = LockedBox([SessionID]())

        let pool = AppStore.SessionPreparationPool(
            items: [
                .init(id: background, path: "/background"),
                .init(id: selected, path: "/selected"),
            ],
            calendar: Calendar(identifier: .gregorian),
            maxBackground: 1
        ) { item, _ in
            var seen = starts.get()
            seen.append(item.id)
            starts.set(seen)
            if item.id == background { releaseBackground.wait() }
            return AppStore.PreparedSession(
                id: item.id, events: [], lastReply: nil, messageCount: 0,
                activityByDay: [:], tokenCount: 0, tokensByDay: [:])
        }

        let results = await pool.start()
        await waitFor { starts.get().contains(background) }
        #expect(!starts.get().contains(selected))

        let foreground = Task { await pool.value(for: selected, prioritizing: true) }
        await waitFor { starts.get().contains(selected) }
        let prepared = try #require(await foreground.value)
        #expect(prepared.id == selected)

        // The selected decode completed even though the sole ordinary slot is still blocked.
        #expect(await pool.isRunningForTesting(background))
        releaseBackground.signal()
        var completed: Set<SessionID> = []
        for await result in results { completed.insert(result.id) }
        #expect(completed == Set([background, selected]))
    }

    /// Archived chats remain openable, but their transcripts must not consume startup decode
    /// capacity while any non-archived chat is still hydrating.
    @Test func archivedStartupTranscriptsRunAfterActiveTier() async throws {
        let archived = SessionID(rawValue: "archived")
        let active = SessionID(rawValue: "active")
        let releaseActive = DispatchSemaphore(value: 0)
        let starts = LockedBox([SessionID]())

        let pool = AppStore.SessionPreparationPool(
            items: [
                .init(id: archived, path: "/archived", deferred: true),
                .init(id: active, path: "/active"),
            ],
            calendar: Calendar(identifier: .gregorian),
            maxBackground: 1
        ) { item, _ in
            var seen = starts.get()
            seen.append(item.id)
            starts.set(seen)
            if item.id == active { releaseActive.wait() }
            return AppStore.PreparedSession(
                id: item.id, events: [], lastReply: nil, messageCount: 0,
                activityByDay: [:], tokenCount: 0, tokensByDay: [:])
        }

        let results = await pool.start()
        await waitFor { starts.get().contains(active) }
        #expect(starts.get() == [active])
        releaseActive.signal()

        var completed: [SessionID] = []
        for await result in results {
            completed.append(result.id)
            await pool.release(result.id)
        }
        #expect(completed == [active, archived])
        #expect(starts.get() == [active, archived])
    }

    /// A session moved to another Mac (mesh P5) never rebuilds a runnable controller on relaunch,
    /// but it still surfaces as a read-only "Moved to <Mac>" tombstone — under Archived on the Mac,
    /// and on the wire so a phone sees where it went instead of it silently vanishing.
    @Test func movedSessionSurfacesAsTombstoneAfterRelaunch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        // First launch: a kept chat and one that we then tombstone as "moved to dev-B".
        let db = try GRDBMetadataStore(path: dbPath)
        let keepID: SessionID
        let movedID: SessionID
        do {
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
            keepID = try await store.createSession(in: project, title: "kept-chat")
            movedID = try await store.createSession(in: project, title: "moved-chat")
            // Simulate a completed transfer's durable tombstone (archived + moved-to columns).
            try await db.tombstoneSession(
                id: movedID, movedToDeviceID: "dev-B", at: Date(timeIntervalSince1970: 1_700_000_100))
        }

        // Second launch on the same DB.
        let db2 = try GRDBMetadataStore(path: dbPath)
        let store2 = AppStore(
            database: db2, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()
        let project = try #require(store2.projects.first)

        // Live list: only the kept chat, and it isn't marked moved.
        #expect(store2.summaries(for: project.id).map(\.id) == [keepID])
        #expect(store2.summaries.first { $0.id == keepID }?.movedTo == nil)

        // Archived list: the moved chat, tagged with where it went.
        let archived = store2.archivedSummaries(for: project.id)
        #expect(archived.map(\.id) == [movedID])
        let movedRow = try #require(archived.first)
        #expect(movedRow.archived)
        #expect(movedRow.movedTo?.deviceID == "dev-B")
        // No paired-device store here, so the name falls back rather than leaking the raw id.
        #expect(movedRow.movedTo?.deviceName == "another Mac")

        // The moved chat got no runnable controller (never revives on the source).
        #expect(await store2.snapshot(movedID, sinceSeq: nil) == nil)

        // Wire: a (re)subscribing phone sees the moved tombstone with its marker, plus the live chat.
        let wire = await store2.sessionSummaries()
        let wireMoved = try #require(wire.first { $0.sessionID == movedID })
        #expect(wireMoved.archived)
        #expect(wireMoved.movedTo?.deviceID == "dev-B")
        #expect(wire.first { $0.sessionID == keepID }?.movedTo == nil)
    }

    /// The session fence's launch guard (AGENT_RESUSCITATION §4.3): another Mac claimed a session,
    /// and this Mac's still-running controller then saved its row over the tombstone the claim
    /// wrote. A relaunch must still treat it as moved, never rebuild it.
    @Test func supersededSessionStaysInertAfterALateSaveOverItsTombstone() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        let db = try GRDBMetadataStore(path: dbPath)
        let supersededID: SessionID
        do {
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
            supersededID = try await store.createSession(in: project, title: "superseded-chat")
            let row = try #require(try await db.loadSession(id: supersededID))
            _ = try await db.claimSession(
                id: supersededID, SessionOwnership(ownerDeviceID: "dev-B", generation: 2),
                localDeviceID: "dev-A", at: Date(timeIntervalSince1970: 1_700_000_100))
            // The late save from the controller that had not stopped yet.
            try await db.saveSession(row)
            #expect(try await db.loadSession(id: supersededID)?.movedToDeviceID == nil)
        }

        let db2 = try GRDBMetadataStore(path: dbPath)
        let store2 = AppStore(
            database: db2, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()
        let project = try #require(store2.projects.first)

        #expect(store2.summaries(for: project.id).isEmpty)
        #expect(store2.archivedSummaries(for: project.id).first?.movedTo?.deviceID == "dev-B")
        #expect(await store2.snapshot(supersededID, sinceSeq: nil) == nil)
        // The tombstone is back on disk, and the stamp still names dev-B.
        #expect(try await db2.loadSession(id: supersededID)?.movedToDeviceID == "dev-B")
        #expect(
            try await db2.sessionOwnership(id: supersededID, localDeviceID: "dev-A")
                == SessionOwnership(ownerDeviceID: "dev-B", generation: 2))
    }

    /// The session fence end to end on one Mac (AGENT_RESUSCITATION §4.2): it publishes its stamp
    /// for a live session, ignores stamps it must not act on, and steps down when the peer that
    /// claimed the session publishes a stamp outranking its own.
    @Test func sessionStepsDownWhenAPeerPublishesAnOutrankingStamp() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let db = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        store.hydrangeaOwnerDeviceIDProvider.install("dev-A")
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let id = try await store.createSession(in: project, title: "fenced-chat")

        // This Mac publishes its stamp for the live session.
        let published = await store.sessionSummaries().first { $0.sessionID == id }
        #expect(published?.ownership == .baseline(ownerDeviceID: "dev-A"))

        func peer(_ deviceID: String, publishing stamp: SessionOwnership) -> PeerClient.PeerPresence {
            var presence = PeerClient.PeerPresence(
                deviceID: deviceID, label: deviceID, kind: .mac, connected: true,
                canAcknowledgeDispatch: true)
            presence.sessions = [WireSessionSummary(
                sessionID: id, projectID: project.id.rawValue, projectName: "demo",
                backend: .claudeCode, status: .awaitingInput, title: "fenced-chat", branch: "",
                lastSeq: 0, diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_050),
                ownership: stamp)]
            return presence
        }

        // A peer cannot assert another device's ownership, and a stale stamp changes nothing.
        await store.observeSessionOwnership(in: [
            peer("dev-C", publishing: SessionOwnership(ownerDeviceID: "dev-B", generation: 9)),
        ])
        await store.observeSessionOwnership(in: [
            peer("dev-B", publishing: SessionOwnership(ownerDeviceID: "dev-B", generation: 1)),
        ])
        #expect(store.summaries(for: project.id).map(\.id) == [id])

        // dev-B resuscitated it at generation 2: this Mac steps down.
        let winner = SessionOwnership(ownerDeviceID: "dev-B", generation: 2)
        await store.observeSessionOwnership(in: [peer("dev-B", publishing: winner)])
        // The sidebar reads the unified projection, which applies the step-down's broadcast
        // asynchronously; pump it until it settles rather than racing it.
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline,
              store.archivedSummaries(for: project.id).first?.movedTo?.deviceID != "dev-B" {
            await store.projectionPublish()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.summaries(for: project.id).isEmpty)
        #expect(store.archivedSummaries(for: project.id).first?.movedTo?.deviceID == "dev-B")
        #expect(await store.snapshot(id, sinceSeq: nil) == nil)
        #expect(try await db.loadSession(id: id)?.movedToDeviceID == "dev-B")
        #expect(try await db.sessionOwnership(id: id, localDeviceID: "dev-A") == winner)
        // A tombstone publishes no stamp.
        #expect(await store.sessionSummaries().first { $0.sessionID == id }?.ownership == nil)
    }

    /// The resuscitation candidate ledger keeps a peer's stamped sessions after the peer
    /// disconnects (its live list is cleared then), and across a relaunch.
    @Test func resuscitationCandidatesOutliveThePeersDisconnect() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeStore = { (db: GRDBMetadataStore) in
            AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) },
                backendFactory: { _ in ScriptedBackend { _, _ in } })
        }
        let id = SessionID(rawValue: "peer-session")
        var peer = PeerClient.PeerPresence(
            deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
            canAcknowledgeDispatch: true, sessionListReceived: true)
        peer.sessions = [WireSessionSummary(
            sessionID: id, projectID: "p1", projectName: "demo", backend: .claudeCode,
            status: .awaitingInput, title: "theirs", branch: "nucleic/theirs", lastSeq: 4,
            diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_050),
            ownership: SessionOwnership(ownerDeviceID: "dev-B", generation: 1))]

        let store = makeStore(try GRDBMetadataStore(path: dbPath))
        await store.reconcileResuscitationCandidates(in: [peer])
        #expect(store.resuscitationCandidates?[id]?.ownerDeviceID == "dev-B")

        // dev-B drops off: presence clears its list, the ledger keeps the candidate.
        peer.connected = false
        peer.sessions = []
        await store.reconcileResuscitationCandidates(in: [peer])
        #expect(store.resuscitationCandidates?[id] != nil)

        // A relaunch loads it back.
        let relaunched = makeStore(try GRDBMetadataStore(path: dbPath))
        await relaunched.reconcileResuscitationCandidates(in: [])
        #expect(relaunched.resuscitationCandidates?[id]?.summary.lastSeq == 4)
    }

    /// A freshly connected peer's session list arrives after its welcome (Canary 1041): until it
    /// does, its empty rows must not wipe the standby ledger; a received list that omits the
    /// session does remove it.
    @Test func resuscitationCandidateSurvivesAnUnreceivedSessionListAndGoesWithAReceivedOne()
        async throws
    {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        let id = SessionID(rawValue: "peer-session")
        var peer = PeerClient.PeerPresence(
            deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
            canAcknowledgeDispatch: true, sessionListReceived: true)
        peer.sessions = [WireSessionSummary(
            sessionID: id, projectID: "p1", projectName: "demo", backend: .claudeCode,
            status: .awaitingInput, title: "theirs", branch: "nucleic/theirs", lastSeq: 4,
            diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_050),
            ownership: SessionOwnership(ownerDeviceID: "dev-B", generation: 1))]
        await store.reconcileResuscitationCandidates(in: [peer])
        #expect(store.resuscitationCandidates?[id] != nil)

        // dev-B reconnects: connected again, but its list has not arrived (empty rows).
        peer.sessions = []
        peer.sessionListReceived = false
        await store.reconcileResuscitationCandidates(in: [peer])
        #expect(store.resuscitationCandidates?[id] != nil)

        // Its list arrives and omits the session: the candidate goes.
        peer.sessionListReceived = true
        await store.reconcileResuscitationCandidates(in: [peer])
        #expect(store.resuscitationCandidates?[id] == nil)
    }

    /// Canary 1042: the production path. The node hands the app `MeshPeer` snapshots, and
    /// `foldHydrangeaPeerSnapshot` rebuilds presences from them; `sessionListReceived` was
    /// dropped on that round trip, so every peer read as unlisted and the ledger never changed.
    /// This goes through the fold with `MeshPeer` values, never hand-built presences.
    @Test func resuscitationCandidatesFollowNodeSnapshotsThroughTheFold() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        let id = SessionID(rawValue: "peer-session")
        let summary = WireSessionSummary(
            sessionID: id, projectID: "p1", projectName: "demo", backend: .claudeCode,
            status: .awaitingInput, title: "theirs", branch: "nucleic/theirs", lastSeq: 4,
            diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_050),
            ownership: SessionOwnership(ownerDeviceID: "dev-B", generation: 1))
        // The same session, now naming this host (dev-A) as its standby.
        let namingThisHost = WireSessionSummary(
            sessionID: id, projectID: "p1", projectName: "demo", backend: .claudeCode,
            status: .awaitingInput, title: "theirs", branch: "nucleic/theirs", lastSeq: 5,
            diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_060),
            ownership: SessionOwnership(ownerDeviceID: "dev-B", generation: 1),
            standbyDeviceID: "dev-A")

        // dev-B's received list carries the session: the candidate is added.
        await store.foldHydrangeaPeerSnapshot(HydrangeaPeerSnapshot(
            generationID: 1, sequence: 1,
            peers: [MeshPeer(
                deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
                sessions: [summary], canAcknowledgeDispatch: true,
                sessionListReceived: true)]))
        #expect(store.meshPeers.first?.sessionListReceived == true)
        #expect(store.resuscitationCandidates?[id]?.ownerDeviceID == "dev-B")
        #expect(store.resuscitationCandidates?[id]?.summary.standbyDeviceID == nil)

        // The owner names this host as standby: the stored candidate is updated.
        await store.foldHydrangeaPeerSnapshot(HydrangeaPeerSnapshot(
            generationID: 1, sequence: 2,
            peers: [MeshPeer(
                deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
                sessions: [namingThisHost], canAcknowledgeDispatch: true,
                sessionListReceived: true)]))
        #expect(store.resuscitationCandidates?[id]?.summary.standbyDeviceID == "dev-A")
        #expect(store.resuscitationCandidates?[id]?.summary.lastSeq == 5)

        // dev-B reconnects: connected, its list not received yet, no rows. Nothing is removed.
        await store.foldHydrangeaPeerSnapshot(HydrangeaPeerSnapshot(
            generationID: 1, sequence: 3,
            peers: [MeshPeer(
                deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
                sessions: [], canAcknowledgeDispatch: true,
                sessionListReceived: false)]))
        #expect(store.meshPeers.first?.sessionListReceived == false)
        #expect(store.resuscitationCandidates?[id]?.summary.standbyDeviceID == "dev-A")

        // Its received list omits the session: the candidate goes.
        await store.foldHydrangeaPeerSnapshot(HydrangeaPeerSnapshot(
            generationID: 1, sequence: 4,
            peers: [MeshPeer(
                deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
                sessions: [], canAcknowledgeDispatch: true,
                sessionListReceived: true)]))
        #expect(store.resuscitationCandidates?[id] == nil)
    }

    /// The owner-gone gate (AGENT_RESUSCITATION §6.1): a peer connected here is alive whatever
    /// the relay says; otherwise the relay must report an empty room, and a device this Mac
    /// holds no relay membership for can never be confirmed gone.
    @Test func ownerIsConfirmedGoneOnlyByTheRelayAndOnlyWhileDisconnected() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        let emptyRoom: RelayWebSocket.Message = .text(#"{"t":"presence","peers":[]}"#)
        final class Room: RelayRoomSocket, @unchecked Sendable {
            let message: RelayWebSocket.Message
            init(_ message: RelayWebSocket.Message) { self.message = message }
            func messages() -> AsyncStream<RelayWebSocket.Message> {
                AsyncStream { $0.yield(message) }
            }
            func send(_ data: Data) {}
            func close() {}
        }
        store.relayPresenceProbe = HydrangeaRelayPresenceProbe(
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            connect: { _, _ in Room(emptyRoom) })

        // No relay membership for the device: never confirmed.
        guard case .unreachable = await store.confirmOwnerGone("dev-B") else {
            Issue.record("a device without relay membership must not be confirmed gone")
            return
        }

        var device = PairedDevice(
            deviceID: "dev-B", label: "dev-B", staticPublicKey: Data("dev-B".utf8),
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000), kind: .mac)
        device.relayMembershipToken = "membership"
        store.pairedDevices = [device]
        #expect(await store.confirmOwnerGone("dev-B") == .hostAbsent)

        // Connected here: alive, without asking the relay.
        store.setMeshPeersForTesting([PeerClient.PeerPresence(
            deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
            canAcknowledgeDispatch: true)])
        #expect(await store.confirmOwnerGone("dev-B") == .hostPresent)
    }

    /// A session that arrived from another Mac (mesh P5) carries its provenance: the Mac sidebar's
    /// Core summary keeps the raw source id (name resolved live), and the wire summary bakes the
    /// resolved name so a phone can render "Arrived from <Mac>".
    @Test func arrivedSessionSurfacesProvenanceInSummaries() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }

        let sessionID: SessionID
        let db = try GRDBMetadataStore(path: dbPath)
        do {
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
            sessionID = try await store.createSession(in: project, title: "ported-work")
            // Stamp provenance the way the importer does when a transfer lands.
            var session = try #require(await db.loadSession(id: sessionID))
            session.arrivedFromDeviceID = "laptop-A"
            session.arrivedAt = Date(timeIntervalSince1970: 1_700_000_050)
            try await db.saveSession(session)
        }

        let db2 = try GRDBMetadataStore(path: dbPath)
        let store2 = AppStore(
            database: db2, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()

        // Core summary keeps the raw id (the sidebar resolves the name live from paired Macs).
        #expect(store2.summaries.first { $0.id == sessionID }?.arrivedFromDeviceID == "laptop-A")
        // Wire summary bakes the resolved name; with no paired store it's the safe fallback.
        let wire = await store2.sessionSummaries()
        let w = try #require(wire.first { $0.sessionID == sessionID })
        #expect(w.arrivedFrom?.deviceID == "laptop-A")
        #expect(w.arrivedFrom?.deviceName == "another Mac")
        #expect(w.movedTo == nil)
    }

    @Test func backfillsDispositionForUnclassifiedSessionOnLoad() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "The worktree is quiet. Nothing left to push.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        // First launch: run a turn, then simulate a pre-feature session by clearing the
        // persisted disposition (as if it had finished before classification existed).
        let sessionID: SessionID
        let db = try GRDBMetadataStore(path: dbPath)
        do {
            let store = AppStore(
                database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
            let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
            sessionID = try await store.createSession(in: project, title: "done-chat", prompt: "hi")
            await waitFor { store.summaries.first?.status == .awaitingInput }
        }
        var stored = try #require(await db.loadSession(id: sessionID))
        stored.lastTurnDisposition = nil
        try await db.saveSession(stored)

        // Relaunch: the row stays lightweight, so transcript-derived backfill is deferred too.
        let store2 = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        await store2.loadProjects()
        await store2.loadSessions()
        #expect(!store2.hasControllerForTesting(sessionID))
        #expect(store2.summaries.first { $0.id == sessionID }?.disposition == nil)

        // The first controller-only demand performs the canonical decode and backfills exactly as
        // before; it simply no longer charges that work to launch.
        store2.openSessionID = sessionID
        await waitFor { store2.openTranscriptReadySessionID == sessionID }
        #expect(store2.summaries.first { $0.id == sessionID }?.disposition == .completed)
    }

    @Test func unseenCompletionFlagsCompletedChatsUntilOpened() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // Every chat ends by reporting it finished the work, so the heuristic classifier
        // lands the turn on `.completed` (an "unread, done" chat for the sidebar).
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "", toolNames: [])))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "Fixed the bug and added a test. All tests pass.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // A chat that completes while the user is looking elsewhere becomes "unread".
        let background = try await store.createSession(in: project, title: "bg", prompt: "go")
        await waitFor({
            store.summaries.first { $0.id == background }?.unseenCompletion == true
        }, timeoutMs: 8000)
        #expect(store.summaries.first { $0.id == background }?.disposition == .completed)
        #expect(store.summaries.first { $0.id == background }?.unseenCompletion == true)
        #expect(store.summaries.first { $0.id == background }?.completionAcknowledgedAt == nil)

        // Opening it marks it seen — the dot clears.
        store.openSessionID = background
        await store.awaitOpenSessionSettled()
        await waitFor({
            store.summaries.first { $0.id == background }?.unseenCompletion == false
        }, timeoutMs: 8000)
        #expect(store.summaries.first { $0.id == background }?.unseenCompletion == false)
        #expect(store.summaries.first { $0.id == background }?.completionAcknowledgedAt
            == Date(timeIntervalSince1970: 1_700_000_000))

        // A chat that completes while it's the open one was never unread.
        let foreground = try await store.createSession(in: project, title: "fg", prompt: "go")
        store.openSessionID = foreground
        await store.awaitOpenSessionSettled()
        await waitFor({
            store.summaries.first { $0.id == foreground }?.disposition == .completed
        }, timeoutMs: 8000)
        #expect(store.summaries.first { $0.id == foreground }?.unseenCompletion == false)
        #expect(store.summaries.first { $0.id == foreground }?.completionAcknowledgedAt
            == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func classifiesTurnDispositionForSidebar() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // The agent's final reply varies by the session title, so one chat ends by
        // asking and the other by reporting done — the heuristic classifier (default
        // intelligence) then drives the sidebar disposition.
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let asking = session.title.contains("ask")
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "", toolNames: [])))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: asking ? "I found two options. Which would you prefer?"
                                 : "Fixed the bug and added a test. All tests pass.",
                    isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let asker = try await store.createSession(in: project, title: "ask-chat", prompt: "go")
        let doer = try await store.createSession(in: project, title: "done-chat", prompt: "go")

        // Status settles to awaitingInput for both; the disposition refines which kind.
        // (Both the turn pipeline and classification are async, so wait generously.)
        await waitFor({
            store.summaries.first { $0.id == asker }?.disposition == .awaitingInput
                && store.summaries.first { $0.id == doer }?.disposition == .completed
        }, timeoutMs: 8000)
        #expect(store.summaries.first { $0.id == asker }?.status == .awaitingInput)
        #expect(store.summaries.first { $0.id == asker }?.disposition == .awaitingInput)
        #expect(store.summaries.first { $0.id == doer }?.status == .awaitingInput)
        #expect(store.summaries.first { $0.id == doer }?.disposition == .completed)
    }

    @Test func markSessionDoneFlipsAwaitingInputToCompleted() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // Every chat ends by asking the user something, so the heuristic classifier lands the
        // turn on `.awaitingInput` — the "stuck on Awaiting Input" state the sidebar's Mark Done
        // action is there to clear.
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "", toolNames: [])))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "I found two options. Which would you prefer?", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let chat = try await store.createSession(in: project, title: "ask-chat", prompt: "go")
        await waitFor({
            store.summaries.first { $0.id == chat }?.disposition == .awaitingInput
        }, timeoutMs: 8000)

        // Marking it done by hand flips the disposition to `.completed` — the row now reads "Done"
        // and drops out of "needs attention" — without leaving `.awaitingInput`.
        await store.markSessionDone(chat)
        #expect(store.summaries.first { $0.id == chat }?.status == .awaitingInput)
        #expect(store.summaries.first { $0.id == chat }?.disposition == .completed)
        #expect(store.summaries.first { $0.id == chat }?.isCompleted == true)
        #expect(store.summaries.first { $0.id == chat }?.needsAttention == false)

        // Re-marking an already-done chat is a harmless no-op.
        await store.markSessionDone(chat)
        #expect(store.summaries.first { $0.id == chat }?.disposition == .completed)
    }

    /// Marking a chat Done is the same "this turn is finished" declaration the classifier makes,
    /// so an autoship-armed chat must ship on it. Without this the row read "Done" while its work
    /// sat unmerged, and since the disposition never flips again there was no later `.completed`
    /// to re-fire autoship — the branch stayed stranded.
    @Test func markSessionDoneShipsAnAutoshipArmedChat() async throws {
        let repo = try await GitTestRepo(controlled: true)  // autoship requires Nucleic Control
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // The agent writes a real file (non-empty footprint — autoship's other precondition) but
        // signs off with a question, so the heuristic classifier lands the turn on `.awaitingInput`
        // and autoship does *not* fire on its own. That's exactly the stuck row Mark Done clears.
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent("work.txt"),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "work.txt", kind: .add)))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "I found two options. Which would you prefer?", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        await store.activateConflictArbitration()  // wires the autoship merge queue
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        #expect(project.isNucleicControlled)

        let chat = try await store.createSession(
            in: project, title: "armed", prompt: "go", useWorktree: true, autoShip: true)
        store.openSessionID = chat
        await store.awaitOpenSessionSettled()
        await waitFor({
            store.summaries.first { $0.id == chat }?.disposition == .awaitingInput
        }, timeoutMs: 8000)
        // Precondition: the turn ended awaiting input, so nothing shipped by itself.
        #expect(autoshipNotes(store.openTranscript).isEmpty)

        // The hand-mark ships it.
        await store.markSessionDone(chat)
        await waitFor({
            self.autoshipNotes(store.openTranscript).contains { $0.contains("merged into main") }
        }, timeoutMs: 8000)
        #expect(autoshipNotes(store.openTranscript).contains { $0.contains("merged into main") })
        #expect(repo.read("work.txt") == "by agent\n")  // the work actually landed on main
        #expect(store.summaries.first { $0.id == chat }?.disposition == .completed)
    }

    /// Mark Done on a chat that isn't idle at `.awaitingInput` is a no-op (`setDisposition`
    /// refines only that state), so it must not enqueue a ship either — an enqueue emits
    /// `.merging` before `performShip` can re-validate and skip, leaving a spurious autoship
    /// note on a chat that never went Done.
    @Test func markSessionDoneOnARunningChatDoesNotShip() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // The agent writes its file, then parks awaiting a follow-up that never comes — the run
        // stays open, so the chat sits `.running` with a shippable footprint.
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend(multiTurn: { e, _, inputs in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent("work.txt"),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "work.txt", kind: .add)))
                for await _ in inputs { break }  // parks here; released by the interrupt below
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .interrupted)))
            })
        }
        await store.activateConflictArbitration()
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let chat = try await store.createSession(
            in: project, title: "busy", prompt: "go", useWorktree: true, autoShip: true)
        store.openSessionID = chat
        await waitFor({ store.summaries.first { $0.id == chat }?.status == .running }, timeoutMs: 8000)

        await store.markSessionDone(chat)
        #expect(store.summaries.first { $0.id == chat }?.disposition != .completed)
        // Give any erroneous enqueue a grace window to surface its "merging…" note.
        await waitFor({ self.autoshipNotes(store.openTranscript).isEmpty == false }, timeoutMs: 1000)
        #expect(autoshipNotes(store.openTranscript).isEmpty)
        await store.interruptSession(chat)  // release the parked run so teardown isn't blocked
    }

    @Test func dashboardCountsProjectsChatsAndMessages() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // One chat that runs a turn (the scripted backend injects "go" as a user turn).
        let sessionID = try await store.createSession(in: project, title: "with-msgs", prompt: "go")
        store.openSessionID = sessionID
        await waitFor { store.summaries.first?.status == .awaitingInput }

        await store.loadDashboard()
        #expect(store.dashboard.projects == 1)
        #expect(store.dashboard.chats == 1)
        #expect(store.dashboard.messages >= 1)         // the injected user turn
        #expect(store.dashboard.activeChats == 1)      // awaitingInput is non-terminal
        #expect(!store.activityByDay.isEmpty)          // at least today has activity

        // Archived chats drop out of both the chats and active counts.
        await store.setSessionArchived(sessionID, true)
        await store.loadDashboard()
        #expect(store.dashboard.chats == 0)
        #expect(store.dashboard.activeChats == 0)
    }

    @Test func activityContributionTalliesMessagesAndTokensByDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let dayA = Date(timeIntervalSince1970: 1_750_000_000)         // some day
        let dayB = cal.date(byAdding: .day, value: 1, to: dayA)!      // the next day
        func event(_ at: Date, _ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(sessionID: SessionID(rawValue: "s"), seq: 0, at: at,
                       backend: .claudeCode, nativeType: nil, kind: kind)
        }
        let chunk = TextChunk(messageID: "m", text: "hi", isPartial: false)
        let usageA = Usage(inputTokens: 10, cachedInputTokens: 90, outputTokens: 20)  // 120
        let usageB = Usage(inputTokens: 5, outputTokens: 5)                            // 10
        let events = [
            event(dayA, .userText(chunk)),
            event(dayA, .userText(chunk)),
            event(dayA, .usage(usageA)),
            // The matching turnCompleted carries a *copy* of the same usage — it must NOT be
            // tallied again, or the day's tokens would double.
            event(dayA, .turnCompleted(TurnCompleted(stopReason: "end_turn", usage: usageA))),
            event(dayB, .userText(chunk)),
            event(dayB, .usage(usageB)),
        ]

        let c = AppStore.activityContribution(events: events, calendar: cal)
        #expect(c.messages == 3)
        #expect(c.tokens == 130)                                  // 120 + 10, no double-count
        let startA = cal.startOfDay(for: dayA)
        let startB = cal.startOfDay(for: dayB)
        #expect(c.messagesByDay[startA] == 2)
        #expect(c.messagesByDay[startB] == 1)
        #expect(c.tokensByDay[startA] == 120)
        #expect(c.tokensByDay[startB] == 10)
    }

    @Test func newChatsInheritDefaults() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        store.defaultModel = "claude-sonnet-4-6"
        store.defaultEffort = "low"
        store.defaultAuto = true
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        _ = await store.newSession(in: project)
        await waitFor { store.openSession != nil }
        #expect(store.openSession?.model == "claude-sonnet-4-6")
        #expect(store.openSession?.effort == "low")
        #expect(store.openSession?.auto == true)
    }

    @Test func switchingChatsPublishesTargetMetadataBeforeTranscriptReload() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let first = try await store.createSession(in: project, title: "first")
        let second = try await store.createSession(in: project, title: "second")

        store.openSessionID = first
        await waitFor { store.openTranscriptReadySessionID == first }
        #expect(store.openTranscriptReadySessionID == first)
        #expect(store.openSession?.id == first)

        // Selection resets transcript readiness synchronously, but the composer's cheap session
        // metadata must switch directly from first → second with no intervening nil placeholder.
        // The reload task cannot run until this main-actor test yields, so these assertions cover
        // the exact first-frame state SwiftUI observes.
        store.openSessionID = second
        #expect(store.openTranscriptReadySessionID == nil)
        #expect(store.openSession?.id == second)
        #expect(store.openSession?.title == "second")

        await waitFor { store.openTranscriptReadySessionID == second }
        #expect(store.openTranscriptReadySessionID == second)
    }

    /// A trailing display refresh is scoped to the chat that armed it. In particular, opening an
    /// Orchestra worker while its supervisor is streaming must not let the supervisor's pending
    /// refresh consume the worker's one-shot `nucleic_ask_supervisor` result — otherwise the
    /// worker's canonical transcript contains the answer while its visible card stays on Waiting.
    @Test func switchingChatsDoesNotStrandTheNewChatsFirstToolResult() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let database = try GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let firstNote = TestGate()
        let secondNote = TestGate()
        let answer = TestGate()
        let finish = TestGate()
        let ask = ToolCall(
            toolCallID: "ask-supervisor",
            name: MCPApprovalServer.qualifiedOrchestraAskSupervisorToolName,
            input: ["question": .string("Which migration should I use?")])
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            ScriptedBackend { emitter, _ in
                emitter.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-\(session.title)", model: "m",
                    cwd: session.worktreePath ?? "", toolNames: [])))
                if session.title == "first" {
                    await firstNote.wait()
                    emitter.emit(.note(NoteEvent(text: "first refresh")))
                    await secondNote.wait()
                    emitter.emit(.note(NoteEvent(text: "trailing refresh")))
                } else {
                    emitter.emit(.toolCallStarted(ask))
                    await answer.wait()
                    emitter.emit(.toolCallCompleted(ask))
                    emitter.emit(.toolResult(ToolResult(
                        toolCallID: ask.toolCallID,
                        content: .string(#"{"ok":true,"answer":"Use the additive migration."}"#),
                        isError: false)))
                }
                await finish.wait()
            }
        }
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let first = try await store.createSession(
            in: project, title: "first", prompt: "go")
        let worker = try await store.createSession(
            in: project, title: "worker", prompt: "go")

        // Let the worker reach its unanswered card in the background before opening the first chat.
        await waitForAsync {
            await store.transcriptEvents(worker, afterSeq: 0)?.events.contains {
                if case .toolCallStarted(let call) = $0.kind { return call.toolCallID == ask.toolCallID }
                return false
            } == true
        }
        store.openSessionID = first
        await waitFor { store.openTranscriptReadySessionID == first }

        // The first note refreshes immediately. The second arrives inside the throttle window and
        // arms the trailing task that used to survive the selection change.
        await firstNote.open()
        await waitFor {
            store.openTranscript.contains {
                if case .note(let note) = $0.kind { return note.text == "first refresh" }
                return false
            }
        }
        await secondNote.open()
        await waitForAsync {
            await store.transcriptEvents(first, afterSeq: 0)?.events.contains {
                if case .note(let note) = $0.kind { return note.text == "trailing refresh" }
                return false
            } == true
        }
        try? await Task.sleep(for: .milliseconds(5))

        store.openSessionID = worker
        await waitFor { store.openTranscriptReadySessionID == worker }
        #expect(!store.openTranscript.contains {
            if case .toolResult(let result) = $0.kind { return result.toolCallID == ask.toolCallID }
            return false
        })

        // This result is the event that changes the Asked supervisor card from Waiting to answered.
        // It must publish even though no later worker event arrives to rescue a missed refresh.
        await answer.open()
        await waitFor {
            store.openTranscript.contains {
                if case .toolResult(let result) = $0.kind { return result.toolCallID == ask.toolCallID }
                return false
            }
        }
        #expect(store.openTranscript.contains {
            if case .toolResult(let result) = $0.kind { return result.toolCallID == ask.toolCallID }
            return false
        })
        await finish.open()
    }

    @Test func worktreelessSessionRunsInRepoRootAndDeletesCleanly() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let id = try await store.createSession(in: project, title: "c", prompt: "", useWorktree: false)
        store.openSessionID = id
        await waitFor { store.openSession != nil }
        // Runs in the main checkout on the chosen branch — no isolated worktree.
        #expect(store.openSession?.worktreePath == repo.root)
        #expect(store.openSession?.branch == "main")

        // Nothing to remove ⇒ deletes without surfacing an error.
        await store.deleteSession(id)
        #expect(store.lastError == nil)
        #expect(store.summaries.contains { $0.id == id } == false)
    }

    @Test func worktreelessSessionDoesNotAutoship() async throws {
        let repo = try await GitTestRepo(controlled: true)  // autoship requires Nucleic Control
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // Each chat writes a file named after its title (distinct files, no merge collision)
        // and reports done, so the heuristic classifier lands the turn on `.completed` with a
        // non-empty footprint — the precondition for autoship to fire.
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            let name = session.title.replacingOccurrences(of: " ", with: "-") + ".txt"
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent(name),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: name, kind: .add)))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "Fixed the bug and added a test. All tests pass.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        await store.activateConflictArbitration()  // wires the autoship merge queue
        // Autoship is Control-gated, so the project must be Nucleic-controlled to ship.
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        #expect(project.isNucleicControlled)

        // The session under test runs directly in the main checkout on `main` — there is no
        // isolated branch to merge (a branch can't merge into itself). Autoship must skip it
        // entirely: no "merging into…" note, no surfaced failure — even though it has a real
        // file footprint that would otherwise be shippable.
        let inPlace = try await store.createSession(
            in: project, title: "in place", prompt: "go", useWorktree: false, autoShip: true)
        store.openSessionID = inPlace
        await store.awaitOpenSessionSettled()
        // Wait until the turn is classified done (so shipIfCompleted has made its decision),
        // then give any erroneous enqueue a grace window to surface its `.merging` note.
        await waitFor({
            store.summaries.first { $0.id == inPlace }?.disposition == .completed
        }, timeoutMs: 8000)
        await waitFor({ self.autoshipNotes(store.openTranscript).isEmpty == false }, timeoutMs: 1000)
        #expect(autoshipNotes(store.openTranscript).isEmpty)
        #expect(store.lastError == nil)

        // Sanity: a worktree session with autoship DOES land and logs a merge note — proof
        // the queue is actually wired in this store, so the skip above is real and not just
        // an unwired no-op.
        let landed = try await store.createSession(
            in: project, title: "landed", prompt: "go", useWorktree: true, autoShip: true)
        store.openSessionID = landed
        await store.awaitOpenSessionSettled()
        await waitFor({
            self.autoshipNotes(store.openTranscript).contains { $0.contains("merged into main") }
        }, timeoutMs: 8000)
        #expect(autoshipNotes(store.openTranscript).contains { $0.contains("merged into main") })
    }

    @Test func erroredRunDoesNotAutoship() async throws {
        let repo = try await GitTestRepo(controlled: true)  // autoship requires Nucleic Control
        defer { repo.cleanup() }
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        // Each chat writes a file and signs off with done-looking prose (so the heuristic
        // classifier lands the turn on `.completed`) — but the run's *outcome* is driven by
        // the title: a chat titled "broken" ends `.errored`, everything else `.completed`.
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            let name = session.title.replacingOccurrences(of: " ", with: "-") + ".txt"
            let errored = session.title.contains("broken")
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (wtPath as NSString).appendingPathComponent(name),
                    atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: name, kind: .add)))
                e.emit(.assistantText(TextChunk(messageID: "a",
                    text: "Fixed the bug and added a test. All tests pass.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: errored ? .errored : .completed)))
            }
        }
        await store.activateConflictArbitration()  // wires the autoship merge queue
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        // The run errored mid-flight even though it left done-looking prose and a real file
        // footprint. Autoship must not fire: half-finished work never lands. The classifier
        // still runs (so the turn is marked done for the sidebar), giving us a settle point;
        // we then allow any erroneous enqueue a grace window to surface its "merging…" note.
        let broken = try await store.createSession(
            in: project, title: "broken", prompt: "go", useWorktree: true, autoShip: true)
        store.openSessionID = broken
        await store.awaitOpenSessionSettled()
        await waitFor({
            store.summaries.first { $0.id == broken }?.disposition == .completed
        }, timeoutMs: 8000)
        await waitFor({ self.autoshipNotes(store.openTranscript).isEmpty == false }, timeoutMs: 1000)
        #expect(autoshipNotes(store.openTranscript).isEmpty)
        #expect(store.lastError == nil)

        // Sanity: an identical chat whose run completes cleanly DOES land — proof the queue is
        // wired in this store, so the skip above is the outcome gate, not an unwired no-op.
        let landed = try await store.createSession(
            in: project, title: "landed", prompt: "go", useWorktree: true, autoShip: true)
        store.openSessionID = landed
        await store.awaitOpenSessionSettled()
        await waitFor({
            self.autoshipNotes(store.openTranscript).contains { $0.contains("merged into main") }
        }, timeoutMs: 8000)
        #expect(autoshipNotes(store.openTranscript).contains { $0.contains("merged into main") })
    }

    @Test func summaryIsCachedAndNotRegeneratedOnReopen() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let counter = CountingIntelligence()
        store.intelligence = counter
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let id = try await store.createSession(in: project, title: "c", prompt: "go")
        store.openSessionID = id
        await waitFor { store.summaries.first?.status == .awaitingInput }
        // Drain all in-flight intelligence work (classification → summary) so the count
        // is stable, then confirm the summary was generated and cached on the session.
        await store.awaitOpenSessionSettled()
        #expect(store.openSession?.summary?.isEmpty == false)  // cached on the session
        let callsAfterRun = counter.calls.get()
        #expect(callsAfterRun >= 1)

        // Switch away and back — the cache is used, no new generation.
        store.openSessionID = nil
        await waitFor { store.openSession == nil }
        store.openSessionID = id
        await store.awaitOpenSessionSettled()
        #expect(!store.openSummary.isEmpty)
        #expect(counter.calls.get() == callsAfterRun)
    }

    @Test func favoriteArchiveDeleteChat() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let id = try await store.createSession(in: project, title: "chat", prompt: "go")
        store.openSessionID = id
        await waitFor { store.summaries.first?.status == .awaitingInput }

        await store.setSessionFavorite(id, true)
        #expect(store.summaries(for: project.id).first?.favorite == true)

        await store.setSessionArchived(id, true)
        #expect(store.summaries(for: project.id).isEmpty)                  // hidden from main list
        #expect(store.archivedSummaries(for: project.id).map(\.id) == [id])
        #expect(store.openSessionID == nil)                               // closed on archive

        await store.setSessionArchived(id, false)
        #expect(store.summaries(for: project.id).map(\.id) == [id])

        await store.deleteSession(id)
        #expect(store.summaries.isEmpty)
    }

    @Test func deleteProjectCascadesSessionsAndWorktrees() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let sessionID = try await store.createSession(in: project, title: "doomed", prompt: "go")
        store.openSessionID = sessionID
        await waitFor { store.summaries.first?.status == .awaitingInput }
        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/doomed")
        #expect(FileManager.default.fileExists(atPath: wtPath))

        await store.deleteProject(project.id)

        #expect(store.projects.isEmpty)
        #expect(store.summaries.isEmpty)
        #expect(store.openSessionID == nil)
        #expect(!FileManager.default.fileExists(atPath: wtPath))  // worktree removed
        // Branch gone too.
        let branch = try await repo.run(["rev-parse", "--verify", "--quiet", "refs/heads/nucleic/doomed"])
        #expect(!branch.ok)
    }

    @Test func discardRemovesSessionAndWorktree() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!

        let sessionID = try await store.createSession(in: project, title: "scrap", prompt: "go")
        store.openSessionID = sessionID
        await waitFor { store.summaries.first?.status == .awaitingInput }
        let wtPath = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/scrap")
        #expect(FileManager.default.fileExists(atPath: wtPath))

        await store.discardOpenSession()

        #expect(store.summaries.isEmpty)
        #expect(store.openSessionID == nil)
        #expect(!FileManager.default.fileExists(atPath: wtPath))
    }

    // MARK: - Auto-archive

    /// A store whose clock can be advanced, and whose scripted agent ends each turn
    /// with a reply that the heuristic classifier reads as "done" — unless the chat's
    /// title starts with "asking", in which case the reply ends on a question (so its
    /// disposition lands on `.awaitingInput`).
    private func makeArchiveStore(repo: GitTestRepo, clock: LockedBox<Date>) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { clock.get() }
        ) { session in
            let asking = session.title.hasPrefix("asking")
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m",
                    cwd: session.worktreePath ?? "", toolNames: [])))
                e.emit(.assistantText(TextChunk(
                    messageID: "a",
                    text: asking ? "Want me to proceed?" : "All done.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    @Test func isCompletedDistinguishesDoneFromAwaiting() {
        func summary(_ status: SessionStatus, _ disposition: TurnDisposition? = nil) -> SessionSummary {
            let session = Session(
                id: .generate(), projectID: .generate(), backend: .claudeCode,
                title: "t", status: status, transcriptPath: "/tmp/t",
                lastTurnDisposition: disposition,
                createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
            return SessionSummary(session, pendingApprovalCount: 0)
        }
        #expect(summary(.finished).isCompleted)
        #expect(summary(.awaitingInput, .completed).isCompleted)
        // Awaiting the user (asking, or not yet classified) is NOT "done".
        #expect(!summary(.awaitingInput, .awaitingInput).isCompleted)
        #expect(!summary(.awaitingInput, nil).isCompleted)
        #expect(!summary(.running).isCompleted)
        #expect(!summary(.awaitingApproval).isCompleted)
        #expect(!summary(.interrupted).isCompleted)
        #expect(!summary(.error).isCompleted)
        #expect(!summary(.idle).isCompleted)
        #expect(!summary(.provisioning).isCompleted)
    }

    @Test func collapsedProjectsKeepWorkingChatsVisible() {
        func summary(_ title: String, _ status: SessionStatus,
                     _ disposition: TurnDisposition? = nil) -> SessionSummary {
            let session = Session(
                id: .generate(), projectID: .generate(), backend: .claudeCode,
                title: title, status: status, transcriptPath: "/tmp/t",
                lastTurnDisposition: disposition,
                createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
            return SessionSummary(session, pendingApprovalCount: 0)
        }
        func titles(_ rows: [SessionSummary]) -> [String] { rows.map(\.title) }

        // Nothing working: a plain top-N fold.
        let quiet = [
            summary("a", .awaitingInput, .completed), summary("b", .finished),
            summary("c", .idle), summary("d", .finished), summary("e", .interrupted),
        ]
        #expect(titles(AppStore.sidebarCollapsedRows(quiet, limit: 3)) == ["a", "b", "c"])
        // Fewer chats than the limit: everything stays.
        #expect(titles(AppStore.sidebarCollapsedRows(Array(quiet.prefix(2)), limit: 3)) == ["a", "b"])

        // A chat whose agent is mid-turn is never folded away, however far down it sorts —
        // and it keeps its place in the order rather than jumping to the top.
        let busy = [
            summary("a", .awaitingInput, .completed), summary("b", .finished),
            summary("c", .idle), summary("d", .finished),
            summary("e", .running), summary("f", .finished),
            summary("g", .awaitingApproval), summary("h", .provisioning),
        ]
        #expect(titles(AppStore.sidebarCollapsedRows(busy, limit: 3))
                == ["a", "b", "c", "e", "g", "h"])

        // Waiting on the user is not "working": an unanswered question below the fold still
        // folds (the project header's own attention markers cover it).
        let asking = [
            summary("a", .finished), summary("b", .finished), summary("c", .finished),
            summary("d", .awaitingInput, .awaitingInput), summary("e", .error),
        ]
        #expect(titles(AppStore.sidebarCollapsedRows(asking, limit: 3)) == ["a", "b", "c"])
    }

    @Test func workerCuesAreMutedInFavourOfTheParent() {
        func summary(spawnedBySessionID: SessionID?) -> SessionSummary {
            let session = Session(
                id: .generate(), projectID: .generate(), backend: .claudeCode,
                title: "t", status: .finished,
                spawnedBySessionID: spawnedBySessionID,
                rootSpawnedBySessionID: spawnedBySessionID,
                transcriptPath: "/tmp/t",
                createdAt: Date(timeIntervalSince1970: 0),
                updatedAt: Date(timeIntervalSince1970: 0))
            return SessionSummary(session, pendingApprovalCount: 0)
        }

        #expect(AppStore.announcesCue(for: summary(spawnedBySessionID: nil)))
        #expect(!AppStore.announcesCue(for: summary(spawnedBySessionID: .generate())))
    }

    @Test func needsAttentionFlagsChatsBlockedOnTheUser() {
        func summary(_ status: SessionStatus, disposition: TurnDisposition? = nil,
                     approvals: Int = 0, autoShipFailed: Bool = false,
                     autoShipConflict: Bool = false) -> SessionSummary {
            let session = Session(
                id: .generate(), projectID: .generate(), backend: .claudeCode,
                title: "t", status: status, transcriptPath: "/tmp/t",
                autoShipFailed: autoShipFailed, autoShipConflict: autoShipConflict,
                lastTurnDisposition: disposition,
                createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
            return SessionSummary(session, pendingApprovalCount: approvals)
        }
        // Blocked on a decision, or asking the user something (incl. not-yet-classified).
        #expect(summary(.awaitingApproval).needsAttention)
        #expect(summary(.awaitingInput, disposition: .awaitingInput).needsAttention)
        #expect(summary(.awaitingInput, disposition: nil).needsAttention)
        #expect(summary(.idle, approvals: 1).needsAttention)
        // Autoship stalled (hard failure, or armed-but-conflicted) needs a hand.
        #expect(summary(.running, autoShipFailed: true).needsAttention)
        #expect(summary(.running, autoShipConflict: true).needsAttention)
        // A chat that simply finished its work is NOT "needs attention" (unread, not blocked).
        #expect(!summary(.awaitingInput, disposition: .completed).needsAttention)
        #expect(!summary(.finished).needsAttention)
        #expect(!summary(.running).needsAttention)
        #expect(!summary(.idle).needsAttention)
        #expect(!summary(.provisioning).needsAttention)
    }

    @Test func autoArchiveSweepArchivesCompletedIdleChats() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let store = makeArchiveStore(repo: repo, clock: clock)
        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")!
        let pid = project.id

        let done = try await store.createSession(in: project, title: "done", prompt: "go")
        let open = try await store.createSession(in: project, title: "done-open", prompt: "go")
        let fav = try await store.createSession(in: project, title: "done-fav", prompt: "go")
        let asking = try await store.createSession(in: project, title: "asking", prompt: "go")

        func disposition(_ id: SessionID) -> TurnDisposition? {
            store.summaries.first { $0.id == id }?.disposition
        }
        // Let every turn finish and be classified before we judge idleness.
        await waitFor {
            disposition(done) == .completed && disposition(open) == .completed
                && disposition(fav) == .completed && disposition(asking) == .awaitingInput
        }
        #expect(disposition(asking) == .awaitingInput)

        await store.setSessionFavorite(fav, true)
        store.openSessionID = open

        // "Never" (nil interval) archives nothing, even after a long idle.
        store.autoArchiveIdleInterval = nil
        clock.set(clock.get().addingTimeInterval(60 * 60))
        await store.sweepAutoArchive()
        #expect(store.summaries(for: pid).count == 4)
        #expect(store.archivedSummaries(for: pid).isEmpty)

        // 30-minute policy: only the plain completed-and-idle chat is archived; the
        // favorite, the open chat, and the one still asking a question are spared.
        store.autoArchiveIdleInterval = 30 * 60
        await store.sweepAutoArchive()

        #expect(store.archivedSummaries(for: pid).map(\.id) == [done])
        #expect(Set(store.summaries(for: pid).map(\.id)) == Set([open, fav, asking]))
    }
}
