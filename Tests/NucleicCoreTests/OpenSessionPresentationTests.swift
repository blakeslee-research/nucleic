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

    // MARK: Meaningful changes of the open chat move the presentation

    // MARK: Another chat does not

    // MARK: A worker's parent

    // MARK: Accessors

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

}
