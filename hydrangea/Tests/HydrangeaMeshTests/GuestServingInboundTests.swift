import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

// MARK: - Shared harness (used by the other Guest*Tests files)

/// A real `SyncHost` and `ConnectionHandler` over `MemoryChannel`, driven by a real `SyncClient`, with the device pinned
/// in the host's store before it connects (the harness of `GuestHandshakeTests`). Three local sessions: one in a project
/// the guest is granted, one in a project with a key it is not granted, one in a project with no repo identity.
struct GuestMeshFixture {
    static let grantedProject = "project-granted"
    static let otherProject = "project-other"
    static let unkeyedProject = "project-unkeyed"
    static let grantedKey = "project.granted-root"
    static let otherKey = "project.other-root"
    static let grantedSession = SessionID(rawValue: "session-granted")
    static let otherSession = SessionID(rawValue: "session-other")
    static let unkeyedSession = SessionID(rawValue: "session-unkeyed")

    static let projectKeys = [
        GuestProjectKey(key: grantedKey, projectID: grantedProject, name: "Granted"),
        GuestProjectKey(key: otherKey, projectID: otherProject, name: "Other"),
    ]

    /// Everything a host serves that could open a path to a guest.
    static let hostCapabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canFetchDiff: true, canListPeers: true,
        canSyncRoster: true, canSyncTranscripts: true, canCast: true, canSyncSettings: true,
        canRouteIntelligence: true, canServeTreeApprovals: true, canRouteAppMessages: true,
        canServeLiveViews: true, canFollowLanes: true, canHoldGuests: true, canEnforceGuests: true)

    /// Every capability a member Mac's dial advertises that could open a path to a guest.
    static let strongestClientCaps = WireClientCapabilities(
        mesh: 1, canHost: true, canRunAgents: true, canSyncRoster: true,
        canProvideIntelligence: true, canCast: true, canMirrorHydrangea: true,
        canServeTreeApprovals: true, canRouteAppMessages: true, canReceiveLiveViews: true,
        canHoldGuests: true, canEnforceGuests: true)

    static func summary(_ id: SessionID, project: String) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: id, projectID: project, projectName: project, backend: .claudeCode,
            status: .running, title: id.rawValue, branch: "nucleic/\(id.rawValue)", lastSeq: 1,
            diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    static let sessions = [
        summary(grantedSession, project: grantedProject),
        summary(otherSession, project: otherProject),
        summary(unkeyedSession, project: unkeyedProject),
    ]

    static let snapshots: [SessionID: SessionSnapshot] = Dictionary(
        uniqueKeysWithValues: sessions.map {
            ($0.sessionID, SessionSnapshot(summary: $0, recentEvents: [], pendingApprovals: [], cursor: 1))
        })

    static func project(_ id: String, root: String) -> WireProject {
        WireProject(
            id: ProjectID(rawValue: id), name: id, defaultBranch: "main", sessionCount: 1,
            activeCount: 1, rootPath: root)
    }

    static func todo(_ id: String, project: String) -> WireTodo {
        WireTodo(
            id: TodoID(rawValue: id), text: id, summary: nil, projectID: ProjectID(rawValue: project),
            projectName: project, status: .done, dispatchedSessionID: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    static let dashboard = DashboardSnapshot(
        counts: DashboardCounts(
            projects: 3, chats: 3, activeChats: 3, messages: 30, activeDays: 4, tokens: 1_000),
        activity: [],
        projects: [
            project(grantedProject, root: "/Users/someone/granted"),
            project(otherProject, root: "/Users/someone/other"),
            project(unkeyedProject, root: "/Users/someone/unkeyed"),
        ],
        todos: [todo("todo-granted", project: grantedProject), todo("todo-other", project: otherProject)])

    let hostIdentity: DeviceIdentity
    let bridge: FakeSyncBridge
    let store: any PairedDeviceStore
    let host: SyncHost
    let listener: ManualListener

    static func make(
        store: any PairedDeviceStore = InMemoryPairedDeviceStore(),
        peers: [PeerSummary] = [],
        livenessDeadline: Duration = .seconds(60)
    ) async throws -> GuestMeshFixture {
        let hostIdentity = DeviceIdentity()
        let bridge = FakeSyncBridge(
            capabilities: hostCapabilities, sessions: sessions, snapshots: snapshots, peers: peers)
        await bridge.setGuestProjectKeys(projectKeys)
        await bridge.setDashboard(dashboard)
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: store,
            connectionLivenessDeadline: livenessDeadline)
        let listener = ManualListener()
        try await host.start(listener: listener)
        return GuestMeshFixture(
            hostIdentity: hostIdentity, bridge: bridge, store: store, host: host, listener: listener)
    }

    func issueGrant(
        for device: DeviceIdentity, grants: [DeviceGrant], projects: [String], revision: UInt64 = 1
    ) throws -> GuestGrant {
        try GuestGrant.issue(
            to: device.hostID, terms: GuestGrantTerms(grants: grants, projects: projects),
            revision: revision, grantedAtMilliseconds: 1_000 + revision, by: hostIdentity)
    }

    static func pin(
        _ device: DeviceIdentity, kind: PeerKind, trust: DeviceTrust?, grant: GuestGrant?,
        scope: DeviceScope
    ) -> PairedDevice {
        PairedDevice(
            deviceID: device.hostID, label: "Agent", staticPublicKey: device.staticPublicKey,
            signingPublicKey: device.signingPublicKey, scope: scope,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: kind,
            capabilities: .hostAndAgents, trust: trust, grant: grant)
    }

    /// Pins `device` as a guest under a grant this host signed, at the grant's floor.
    @discardableResult
    func pinGuest(
        _ device: DeviceIdentity, grants: [DeviceGrant], projects: [String], kind: PeerKind = .mac,
        revision: UInt64 = 1
    ) async throws -> GuestGrant {
        let grant = try issueGrant(for: device, grants: grants, projects: projects, revision: revision)
        await store.upsert(Self.pin(device, kind: kind, trust: .guest, grant: grant, scope: grant.scopeFloor))
        return grant
    }

    /// The strongest guest of 7.1.4: pinned at `control`, holding `mesh.dispatch` and `mesh.view` for the granted
    /// project, declaring `mac`.
    @discardableResult
    func pinStrongestGuest(_ device: DeviceIdentity) async throws -> GuestGrant {
        try await pinGuest(device, grants: [.meshView, .meshDispatch], projects: [Self.grantedKey])
    }

    func pinMember(_ device: DeviceIdentity, kind: PeerKind = .mac) async {
        await store.upsert(Self.pin(device, kind: kind, trust: nil, grant: nil, scope: .control))
    }

    struct Connection: Sendable {
        let client: SyncClient
        let recorder: EventRecorder
        let outcome: SyncClient.Event

        var welcome: Welcome? {
            if case .ready(let welcome) = outcome { return welcome }
            return nil
        }
    }

    /// A connect attempt's end: the `Welcome`, the host's sealed error, or a close before either (a host that refuses
    /// before the session exists, e.g. an unknown device, can only close).
    static func isOutcome(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .ready, .wireError, .failed, .closed: return true
        default: return false
        }
    }

    /// Reconnects `device` over IK, declaring `kind`, and waits for its `Welcome` or the host's error.
    func connect(
        _ device: DeviceIdentity, kind: PeerKind = .mac,
        caps: WireClientCapabilities = GuestMeshFixture.strongestClientCaps,
        serverChannel wrap: (MemoryChannel) -> any FrameChannel = { $0 }
    ) async -> Connection {
        let (clientChannel, serverChannel) = MemoryChannel.pair(transport: .lan)
        listener.push(wrap(serverChannel))
        let client = SyncClient(
            channel: clientChannel, identity: device, hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: device.hostID, deviceLabel: "Agent",
            deviceKind: kind.rawValue, clientCaps: caps)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let outcome = await recorder.waitFor { GuestMeshFixture.isOutcome($0) }
        return Connection(client: client, recorder: recorder, outcome: outcome)
    }

    /// Message barrier: the connection answers in order, so once this `sessionList` lands every earlier answer has.
    static func barrier(_ connection: Connection) async {
        await connection.client.send(.listSessions)
        _ = await connection.recorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
    }

    /// Broadcast barrier: the host fans broadcasts out one at a time, in order, so once this dashboard lands every
    /// earlier broadcast has been delivered (or dropped) for this connection.
    func broadcastBarrier(_ connection: Connection) async {
        await bridge.push(.dashboard(.empty))
        _ = await connection.recorder.waitFor {
            if case .dashboard = $0 { return true } else { return false }
        }
    }

    /// Whether the fake bridge recorded no call a guest could have caused. Since the T3 review it covers the transfer,
    /// credential, lane, lock, agent-login, settings, pairing-answer and pairing-code, read (snapshot, diff, transcript,
    /// durability), live-view, project-creation, direct-start, composer, stall and intelligence-level entry points too,
    /// which the fake records now; before, those rows asserted nothing. `transferSession(_:to:)` is not recorded (the
    /// fake would need `HydrangeaTransfer` for its default error); `requestSessionTransfer` is refused before it.
    func bridgeSawNoGuestCall() async -> Bool {
        let b = bridge
        guard await b.snapshotReads.isEmpty, await b.diffReads.isEmpty,
              await b.transcriptReads.isEmpty, await b.hydrangeaReads.isEmpty,
              await b.lockCalls.isEmpty, await b.transferCalls.isEmpty,
              await b.credentialCalls.isEmpty, await b.laneCalls.isEmpty,
              await b.agentLoginCalls.isEmpty, await b.settingsUpdates.isEmpty,
              await b.pairingAnswers.isEmpty, await b.pairingCodeCalls.isEmpty,
              await b.liveViewRequests.isEmpty, await b.createdProjects.isEmpty,
              await b.directStarts.isEmpty, await b.composerTypings.isEmpty,
              await b.processStallResolutions.isEmpty, await b.sessionIntelligenceLevels.isEmpty
        else { return false }
        return await bridgeSawNoControlCall()
    }

    /// The calls the fake recorded before the T3 review.
    private func bridgeSawNoControlCall() async -> Bool {
        let b = bridge
        guard await b.respondedApprovals.isEmpty, await b.resolvedOwnedApprovals.isEmpty,
              await b.sentInputs.isEmpty, await b.interrupts.isEmpty,
              await b.skippedToolCalls.isEmpty, await b.revertedSessions.isEmpty,
              await b.stoppedBackgroundWatches.isEmpty, await b.releasedLocks.isEmpty,
              await b.appRequests.isEmpty, await b.cancelledQueued.isEmpty,
              await b.startedChats.isEmpty, await b.acknowledgedDispatchIDs.isEmpty,
              await b.capturedTodos.isEmpty, await b.dispatchedTodos.isEmpty,
              await b.todoStatuses.isEmpty, await b.deletedTodos.isEmpty,
              await b.renamedSessions.isEmpty, await b.favorites.isEmpty,
              await b.archives.isEmpty, await b.markedDone.isEmpty,
              await b.deletedSessions.isEmpty, await b.integrations.isEmpty,
              await b.discards.isEmpty, await b.sessionModels.isEmpty,
              await b.sessionEfforts.isEmpty, await b.sessionAutos.isEmpty,
              await b.sessionAutoShips.isEmpty, await b.sessionShipBranches.isEmpty,
              await b.receivedRosters.isEmpty, await b.intelligenceResults.isEmpty,
              await b.intelligenceWorkers.isEmpty, await b.macPairingRequests.isEmpty
        else { return false }
        return true
    }

    static func short(_ deviceID: String) -> String { String(deviceID.prefix(8)) }

    /// The `mesh-lifecycle` lines that contain `fragment`.
    static func logLines(_ fragment: String) -> [String] {
        MeshLifecycleLogLines.shared.lines(containing: fragment)
    }
}

