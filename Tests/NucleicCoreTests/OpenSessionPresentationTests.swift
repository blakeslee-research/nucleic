import Foundation
import HydrangeaMesh
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Observation
import Testing

@testable import NucleicCore

/// The detail view's presentation snapshot (`AppStore+OpenSessionPresentation.swift`): what is in
/// it, what is deliberately not, and that its equality — the gate that decides whether a fold
/// invalidates the detail view — covers exactly the fields the open chat draws or acts on.
///
/// The first suite folds real rows through `NucleicProjectionFold` and derives through the
/// snapshot's pure initialiser, so it needs no store. The second is the store-level half: the
/// assignment counts across real publications, and a selection change.
@MainActor
@Suite("Open session presentation snapshot")
struct OpenSessionPresentationTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let local = "mac-local"
    private let owner = "peer-host"

    // MARK: Fixtures

    /// One wire summary with every knob the tests turn. Defaults are a quiet running chat.
    private func wire(
        _ id: String,
        title: String = "chat",
        status: SessionStatus = .running,
        disposition: TurnDisposition? = nil,
        lastSeq: UInt64 = 10,
        updatedAt: Date? = nil,
        contextInputTokens: Int? = nil,
        pendingApprovals: Int = 0,
        pendingQuestions: Int? = nil,
        parent: String? = nil,
        facet: NucleicSessionFacet? = nil,
        createdAt: Date? = nil
    ) -> HydrangeaProtocol.SessionSummary {
        HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "Demo",
            backend: .claudeCode, status: status, disposition: disposition, title: title,
            branch: "nucleic/x", lastSeq: lastSeq, diffStat: nil,
            pendingApprovalCount: pendingApprovals, pendingQuestionCount: pendingQuestions,
            contextInputTokens: contextInputTokens, updatedAt: updatedAt ?? t0,
            workerParentSessionID: parent.map(SessionID.init(rawValue:)),
            workerRootSessionID: parent.map(SessionID.init(rawValue:)),
            createdAt: createdAt ?? t0,
            appFacets: NucleicFacetCodec.setting(
                facet ?? NucleicSessionFacet(orchestra: parent == nil),
                namespace: NucleicFacetNamespace.session))
    }

    /// A supervisor with two workers, and an unrelated supervisor with one.
    private func sessions(
        root: HydrangeaProtocol.SessionSummary? = nil,
        w0: HydrangeaProtocol.SessionSummary? = nil,
        w1: HydrangeaProtocol.SessionSummary? = nil,
        other: HydrangeaProtocol.SessionSummary? = nil,
        extra: [HydrangeaProtocol.SessionSummary] = []
    ) -> [HydrangeaProtocol.SessionSummary] {
        [
            root ?? wire("root", title: "supervisor"),
            w0 ?? wire("w0", title: "worker zero", parent: "root"),
            w1 ?? wire("w1", title: "worker one", parent: "root"),
            other ?? wire("other", title: "someone else"),
            wire("ow0", title: "other worker", parent: "other"),
        ] + extra
    }

    private func approval(_ id: String, session: String) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(rawValue: id), sessionID: SessionID(rawValue: session),
            toolCallID: "call-\(id)", toolName: "Bash", input: .object([:]), title: id,
            risk: .execute, createdAt: t0)
    }

    /// Folds `summaries` as one ready peer's mirror — the origin the detail view's peer-card
    /// reads exist for — with an optional worker-token tally and approval buckets.
    private func fold(
        _ summaries: [HydrangeaProtocol.SessionSummary],
        tallies: [NucleicProjectionSessionKey: Int]? = nil,
        approvals: [(request: ApprovalRequest, subscription: String)] = []
    ) async -> NucleicProjection {
        let store = HydrangeaProjectionStore()
        let connection = await store.connect(
            hostID: owner, hostLabel: "Peer Mac",
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [],
                canServeTreeApprovals: true, canServeUnifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.setPeerFacets(
            NucleicFacetCodec.setting(
                NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
            for: owner, connection: connection)
        await store.replaceSessions(summaries, for: owner, connection: connection)
        for item in approvals {
            await store.upsertApproval(
                item.request, for: SessionID(rawValue: item.subscription), hostID: owner,
                connection: connection)
        }
        return NucleicProjectionFold.fold(
            rows: await store.snapshot(), localHostID: local, workerTokenTallies: tallies)
    }

    private func key(_ id: String) -> NucleicProjectionSessionKey {
        NucleicProjectionSessionKey(hostID: owner, sessionID: SessionID(rawValue: id))
    }

    private func presentation(_ projection: NucleicProjection, _ id: String) throws
        -> OpenSessionPresentation
    {
        let open = try #require(projection.openSessions[key(id)])
        return OpenSessionPresentation(
            sessionID: SessionID(rawValue: id), remoteHostID: owner, open: open,
            projection: projection, localHostID: local)
    }

    private func workers(_ projection: NucleicProjection, _ id: String) throws -> OpenSessionWorkers {
        let open = try #require(projection.openSessions[key(id)])
        return OpenSessionWorkers(
            sessionID: SessionID(rawValue: id), remoteHostID: owner, open: open,
            projection: projection, localHostID: local)
    }

    // MARK: Prose-only events leave the snapshot alone

    @Test("a prose-only event on the open chat — lastSeq, updatedAt, context tokens — leaves both snapshots equal")
    func proseOnlyEventOnTheOpenChat() async throws {
        let before = await fold(sessions())
        let after = await fold(sessions(
            root: wire(
                "root", title: "supervisor", lastSeq: 9_000,
                updatedAt: t0.addingTimeInterval(3_600), contextInputTokens: 123_456)))

        // The fold output really did advance...
        #expect(before != after)
        #expect(before.sessionRows != after.sessionRows)
        // ...and what the detail view draws did not.
        #expect(try presentation(before, "root") == presentation(after, "root"))
        #expect(try workers(before, "root") == workers(after, "root"))
    }

    @Test("a streamed turn — hundreds of events — is the same snapshot throughout")
    func streamedTurnKeepsOneSnapshot() async throws {
        let first = try presentation(await fold(sessions()), "root")
        for event in stride(from: 1, through: 120, by: 7) {
            let next = await fold(sessions(
                root: wire(
                    "root", title: "supervisor", lastSeq: UInt64(10 + event),
                    updatedAt: t0.addingTimeInterval(Double(event)),
                    contextInputTokens: 1_000 * event)))
            #expect(try presentation(next, "root") == first, "event \(event) moved the snapshot")
        }
    }

    @Test("a worker streaming prose leaves the detail snapshot alone but moves the Workers panel's tree")
    func workerProseOnlyEvent() async throws {
        let before = await fold(sessions())
        let after = await fold(sessions(
            w0: wire(
                "w0", title: "worker zero", lastSeq: 500,
                updatedAt: t0.addingTimeInterval(30), contextInputTokens: 9_999,
                parent: "root")))

        #expect(try presentation(before, "root") == presentation(after, "root"),
                "the detail view draws a worker's run state, not its last activity")
        #expect(try workers(before, "root") != workers(after, "root"),
                "the Workers panel draws a worker's updatedAt")
    }

    @Test("an unchanged re-fold is equal in both snapshots")
    func refoldIsEqual() async throws {
        let a = await fold(sessions())
        let b = await fold(sessions())
        #expect(try presentation(a, "root") == presentation(b, "root"))
        #expect(try workers(a, "root") == workers(b, "root"))
    }

    // MARK: Meaningful changes of the open chat move the presentation

    @Test("each field the detail view draws moves the presentation")
    func everyDrawnChangeMovesIt() async throws {
        let base = try presentation(await fold(sessions()), "root")

        func changed(_ what: String, _ root: HydrangeaProtocol.SessionSummary) async throws {
            let moved = try presentation(await fold(sessions(root: root)), "root")
            #expect(moved != base, "\(what) must move the presentation")
        }

        try await changed("a status change", wire("root", title: "supervisor", status: .awaitingApproval))
        try await changed(
            "a disposition change",
            wire("root", title: "supervisor", status: .awaitingInput, disposition: .waitingBackground))
        try await changed("a title change", wire("root", title: "renamed"))
        try await changed("an approval count", wire("root", title: "supervisor", pendingApprovals: 1))
        try await changed("a question count", wire("root", title: "supervisor", pendingQuestions: 2))
        try await changed(
            "a pull request", wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(
                    orchestra: true, pullRequest: NucleicPullRequestFacet(number: 412))))
        try await changed(
            "a pull-request base", wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(orchestra: true, pullRequestBase: "release")))
        try await changed(
            "the lock queue", wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(
                    orchestra: true, waitingForAccess: true,
                    lockWait: NucleicLockWaitFacet(files: ["a.swift"], holders: ["other"], sinceMs: 1)
                )))
        try await changed(
            "autoship failing", wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(orchestra: true, autoShipFailed: true)))
        try await changed(
            "autoship enabled", wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(orchestra: true, autoShip: true)))
    }

    @Test("a worker's run state, a spawned worker and a token tally move the presentation")
    func workerChangesMoveIt() async throws {
        let base = try presentation(await fold(sessions()), "root")
        #expect(base.workerCount == 2)
        #expect(base.workerRunStates[SessionID(rawValue: "w0")] == .running)

        let finished = try presentation(
            await fold(sessions(w0: wire(
                "w0", title: "worker zero", status: .finished, disposition: .completed,
                parent: "root"))),
            "root")
        #expect(finished != base)
        #expect(finished.workerRunStates[SessionID(rawValue: "w0")] == .done)
        #expect(finished.currentWaveProgress != base.currentWaveProgress)

        let blocked = try presentation(
            await fold(sessions(w1: wire(
                "w1", title: "worker one", status: .awaitingApproval, pendingApprovals: 1,
                parent: "root"))),
            "root")
        #expect(blocked != base, "a worker asking for approval is a change the card draws")

        let spawned = try presentation(
            await fold(sessions(extra: [wire("w2", title: "late", parent: "root")])), "root")
        #expect(spawned != base)
        #expect(spawned.workerCount == 3)

        let spent = try presentation(
            await fold(sessions(), tallies: [key("w0"): 4_000, key("w1"): 1_000]), "root")
        #expect(spent != base, "the header's worker token readout is drawn")
        #expect(spent.workerTokenRollup?.tokens == 5_000)
    }

    @Test("a presented request raised by a worker names the worker")
    func presentedApprovalNamesTheWorker() async throws {
        let request = approval("ap1", session: "w0")
        let projection = await fold(sessions(), approvals: [(request, "root")])
        let open = try presentation(projection, "root")
        #expect(open.workerTitleByApprovalID[request.id] == "worker zero")

        let plain = try presentation(await fold(sessions()), "root")
        #expect(plain.workerTitleByApprovalID.isEmpty)
        #expect(open != plain)
    }

    // MARK: Another chat does not

    @Test("a change on an unrelated chat — or its workers — leaves both snapshots equal")
    func unrelatedChatDoesNotMoveThem() async throws {
        let before = await fold(sessions())
        let after = await fold(sessions(
            other: wire(
                "other", title: "renamed elsewhere", status: .awaitingApproval, pendingApprovals: 3)))
        #expect(before != after)
        #expect(try presentation(before, "root") == presentation(after, "root"))
        #expect(try workers(before, "root") == workers(after, "root"))
        // ...while the chat that did change reads as changed.
        #expect(try presentation(before, "other") != presentation(after, "other"))
    }

    // MARK: A worker's parent

    @Test("an open worker carries its parent; the parent's streaming does not move it, its title does")
    func workerParentLookup() async throws {
        let base = await fold(sessions())
        let open = try presentation(base, "w0")
        #expect(open.workerParent?.summary.id == SessionID(rawValue: "root"))
        #expect(open.workerParent?.summary.title == "supervisor")
        #expect(try presentation(base, "root").workerParent == nil)

        let streamed = await fold(sessions(
            root: wire(
                "root", title: "supervisor", lastSeq: 700, updatedAt: t0.addingTimeInterval(60))))
        #expect(try presentation(streamed, "w0") == open)

        let renamed = await fold(sessions(root: wire("root", title: "renamed supervisor")))
        #expect(try presentation(renamed, "w0") != open)
        #expect(try presentation(renamed, "w0").workerParent?.summary.title == "renamed supervisor")
    }

    @Test("the Workers panel's lineage parent is set only when the open chat is one of the workers")
    func lineageParent() async throws {
        let base = await fold(sessions())
        let worker = try workers(base, "w0")
        #expect(worker.tree?.requestedSession == key("w0"))
        #expect(worker.tree?.anchorSession == key("root"))
        #expect(worker.lineageParent?.summary.id == SessionID(rawValue: "root"))
        #expect(try workers(base, "root").lineageParent == nil)

        let streamed = await fold(sessions(
            root: wire(
                "root", title: "supervisor", lastSeq: 700, updatedAt: t0.addingTimeInterval(60))))
        #expect(try workers(streamed, "w0").lineageParent == worker.lineageParent,
                "the back bar draws the root's title, not its activity")
    }

    // MARK: Accessors

    @Test("the published lock wait: the detailed facet, else the generic card for a bare flag, else none")
    func publishedLockWait() async throws {
        let detailed = NucleicLockWaitFacet(files: ["a.swift"], holders: ["peer chat"], sinceMs: 5)
        let withFacet = try presentation(
            await fold(sessions(root: wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(
                    orchestra: true, waitingForAccess: true, lockWait: detailed)))),
            "root")
        #expect(withFacet.publishedLockWait == detailed)

        let flagOnly = try presentation(
            await fold(sessions(root: wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(orchestra: true, waitingForAccess: true)))),
            "root")
        #expect(flagOnly.publishedLockWait == NucleicLockWaitFacet(files: [], holders: [], sinceMs: 0))

        let quiet = try presentation(await fold(sessions()), "root")
        #expect(quiet.publishedLockWait == nil)
        #expect(OpenSessionPresentation(sessionID: nil, remoteHostID: nil).publishedLockWait == nil)
    }

    @Test("a published pull request answers only for the chat that owns it")
    func publishedPullRequest() async throws {
        let pr = NucleicPullRequestFacet(number: 77, state: "open")
        let open = try presentation(
            await fold(sessions(root: wire(
                "root", title: "supervisor",
                facet: NucleicSessionFacet(orchestra: true, pullRequest: pr)))),
            "root")
        #expect(open.publishedPullRequest(for: SessionID(rawValue: "root")) == pr)
        #expect(open.publishedPullRequest(for: SessionID(rawValue: "another")) == nil)
    }

    @Test("monitoring is the awaiting-input / waiting-background pair")
    func monitoring() async throws {
        let watching = try presentation(
            await fold(sessions(root: wire(
                "root", title: "supervisor", status: .awaitingInput, disposition: .waitingBackground))),
            "root")
        #expect(watching.isMonitoring)
        let running = try presentation(await fold(sessions()), "root")
        #expect(!running.isMonitoring)
    }

    @Test("the absent snapshot reads as no row, and only matches its own chat")
    func absentSnapshot() {
        let absent = OpenSessionPresentation(
            sessionID: SessionID(rawValue: "root"), remoteHostID: nil)
        #expect(!absent.isProjected)
        #expect(absent.workerCount == 0)
        #expect(absent.currentWaveProgress == nil)
        #expect(absent.isFor(sessionID: SessionID(rawValue: "root"), remoteHostID: nil))
        #expect(!absent.isFor(sessionID: SessionID(rawValue: "root"), remoteHostID: "peer"))
        #expect(!absent.isFor(sessionID: SessionID(rawValue: "other"), remoteHostID: nil))
        #expect(!absent.isFor(sessionID: nil, remoteHostID: nil))
        #expect(OpenSessionPresentation.empty.isFor(sessionID: nil, remoteHostID: nil))
        #expect(absent != OpenSessionPresentation.empty)
    }

    // MARK: The field list is pinned

    /// The compared fields, written out. Adding a stored property to `OpenSessionPresentation`
    /// fails the Mirror test below until it is listed here *and* in `==`.
    private static let documentedCompared: Set<String> = [
        "sessionID", "remoteHostID", "key", "projectID", "title", "status", "disposition",
        "pendingApprovalCount", "pendingQuestionCount", "workerApprovalCount",
        "workerQuestionCount", "workerAttentionCount", "isAutoShipEnabled", "autoShipFailed",
        "autoShipConflict", "lastEventWasAutoship", "waitingForAccess", "lockWait", "pullRequest",
        "pullRequestBase", "projectShipBase", "projectNvrsionActive", "contextSwitchOffer",
        "projectMisroute", "autoshipPRSuggestion", "workerCount", "workerTokenRollup",
        "currentWaveProgress", "workerRunStates", "workerTitleByApprovalID", "workerParent",
    ]

    @Test("the snapshot's stored properties are exactly the documented compared list")
    func storedPropertiesMatchTheDocumentedList() async throws {
        let sample = try presentation(await fold(sessions()), "root")
        let stored = Set(Mirror(reflecting: sample).children.compactMap(\.label))
        #expect(stored == Self.documentedCompared)
        #expect(Set(OpenSessionPresentation.comparedFields) == Self.documentedCompared)
        #expect(OpenSessionPresentation.comparedFields.count == Self.documentedCompared.count,
                "no field is listed twice")
        // No per-event field leaks into the snapshot under another name.
        for forbidden in [
            "lastSeq", "updatedAt", "contextInputTokens", "queuedMessage", "queuedMessages",
            "events", "row", "projection", "diffStat",
        ] {
            #expect(!stored.contains(forbidden), "\(forbidden) must not be in the open snapshot")
        }
    }

    @Test("every compared field participates in ==")
    func everyComparedFieldChangesEquality() async throws {
        let projection = await fold(sessions())
        let base = try presentation(projection, "root")
        let rolled = NucleicWorkerTokenRollup(workers: 9, tokens: 9)
        let workerRow = try #require(projection.sessionRow(key("w0")))
        let parent = SidebarParentLink(
            summary: NucleicCore.SessionSummary(row: workerRow, localHostID: local))
        let mutations: [(String, (inout OpenSessionPresentation) -> Void)] = [
            ("sessionID", { $0.sessionID = SessionID(rawValue: "x") }),
            ("remoteHostID", { $0.remoteHostID = "elsewhere" }),
            ("key", { $0.key = nil }),
            ("projectID", { $0.projectID = ProjectID(rawValue: "p2") }),
            ("title", { $0.title = "t" }),
            ("status", { $0.status = .error }),
            ("disposition", { $0.disposition = .completed }),
            ("pendingApprovalCount", { $0.pendingApprovalCount += 1 }),
            ("pendingQuestionCount", { $0.pendingQuestionCount = 4 }),
            ("workerApprovalCount", { $0.workerApprovalCount += 1 }),
            ("workerQuestionCount", { $0.workerQuestionCount = 4 }),
            ("workerAttentionCount", { $0.workerAttentionCount += 1 }),
            ("isAutoShipEnabled", { $0.isAutoShipEnabled.toggle() }),
            ("autoShipFailed", { $0.autoShipFailed.toggle() }),
            ("autoShipConflict", { $0.autoShipConflict.toggle() }),
            ("lastEventWasAutoship", { $0.lastEventWasAutoship.toggle() }),
            ("waitingForAccess", { $0.waitingForAccess = true }),
            ("lockWait", { $0.lockWait = NucleicLockWaitFacet(files: [], holders: [], sinceMs: 1) }),
            ("pullRequest", { $0.pullRequest = NucleicPullRequestFacet(number: 1) }),
            ("pullRequestBase", { $0.pullRequestBase = "b" }),
            ("projectShipBase", { $0.projectShipBase = "b" }),
            ("projectNvrsionActive", { $0.projectNvrsionActive = true }),
            ("contextSwitchOffer", { $0.contextSwitchOffer = nil }),
            ("projectMisroute", { $0.projectMisroute = nil }),
            ("autoshipPRSuggestion", { $0.autoshipPRSuggestion = nil }),
            ("workerCount", { $0.workerCount += 1 }),
            ("workerTokenRollup", { $0.workerTokenRollup = rolled }),
            ("currentWaveProgress", { $0.currentWaveProgress = nil }),
            ("workerRunStates", { $0.workerRunStates[SessionID(rawValue: "w9")] = .failed }),
            ("workerTitleByApprovalID", { $0.workerTitleByApprovalID[ApprovalID(rawValue: "z")] = "w" }),
            ("workerParent", { $0.workerParent = parent }),
        ]
        // The facet-shaped fields start non-nil in some fixtures and nil here, so a mutation to
        // nil would be a no-op; those three are exercised by the first test and by `changed(_:_:)`.
        let nilBased: Set<String> = ["contextSwitchOffer", "projectMisroute", "autoshipPRSuggestion"]
        var covered: Set<String> = []
        for (name, mutate) in mutations where !nilBased.contains(name) {
            var copy = base
            mutate(&copy)
            #expect(copy != base, "\(name) must participate in ==")
            covered.insert(name)
        }
        #expect(covered.union(nilBased) == Self.documentedCompared,
                "every documented field has a mutation")
    }
}

