import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// A tool result nested deeper than the wire allows, on a real host connection. Before, its frame
/// failed to encode and the whole message vanished without a word: the live batch with its
/// neighbours, the subscriber's snapshot, the transcript fetch at that event. Now the deep part
/// arrives as its JSON text beside its ordinary neighbours; an approval too deep to offer unaltered
/// is withheld (the rest of its snapshot still arrives); and what cannot be sent is logged once.
@Suite struct DeepToolContentSyncTests {
    static let sid = SessionID(rawValue: "deep-session")
    static let at = Date(timeIntervalSince1970: 1)

    /// `levels` objects, each holding the next under "k", around "leaf". Built iteratively.
    static func nested(_ levels: Int) -> JSONValue {
        var value: JSONValue = "leaf"
        for _ in 0..<levels { value = .object(["k": value]) }
        return value
    }

    static func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(sessionID: sid, seq: seq, at: at, backend: .claudeCode, nativeType: nil, kind: kind)
    }

    static func text(_ seq: UInt64) -> AgentEvent {
        event(seq, .assistantText(TextChunk(messageID: "m\(seq)", text: "text \(seq)", isPartial: false)))
    }

    static func toolResult(_ content: JSONValue) -> AgentEvent {
        event(2, .toolResult(ToolResult(toolCallID: "toolu_deep", content: content, isError: false)))
    }

    /// seq 1..3: text, a tool result 200 levels deep, text.
    static func sentEvents() -> [AgentEvent] { [text(1), toolResult(nested(200)), text(3)] }
    /// What a receiver gets: the same, with the result's levels past the limit as JSON text.
    static func receivedEvents() -> [AgentEvent] {
        [text(1), toolResult(nested(200).boundingNestingDepth()), text(3)]
    }

    static func approval(_ id: String, input: JSONValue) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(rawValue: id), sessionID: sid, toolCallID: nil, toolName: "Bash",
            input: input, title: id, risk: .execute, createdAt: at)
    }

    static func summary(appFacets: [String: JSONValue]? = nil) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: sid, projectID: "p1", projectName: "ProjA", backend: .claudeCode,
            status: .running, title: "deep", branch: "nucleic/deep", lastSeq: 3,
            diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), appFacets: appFacets)
    }

    /// The received events, checked against `receivedEvents()`, with the deep part read as text.
    static func expectBoundedNeighbours(_ received: [AgentEvent], _ path: String) {
        #expect(received.map(\.seq) == [1, 2, 3], "\(path)")
        #expect(received == receivedEvents(), "\(path)")
        guard received.count == 3, case .toolResult(let result) = received[1].kind else {
            Issue.record("\(path): no tool result"); return
        }
        var level = result.content
        for _ in 0..<JSONValue.displayNestingLimit { level = level["k"] ?? .null }
        #expect(level.stringValue?.hasPrefix("{\"k\":{\"k\":") == true, "\(path)")
    }

    struct Rig {
        let bridge: DeepContentBridge
        let host: SyncHost
        let handler: ConnectionHandler
        let client: SyncClient
        let recorder: EventRecorder
    }

    /// A paired client on a hand-built handler, so the test can read the lines the handler logs.
    static func rig(_ bridge: DeepContentBridge) async throws -> Rig {
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: identity, bridge: bridge, store: store)
        try await host.start(listener: ManualListener())
        let payload = await host.beginPairing()
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        let handler = ConnectionHandler(
            connection: serverChannel, bridge: bridge, identity: identity, store: store, host: host)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientChannel, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "phone", deviceLabel: "phone",
            scopeClaim: .control)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return Rig(bridge: bridge, host: host, handler: handler, client: client, recorder: recorder)
    }

    @Test func aDeepToolResultArrivesAsTextInASnapshotAndALiveBatch() async throws {
        let snapshot = SessionSnapshot(
            summary: Self.summary(), recentEvents: Self.sentEvents(),
            pendingApprovals: [
                Self.approval("shallow", input: ["command": "ls"]),
                Self.approval("deep", input: Self.nested(70)),
            ],
            cursor: 3)
        let rig = try await Self.rig(DeepContentBridge(snapshot: snapshot))

        // Subscribe: the snapshot arrives, its deep approval left out and the rest intact.
        await rig.client.send(.subscribe(Subscribe(sessionID: Self.sid, sinceSeq: nil, verbosity: .full)))
        let snapped = await rig.recorder.waitFor { if case .snapshot = $0 { return true } else { return false } }
        guard case .snapshot(let state) = snapped else { Issue.record("no snapshot"); return }
        Self.expectBoundedNeighbours(state.recentEvents, "snapshot")
        #expect(state.pendingApprovals.map(\.id.rawValue) == ["shallow"])
        #expect(state.pendingApprovals.first == Self.approval("shallow", input: ["command": "ls"]))

        // Live fan-out: the batch arrives whole.
        await rig.bridge.push(.events(Self.sid, Self.sentEvents()))
        let live = await rig.recorder.waitFor { if case .events = $0 { return true } else { return false } }
        guard case .events(let batch) = live else { Issue.record("no live batch"); return }
        Self.expectBoundedNeighbours(batch.events, "live batch")

        // An approval too deep to offer is not sent at all; the next one is, unaltered.
        await rig.bridge.push(.approvalRequested(Self.approval("deep-2", input: Self.nested(70))))
        await rig.bridge.push(.approvalRequested(Self.approval("next", input: ["command": "pwd"])))
        let offered = await rig.recorder.waitFor { if case .approvalRequested = $0 { return true } else { return false } }
        guard case .approvalRequested(let request) = offered else { Issue.record("no approval"); return }
        #expect(request == Self.approval("next", input: ["command": "pwd"]))
        #expect(await rig.handler.lastRefusalLine?.hasSuffix(
            "did not offer an approval (approvalRequested) session=deep-ses approval=deep-2: "
                + ApprovalRequest.withheldReason) == true)

        await rig.client.disconnect()
        await rig.host.stop()
    }

    @Test func aDeepToolResultArrivesAsTextInATranscriptFetch() async throws {
        let rig = try await Self.rig(DeepContentBridge(transcript: Self.sentEvents()))
        await rig.client.send(.fetchTranscript(TranscriptFetch(
            requestID: "deep-fetch", sessionID: Self.sid, afterSeq: 0)))
        var received: [AgentEvent] = []
        while true {
            let reply = await rig.recorder.waitFor { event in
                switch event {
                case .transcriptChunk, .transcriptFetchComplete, .transcriptUnavailable: true
                default: false
                }
            }
            if case .transcriptChunk(let chunk) = reply { received += chunk.events; continue }
            if case .transcriptFetchComplete(let complete) = reply {
                #expect(complete.throughSeq == 3)
            } else {
                Issue.record("the fetch ended \(reply)")
            }
            break
        }
        Self.expectBoundedNeighbours(received, "transcript fetch")

        await rig.client.disconnect()
        await rig.host.stop()
    }

    /// A message nothing bounds (a session summary's app facets) that is too deep: refused, logged
    /// once however often it is retried, and the connection carries on.
    @Test func aRefusedEncodeIsLoggedOnce() async throws {
        let rig = try await Self.rig(DeepContentBridge())
        let deep = Self.summary(appFacets: ["facet": Self.nested(70)])
        await rig.bridge.push(.sessionUpdated(deep))
        await rig.bridge.push(.sessionUpdated(deep))
        await rig.bridge.push(.sessionUpdated(Self.summary()))
        let updated = await rig.recorder.waitFor { if case .sessionUpdated = $0 { return true } else { return false } }
        guard case .sessionUpdated(let summary) = updated else { Issue.record("no update"); return }
        #expect(summary.appFacets == nil)
        #expect(await rig.handler.refusalLineCount == 1)
        #expect(await rig.handler.lastRefusalLine?.hasSuffix(
            "did not send sessionUpdated: nested deeper than 64 levels; the message was dropped") == true)

        await rig.client.disconnect()
        await rig.host.stop()
    }

    /// An approval answer whose updated input is too deep is not altered to fit: it is refused on
    /// the sending side, said once in the log, and reported to the in-package caller
    /// (`PeerClient.sendCommand` answers `.refused`, which the Mac shows as a failed answer).
    @Test func aTooDeepApprovalAnswerFailsVisiblyAndIsLogged() async throws {
        let rig = try await Self.rig(DeepContentBridge())
        let answer = ClientMsg.approvalRespond(
            ApprovalID(rawValue: "approval-1"), .allow(updatedInput: Self.nested(70)))
        #expect(await rig.client.send(answer) == .refused)
        #expect(await rig.client.send(answer) == .refused)
        #expect(await rig.client.refusalLineCount == 1)
        #expect(await rig.client.lastRefusalLine
            == "sync client did not send approvalRespond approval=approval-1: nested deeper than 64 levels; "
                + "the message was dropped")
        // The connection still works, and the host never saw the answer.
        await rig.client.send(.listSessions)
        _ = await rig.recorder.waitFor { if case .sessionList = $0 { return true } else { return false } }
        #expect(await rig.bridge.respondedApprovalIDs.isEmpty)
        // An answer that fits goes out as before.
        #expect(await rig.client.send(.approvalRespond(
            ApprovalID(rawValue: "approval-2"), .allow(updatedInput: ["answer": "yes"]))) == .sent)

        await rig.client.disconnect()
        await rig.host.stop()
    }
}