// MARK: - Table A, one row per refused inbound case

/// One row of table A for a refused message: what the guest sends, the verb G2 names, the answer it must get (nil:
/// none on the event stream) and the log line the refusal writes.
struct GuestInboundRow: Sendable, CustomTestStringConvertible {
    enum Log: Sendable { case g2, g9, none }

    let message: ClientMsg
    let verb: String
    let answer: (@Sendable (SyncClient.Event) -> Bool)?
    let log: Log

    var testDescription: String { verb }

    static let granted = GuestMeshFixture.grantedSession
    static let other = GuestMeshFixture.otherSession
    static let uuid = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    static let date = Date(timeIntervalSince1970: 1_700_000_000)
    static let bytes = Data([0x00, 0x7f, 0x80, 0xff])

    static func unauthorized(_ event: SyncClient.Event) -> Bool {
        if case .wireError(let wire) = event { return wire.code == .unauthorized }
        return false
    }

    static func unknownSession(_ event: SyncClient.Event) -> Bool {
        if case .wireError(let wire) = event { return wire.code == .unknownSession }
        return false
    }

    static func row(
        _ message: ClientMsg, _ verb: String,
        answer: (@Sendable (SyncClient.Event) -> Bool)? = { GuestInboundRow.unauthorized($0) },
        log: Log = .g2
    ) -> GuestInboundRow {
        GuestInboundRow(message: message, verb: verb, answer: answer, log: log)
    }