// MARK: - The store, across real publications

/// `projectionPublish` derives `openSessionPresentation` / `openSessionWorkers` beside `projection`
/// and assigns each only when it differs; a selection change re-derives. The snapshot's own
/// equality is pinned in `OpenSessionPresentationTests`.
@MainActor
@Suite("AppStore open session presentation publication", .serialized, .isolatedContainerSettings)
struct AppStoreOpenSessionPresentationPublicationTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// Set by an `onChange` closure, which is `@Sendable`.
    private final class Fired: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func fire() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func makeStore() -> AppStore {
        let transcriptsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-session-presentation-\(UUID().uuidString)", isDirectory: true)
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: transcriptsDir, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        store.projectionLocalReady = true
        return store
    }

    private func session(
        _ id: String, title: String = "chat", status: SessionStatus = .running,
        lastSeq: UInt64 = 1, updatedAt: Date? = nil, pendingApprovals: Int = 0,
        parent: String? = nil
    ) -> HydrangeaProtocol.SessionSummary {
        HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "peer-project",
            projectName: "Peer Project", backend: .claudeCode, status: status, title: title,
            branch: "nucleic/peer", lastSeq: lastSeq, diffStat: nil,
            pendingApprovalCount: pendingApprovals, updatedAt: updatedAt ?? t0,
            workerParentSessionID: parent.map(SessionID.init(rawValue:)),
            workerRootSessionID: parent.map(SessionID.init(rawValue:)), createdAt: t0,
            appFacets: NucleicFacetCodec.setting(
                NucleicSessionFacet(orchestra: parent == nil),
                namespace: NucleicFacetNamespace.session))
    }

    /// Two supervisors on this Mac's own loopback host, one with two workers — so the chat open
    /// resolves through the local read key, as a real local chat does. The loopback is bound
    /// first: opening a local chat binds it anyway (`projectionOpenLocalContent`), and a binding
    /// that lands after the fixture is seeded would replace the host's rows and its connection.
    @discardableResult
    private func connect(_ store: AppStore) async -> HydrangeaProjectionConnectionID {
        guard let binding = await store.projectionLocalBinding() else {
            Issue.record("the loopback did not bind")
            return await store.projectionStore.connect(
                hostID: "unbound", hostLabel: "unbound",
                capabilities: WireCapabilities(
                    canModifyToolInput: false, allowAlwaysScopes: [],
                    canServeTreeApprovals: true, canServeUnifiedProjection: true),
                connectivity: .connected(transport: .lan))
        }
        let hostID = binding.hostID
        let connection = binding.connection
        await store.projectionStore.replaceSessions(
            [
                session("root", title: "supervisor"),
                session("w0", title: "worker zero", parent: "root"),
                session("w1", title: "worker one", parent: "root"),
                session("other", title: "someone else"),
            ], for: hostID, connection: connection)
        return connection
    }

    private func waitUntil(
        _ what: String, timeout: Duration = .seconds(10), _ condition: () async -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    /// Opens `id` and waits for the selection change's re-derivation to land.
    private func open(_ store: AppStore, _ id: String) async {
        let before = store.openSessionPresentationAssignments
        store.openSessionID = SessionID(rawValue: id)
        await waitUntil("the snapshot to follow the selection") {
            store.openSessionPresentationAssignments > before
                && store.openSessionPresentationStorage.sessionID == SessionID(rawValue: id)
        }
    }

    @Test("opening a chat derives its snapshot from the projection")
    func openingDerivesTheSnapshot() async throws {
        let store = makeStore()
        await connect(store)
        await store.projectionPublish()
        await open(store, "root")

        let snapshot = store.openSessionPresentation
        #expect(snapshot.isProjected)
        #expect(snapshot.sessionID == SessionID(rawValue: "root"))
        #expect(snapshot.title == "supervisor")
        #expect(snapshot.workerCount == 2)
        #expect(snapshot.key == store.openProjection?.key)
        #expect(store.openSessionWorkers.tree?.workers.count == 2)
    }

    @Test("a transcript batch advances the projection and assigns neither open-chat value")
    func proseOnlyBatchAssignsNothing() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        await open(store, "root")
        let hostID = store.projectionLocalHostID

        let snapshot = store.openSessionPresentation
        let assignments = store.openSessionPresentationAssignments
        let workerAssignments = store.openSessionWorkersAssignments
        let folds = store.projectionFoldCount
        let projectionFired = Fired()
        let snapshotFired = Fired()
        withObservationTracking { _ = store.projection } onChange: { projectionFired.fire() }
        withObservationTracking { _ = store.openSessionPresentation } onChange: { snapshotFired.fire() }

        // A streamed batch on the open chat: lastSeq and updatedAt move on every event; nothing
        // the detail view draws does.
        for event in 1...25 {
            await store.projectionStore.upsertSession(
                session(
                    "root", title: "supervisor", lastSeq: UInt64(1 + event),
                    updatedAt: t0.addingTimeInterval(Double(event))),
                for: hostID, connection: connection)
            await store.projectionPublish()
        }

        #expect(store.projectionFoldCount == folds + 25, "projection advanced on every event")
        #expect(projectionFired.isSet, "the contrast: observers of `projection` are invalidated")
        #expect(store.openSessionPresentationAssignments == assignments)
        #expect(store.openSessionWorkersAssignments == workerAssignments)
        #expect(!snapshotFired.isSet, "no observer of the snapshot was invalidated")
        #expect(store.openSessionPresentation == snapshot)
    }

    @Test("a worker's prose leaves the detail snapshot alone and assigns the Workers panel's tree")
    func workerProseOnlyBatch() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        await open(store, "root")
        let hostID = store.projectionLocalHostID

        let assignments = store.openSessionPresentationAssignments
        let workerAssignments = store.openSessionWorkersAssignments
        let detailFired = Fired()
        let panelFired = Fired()
        withObservationTracking { _ = store.openSessionPresentation } onChange: { detailFired.fire() }
        withObservationTracking { _ = store.openSessionWorkers } onChange: { panelFired.fire() }

        await store.projectionStore.upsertSession(
            session(
                "w0", title: "worker zero", lastSeq: 40, updatedAt: t0.addingTimeInterval(30),
                parent: "root"),
            for: hostID, connection: connection)
        await store.projectionPublish()

        #expect(store.openSessionPresentationAssignments == assignments)
        #expect(!detailFired.isSet)
        #expect(store.openSessionWorkersAssignments == workerAssignments + 1)
        #expect(panelFired.isSet, "the panel draws a worker's last activity")
    }

    @Test("a status, approval or worker change on the open chat assigns the snapshot and invalidates its observers")
    func meaningfulChangesAssign() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        await open(store, "root")
        let hostID = store.projectionLocalHostID

        func assertAssigns(_ what: String, _ summary: HydrangeaProtocol.SessionSummary) async {
            let before = store.openSessionPresentationAssignments
            let fired = Fired()
            withObservationTracking { _ = store.openSessionPresentation } onChange: { fired.fire() }
            await store.projectionStore.upsertSession(summary, for: hostID, connection: connection)
            await store.projectionPublish()
            #expect(store.openSessionPresentationAssignments == before + 1, "\(what) assigns once")
            #expect(fired.isSet, "\(what) invalidates the snapshot's observers")
        }

        await assertAssigns(
            "a status change", session("root", title: "supervisor", status: .awaitingApproval, lastSeq: 2))
        #expect(store.openSessionPresentation.status == .awaitingApproval)
        await assertAssigns(
            "an approval count",
            session("root", title: "supervisor", status: .awaitingApproval, lastSeq: 3, pendingApprovals: 2))
        #expect(store.openSessionPresentation.pendingApprovalCount == 2)
        await assertAssigns(
            "a title change", session("root", title: "renamed", status: .awaitingApproval, lastSeq: 4, pendingApprovals: 2))
        #expect(store.openSessionPresentation.title == "renamed")
        await assertAssigns(
            "a worker finishing",
            session("w0", title: "worker zero", status: .finished, lastSeq: 9, parent: "root"))
        #expect(store.openSessionPresentation.workerRunStates[SessionID(rawValue: "w0")] == .done)
        await assertAssigns(
            "a worker spawning", session("w2", title: "late worker", parent: "root"))
        #expect(store.openSessionPresentation.workerCount == 3)
    }

    @Test("a change on another chat assigns neither value")
    func anotherChatAssignsNothing() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        await open(store, "root")
        let hostID = store.projectionLocalHostID

        let assignments = store.openSessionPresentationAssignments
        let workerAssignments = store.openSessionWorkersAssignments
        let sidebar = store.sidebarPresentationAssignments
        let fired = Fired()
        withObservationTracking { _ = store.openSessionPresentation } onChange: { fired.fire() }

        await store.projectionStore.upsertSession(
            session("other", title: "renamed elsewhere", status: .awaitingApproval, lastSeq: 5, pendingApprovals: 1),
            for: hostID, connection: connection)
        await store.projectionPublish()

        #expect(store.sidebarPresentationAssignments > sidebar, "the sidebar did see the change")
        #expect(store.openSessionPresentationAssignments == assignments)
        #expect(store.openSessionWorkersAssignments == workerAssignments)
        #expect(!fired.isSet)
    }

    @Test("switching the open chat re-derives, and a reader never sees the previous chat's snapshot")
    func switchingReDerives() async throws {
        let store = makeStore()
        await connect(store)
        await store.projectionPublish()
        await open(store, "root")
        #expect(store.openSessionPresentation.title == "supervisor")

        let assignments = store.openSessionPresentationAssignments
        let fired = Fired()
        withObservationTracking { _ = store.openSessionPresentation } onChange: { fired.fire() }

        // The getter is correct in the turn of the change itself, before the re-derivation lands.
        store.openSessionID = SessionID(rawValue: "other")
        #expect(store.openSessionPresentation.sessionID == SessionID(rawValue: "other"))
        #expect(store.openSessionPresentation.title == "someone else")
        #expect(store.openSessionWorkers.tree?.requestedSession.sessionID == SessionID(rawValue: "other"))
        #expect(fired.isSet, "a reader follows the selection through openSessionID")

        // ...and the tracked refresh then publishes it.
        await waitUntil("the re-derivation") {
            store.openSessionPresentationStorage.sessionID == SessionID(rawValue: "other")
        }
        #expect(store.openSessionPresentationAssignments == assignments + 1)
        #expect(store.openSessionPresentation.title == "someone else")

        // Closing the chat empties both.
        store.openSessionID = nil
        #expect(store.openSessionPresentation == .empty)
        #expect(store.openSessionWorkers == .empty)
        await waitUntil("the empty snapshot") {
            store.openSessionPresentationStorage == .empty
        }
    }

    @Test("a chat the projection does not hold yet reads as absent, then appears when a fold brings it")
    func absentUntilFolded() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        let hostID = store.projectionLocalHostID

        await open(store, "late")
        #expect(!store.openSessionPresentation.isProjected)
        #expect(store.openSessionPresentation.sessionID == SessionID(rawValue: "late"))
        #expect(store.openSessionWorkers.tree == nil)

        await store.projectionStore.upsertSession(
            session("late", title: "arrived"), for: hostID, connection: connection)
        await store.projectionPublish()
        #expect(store.openSessionPresentation.isProjected)
        #expect(store.openSessionPresentation.title == "arrived")
    }
}