/// Serves one session's snapshot and transcript, records approval answers, and relays broadcasts.
actor DeepContentBridge: SyncHostBridge {
    let hostInfo = HostInfo(hostID: "deep-host", hostName: "Deep Mac")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canSyncTranscripts: true)
    let modelCatalog = WireModelCatalog.empty

    private let storedSnapshot: SessionSnapshot?
    private let transcript: [AgentEvent]
    private var continuation: AsyncStream<HostBroadcast>.Continuation?
    private(set) var respondedApprovalIDs: [ApprovalID] = []

    init(snapshot: SessionSnapshot? = nil, transcript: [AgentEvent] = []) {
        storedSnapshot = snapshot
        self.transcript = transcript
    }

    func push(_ broadcast: HostBroadcast) { continuation?.yield(broadcast) }

    func broadcasts() async -> AsyncStream<HostBroadcast> {
        let (stream, continuation) = AsyncStream.makeStream(of: HostBroadcast.self)
        self.continuation = continuation
        return stream
    }

    func transcriptEvents(_ id: SessionID, afterSeq: UInt64) async
        -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
        guard id == DeepToolContentSyncTests.sid else { return nil }
        return (nil, 1, transcript.filter { $0.seq > afterSeq })
    }

    func sessionSummaries() async -> [WireSessionSummary] { [DeepToolContentSyncTests.summary()] }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { storedSnapshot }
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {
        respondedApprovalIDs.append(id)
    }
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
    func interrupt(_ id: SessionID) async throws {}
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func startChat(_ request: StartChatRequest) async throws {}
    func captureTodo(_ request: CaptureTodoRequest) async throws {}
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
    func remoteDeleteTodo(_ id: TodoID) async throws {}
    func renameSession(_ id: SessionID, to title: String) async throws {}
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
    func deleteSessionRemote(_ id: SessionID) async throws {}
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
    func discard(_ id: SessionID) async throws {}
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {}
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func credentialTombstones() async -> [CredentialTombstone]? { [] }
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
}