    static func start(_ requestID: String) -> StartChatRequest {
        StartChatRequest(
            projectID: ProjectID(rawValue: GuestMeshFixture.grantedProject), message: "start",
            model: nil, effort: nil, baseBranch: "main", useWorktree: true, auto: nil,
            attachments: [], requestID: requestID, hydrangeaOriginDeviceID: nil)
    }

    static func chatRefused(_ requestID: String) -> @Sendable (SyncClient.Event) -> Bool {
        { event in
            if case .chatStarted(let outcome) = event {
                return outcome.requestID == requestID && outcome.sessionID == nil
                    && outcome.error == "guest starts are not accepted on this build"
            }
            return false
        }
    }

    static func lock(_ requestID: String) -> HydrangeaLockRequest {
        HydrangeaLockRequest(
            requestID: requestID, projectUUID: uuid, domainRef: "main",
            sessionID: granted.rawValue, paths: ["Sources/App.swift"], requiredHeads: [])
    }

    static func lockRefused(_ requestID: String) -> @Sendable (SyncClient.Event) -> Bool {
        { event in
            if case .hydrangeaLockDecision(let decision) = event {
                return decision.requestID == requestID && decision.outcome == .refused
            }
            return false
        }
    }

    static let transferOffer = TransferOffer(
        transferID: "transfer-1",
        record: SessionTransferRecord(
            sessionID: granted, backend: .claudeCode, backendSessionID: "native-1",
            title: "Session", branch: "nucleic/x", baseSHA: "abc123",
            model: "claude-sonnet", effort: "high", lastSeq: 7, createdAt: date,
            hydrangeaOriginDeviceID: "origin-device-1"),
        project: ProjectDescriptor(
            projectID: ProjectID(rawValue: GuestMeshFixture.grantedProject), name: "Granted",
            rootCommitSHA: "abc123", normalizedRemote: "github.com/example/project",
            defaultBranch: "main"),
        transcriptHeaderVersion: 1, availableBaseSHAs: ["abc123"],
        knownItems: [TransferItemDescriptor(
            kind: .transcript, byteCount: 4, sha256: "deadbeef", chunkCount: 1)],
        backendPayloadItems: [])

    static let tombstone = CredentialTombstone(
        kind: .claudeOAuth, deletedAt: date, originDeviceID: "device-1")

    /// Every refused case of table A (the served ones have their own tests below).
    static let refused: [GuestInboundRow] = [
        row(.subscribe(Subscribe(sessionID: other, sinceSeq: nil, verbosity: .full)), "subscribe",
            answer: { GuestInboundRow.unknownSession($0) }),
        row(.fetchDiff(other), "fetchDiff", answer: { GuestInboundRow.unknownSession($0) }),
        row(.fetchTranscript(TranscriptFetch(requestID: "fetch-1", sessionID: other, afterSeq: 0)),
            "fetchTranscript",
            answer: { event in
                if case .transcriptUnavailable(let unavailable) = event {
                    return unavailable.requestID == "fetch-1" && unavailable.reason == .notHeld
                }
                return false
            }),
        row(.listPeers, "listPeers", answer: { event in
            if case .peerList(let peers) = event { return peers.isEmpty }
            return false
        }),
        row(.approvalRespond(ApprovalID(rawValue: "approval-1"), .allow(updatedInput: nil)),
            "approvalRespond"),
        row(.sendInput(granted, AgentInput(text: "keep going")), "sendInput"),
        row(.interrupt(granted), "interrupt"),
        row(.startChat(start("start-1")), "startChat", answer: chatRefused("start-1")),
        row(.startChatDirect(start("direct-1")), "startChatDirect", answer: chatRefused("direct-1")),
        row(.skipToolCall(granted, toolCallID: "tool-1"), "skipToolCall"),
        row(.revert(granted, toSeq: 1), "revert"),
        row(.stopBackgroundWatches(granted), "stopBackgroundWatches"),
        row(.releaseLocks(granted), "releaseLocks"),
        row(.resolveProcessStall(granted, stallID: "stall-1", kill: true), "resolveProcessStall"),
        row(.renameSession(granted, "Renamed"), "renameSession"),
        row(.setFavorite(granted, true), "setFavorite"),
        row(.setArchived(granted, true), "setArchived"),
        row(.markSessionDone(granted), "markSessionDone"),
        row(.deleteSession(granted), "deleteSession"),
        row(.integrate(granted, .squash), "integrate"),
        row(.discard(granted), "discard"),
        row(.setSessionModel(granted, "claude-sonnet"), "setSessionModel"),
        row(.setSessionEffort(granted, "high"), "setSessionEffort"),
        row(.setSessionIntelligence(granted, 4), "setSessionIntelligence"),
        row(.setSessionAuto(granted, true), "setSessionAuto"),
        row(.setSessionAutoShip(granted, true), "setSessionAutoShip"),
        row(.setSessionShipBranch(granted, "main"), "setSessionShipBranch"),
        row(.cancelQueuedMessage(granted, uuid), "cancelQueuedMessage"),
        row(.composerTyping(WireComposerTyping(sessionID: granted, text: "draft", active: true)),
            "composerTyping"),
        row(.captureTodo(CaptureTodoRequest(
            text: "todo", projectID: ProjectID(rawValue: GuestMeshFixture.grantedProject))),
            "captureTodo"),
        row(.dispatchTodo(TodoID(rawValue: "todo-1"), ProjectID(rawValue: GuestMeshFixture.grantedProject)),
            "dispatchTodo"),
        row(.setTodoStatus(TodoID(rawValue: "todo-1"), .done), "setTodoStatus"),
        row(.deleteTodo(TodoID(rawValue: "todo-1")), "deleteTodo"),
        row(.createProject(WireCreateProjectRequest(
            gitURL: "https://github.com/example/project.git", branch: "main", name: "Project",
            requestID: "create-1")), "createProject",
            answer: { event in
                if case .projectCreated(let outcome) = event {
                    return outcome.requestID == "create-1" && outcome.projectID == nil
                        && outcome.error == "not available to guests"
                }
                return false
            }),
        row(.transferOffer(transferOffer), "transferOffer"),
        row(.transferChunk(TransferChunk(
            transferID: "transfer-1", kind: .backendPayload, chunkIndex: 0, chunkCount: 1,
            sha256: "deadbeef", data: bytes, itemID: "claude-native")), "transferChunk"),
        row(.transferCommit("transfer-1"), "transferCommit"),
        row(.transferCancel("transfer-1"), "transferCancel"),
        row(.requestSessionTransfer(granted, "device-2"), "requestSessionTransfer"),
        row(.fetchHydrangeaHeads(HydrangeaHeadsFetch(requestID: "heads-1", projectUUID: uuid)),
            "fetchHydrangeaHeads",
            answer: { event in
                if case .hydrangeaHeads(let reply) = event {
                    return reply.requestID == "heads-1" && reply.heads.isEmpty
                }
                return false
            }),
        row(.fetchHydrangeaManifests(HydrangeaBlobsFetch(
            requestID: "manifests-1", projectUUID: uuid, ids: ["manifest-1"])),
            "fetchHydrangeaManifests",
            answer: { event in
                if case .hydrangeaManifestUnavailable(let unavailable) = event {
                    return unavailable.requestID == "manifests-1" && unavailable.id == "manifest-1"
                        && unavailable.reason == .notHeld
                }
                return false
            }),
        row(.fetchHydrangeaShards(HydrangeaBlobsFetch(
            requestID: "shards-1", projectUUID: uuid, ids: ["shard-1"])),
            "fetchHydrangeaShards",
            answer: { event in
                if case .hydrangeaShardUnavailable(let unavailable) = event {
                    return unavailable.requestID == "shards-1" && unavailable.id == "shard-1"
                        && unavailable.reason == .notHeld
                }
                return false
            }),
        row(.hydrangeaShardAck(HydrangeaShardAck(requestID: "shards-1", ids: ["shard-1"])),
            "hydrangeaShardAck", answer: nil),
        row(.hydrangeaLockAcquire(lock("lock-1")), "hydrangeaLockAcquire", answer: lockRefused("lock-1")),
        row(.hydrangeaLockRelease(lock("lock-2")), "hydrangeaLockRelease", answer: lockRefused("lock-2")),
        // The batched lock request (OPT-1.5): a guest is refused like the other lock verbs, and its
        // one decision is a refusal that names nothing granted and nothing denied.
        row(.hydrangeaLockTryAcquire(HydrangeaLockTryRequest(
            requestID: "lock-3", projectUUID: uuid, domainRef: "main",
            sessionID: granted.rawValue, paths: ["Sources/App.swift"])),
            "hydrangeaLockTryAcquire",
            answer: { event in
                if case .hydrangeaLockTryDecision(let decision) = event {
                    return decision.requestID == "lock-3" && decision.refusal == .notPermitted
                        && decision.granted.isEmpty && decision.denied.isEmpty
                }
                return false
            }),
        // The lane refusal's frame is not an event; `laneFollowIsRefusedForEverySubject` checks it.
        row(.laneFollow(LaneFollowRequest(subject: .session(sessionID: granted))), "laneFollow",
            answer: nil),
        row(.laneAck(LaneAck(
            subject: .session(sessionID: granted), epoch: 1, frameSeq: 1, appliedOpSeq: 1)),
            "laneAck", answer: nil),
        row(.laneRoleSwitch(LaneRoleSwitch(
            sessionID: granted, previousRole: .mirror, role: .standby,
            cursor: LaneCursor(epoch: 1, opSeq: 1), deviceID: "device-1", ownerGeneration: 1)),
            "laneRoleSwitch", answer: nil),
        // Bridge refusals answer on the bridge sink, not as events.
        row(.bridgeOffer(BridgeOffer(bridgeDeviceID: "device-2", token: Data(repeating: 1, count: 16))),
            "bridgeOffer", answer: nil),
        row(.bridgeOpen(BridgeOpen(
            streamID: 1, targetDeviceID: "device-2", token: Data(repeating: 1, count: 16))),
            "bridgeOpen", answer: nil),
        row(.bridgeData(BridgeData(streamID: 1, bytes: bytes)), "bridgeData", answer: nil, log: .none),
        row(.bridgeClose(BridgeClose(streamID: 1, reason: .complete)), "bridgeClose",
            answer: nil, log: .none),
        // The view's close is not an event; `liveViewOpenIsForbiddenBeforeTheBridge` checks it.
        row(.viewOpen(LiveViewOpen(
            viewID: "view-1", namespace: "com.nucleic.view.terminal", sessionID: granted)),
            "view com.nucleic.view.terminal", answer: nil),
        row(.requestPairingCode, "requestPairingCode"),
        row(.cancelPairingCode, "cancelPairingCode"),
        row(.respondMacPair("device-2", true), "respondMacPair"),
        row(.credentialManifest(CredentialManifest(
            records: [CredentialRecordDescriptor(
                kind: .claudeOAuth, updatedAt: date, provenanceDeviceID: "device-1")],
            sealingPublicKey: bytes, tombstones: [tombstone])),
            "credentialManifest", answer: nil),
        row(.credentialProvision(SealedCredentialEnvelope(records: [])), "credentialProvision",
            answer: nil, log: .g9),
        row(.credentialRevoke([tombstone]), "credentialRevoke", answer: nil),
        row(.agentLoginBegin(WireAgentLoginBegin(requestID: "login-1", provider: .codex)),
            "agentLoginBegin"),
        row(.agentLoginCallback(WireAgentLoginCallback(requestID: "login-1", code: "code#state")),
            "agentLoginCallback"),
        row(.agentLoginCancel("login-1"), "agentLoginCancel"),
        row(.appRequest(namespace: "com.example.command", body: ["requestID": "app-1"]), "appRequest"),
        row(.updateSettings(SyncedSettings(resolveApprovalsViaCloud: true)), "updateSettings"),
        row(.registerLiveActivity("push-token", "activity-1"), "registerLiveActivity", answer: nil),
        row(.endLiveActivity("activity-1"), "endLiveActivity", answer: nil),
        row(.registerPushToStartToken("push-to-start"), "registerPushToStartToken", answer: nil),
        row(.setForeground(true), "setForeground", answer: nil),
        row(.intelligenceResult(WireIntelligenceResult(id: "request-1", outputs: ["result"])),
            "intelligenceResult", answer: nil, log: .none),
        row(.meshRoster(MeshRosterPush()), "meshRoster", answer: nil),
    ]
}

/// Tenancy plan §7.1.2 table A, through the production path: a real `SyncHost` and `ConnectionHandler` with the fake
/// bridge, a real `SyncClient` for the guest. Each refused case is sent by the strongest guest (pinned at `control`,
/// holding `mesh.dispatch` and `mesh.view`, declaring `mac`, advertising every client capability), and the test
/// asserts its answer, its log line, and that the bridge saw nothing.
@Suite struct GuestServingInboundTests {
    @Test(arguments: GuestInboundRow.refused)
    func strongestGuestIsRefused(_ row: GuestInboundRow) async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinStrongestGuest(guest)
        let connection = await fixture.connect(guest, kind: .mac)
        let welcome = try #require(connection.welcome)
        #expect(welcome.grantedScope == .control)

        await connection.client.send(row.message)
        if let answer = row.answer {
            _ = await connection.recorder.waitFor(answer)
        }
        await GuestMeshFixture.barrier(connection)

        #expect(await fixture.bridgeSawNoGuestCall())
        let short = GuestMeshFixture.short(guest.hostID)
        switch row.log {
        case .g2:
            #expect(!GuestMeshFixture.logLines("mesh: guest \(short) refused \(row.verb): ").isEmpty)
        case .g9:
            #expect(!GuestMeshFixture.logLines(
                "credentials: dropped 0 record(s) from guest \(short)").isEmpty)
        case .none:
            break
        }
        // A refusal answers the verb; it does not end the connection.
        #expect(await fixture.host.connectedDeviceIDs().contains(guest.hostID))
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: Visibility (`mesh.view` and the grant's projects)

    private func sessionList(_ connection: GuestMeshFixture.Connection) async -> [SessionID] {
        await connection.client.send(.listSessions)
        let event = await connection.recorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
        guard case .sessionList(let list) = event else { return [] }
        return list.map(\.sessionID)
    }

    /// A V guest sees only its project's sessions; a project with no repo identity is hidden from it.
    @Test func viewGuestSeesOnlyItsProjectsSessions() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest, kind: .headless)
        _ = try #require(connection.welcome)

        #expect(await sessionList(connection) == [GuestMeshFixture.grantedSession])

        // Its visible session is served; the others answer as if they did not exist.
        await connection.client.send(.subscribe(Subscribe(
            sessionID: GuestMeshFixture.grantedSession, sinceSeq: nil, verbosity: .full)))
        let served = await connection.recorder.waitFor {
            if case .snapshot = $0 { return true }
            if case .wireError = $0 { return true }
            return false
        }
        guard case .snapshot(let snapshot) = served else {
            Issue.record("the visible session was not served"); return
        }
        #expect(snapshot.summary.sessionID == GuestMeshFixture.grantedSession)
        for hidden in [GuestMeshFixture.otherSession, GuestMeshFixture.unkeyedSession] {
            await connection.client.send(.fetchDiff(hidden))
            let refused = await connection.recorder.waitFor {
                if case .wireError(let wire) = $0 { return wire.sessionID == hidden }
                return false
            }
            guard case .wireError(let wire) = refused else { continue }
            #expect(wire.code == .unknownSession)
        }
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: Pairing (T3-6)

    // MARK: Peer lists (critic, G12)

    // MARK: Lanes (critic)

    private actor FrameBox {
        private(set) var frames: [LaneFrame] = []
        func add(_ frame: LaneFrame) { frames.append(frame) }
    }

    /// Critic: `laneFollow` is refused for every subject, `.projectRoot` and `.lease` included, even from a view-scope
    /// guest (`HydrangeaNodeLanes.resolve` gives `.projectRoot` no scope floor).
    @Test func laneFollowIsRefusedForEverySubject() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestGrant.allProjects])
        let connection = await fixture.connect(guest)
        let welcome = try #require(connection.welcome)
        #expect(welcome.grantedScope == .view)
        let box = FrameBox()
        await connection.client.setLaneFrameSink { frame in await box.add(frame) }

        let subjects: [LaneSubject] = [
            .projectRoot(projectUUID: UUID(), writerDeviceID: fixture.hostIdentity.hostID),
            .lease(leaseID: UUID()),
            .session(sessionID: GuestMeshFixture.grantedSession),
        ]
        for subject in subjects {
            await connection.client.send(.laneFollow(LaneFollowRequest(subject: subject)))
        }
        let frames = await poll { await box.frames.count >= subjects.count ? [true] : [] }
        #expect(!frames.isEmpty)
        let received = await box.frames
        #expect(received.map(\.subject) == subjects)
        #expect(received.allSatisfy { $0.end?.reason == .notDesignated })
        #expect(!GuestMeshFixture.logLines(
            "mesh: guest \(GuestMeshFixture.short(guest.hostID)) refused laneFollow: ").isEmpty)
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: Live views (table D)

    // MARK: Tenancy T4 (part V-A): the repo identity, the diff refusal, the list resend

}
