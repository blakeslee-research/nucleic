import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer
@testable import HydrangeaMesh
@testable import HydrangeaNode

/// T3 (tenancy plan §7.1.2 table F, the critic's row; part T-B): the node's server bridge adapter
/// is the backstop for every forward that carries the sender. `ConnectionHandler` refuses a guest
/// first; these tests call the committed server's real adapter directly, as a connection would
/// after a gate that let the guest through, and check that a guest pin is refused with G2 before
/// the node or the host bridge acts, while a member at the same scope passes.
@Suite("T3: the server bridge adapter refuses guest senders", .serialized)
struct HydrangeaServerBridgeGuestTests {
    private static let refusal = "not available to guests on this build"
    private static let startRefusal = "guest starts are not accepted on this build"

    private static func refusedLine(_ pin: PairedDevice, _ verb: String) -> String {
        "mesh: guest \(pin.deviceID.prefix(8)) refused \(verb): "
    }

    private static func log(_ fixture: SDKGuestFixture) async -> [String] {
        await fixture.node.diagnostics.logSnapshot().map(\.message)
    }

    private static func logged(
        _ fixture: SDKGuestFixture, _ pin: PairedDevice, _ verb: String
    ) async -> Bool {
        await log(fixture).contains { $0.hasPrefix(refusedLine(pin, verb)) }
    }

    @Test("A guest's credential revocation records no tombstone and broadcasts nothing")
    func credentialRevocationFromAGuestLandsNothing() async throws {
        let fixture = try await SDKGuestFixture.start()
        let generation = try #require(await fixture.node.currentCommittedServer()?.generationID)
        // Not `#require`d: the node test runtime's persistence never verifies the credential
        // tombstone document, so the read answers nil here; equality with the earlier read still
        // catches a tombstone landed (and the broadcast count and G2 line carry the proof).
        let before = await fixture.node.hostCredentialTombstones(generationID: generation)
        let broadcastsBefore = fixture.adapter.recordedNodeBroadcastCount()
        let stone = CredentialTombstone(
            kind: .claudeOAuth, deletedAt: Date(timeIntervalSince1970: 1_800_000_000),
            originDeviceID: fixture.guestDeclaringMac.deviceID)

        await fixture.adapter.receiveCredentialRevocation(
            [stone], from: fixture.guestDeclaringMac.deviceID)

        #expect(await fixture.node.hostCredentialTombstones(generationID: generation) == before)
        #expect(fixture.adapter.recordedNodeBroadcastCount() == broadcastsBefore)
        #expect(await Self.logged(fixture, fixture.guestDeclaringMac, "credentialRevoke"))
        await fixture.node.stop()
    }

    @Test("A guest's credential provision and manifest are dropped (G9, G2)")
    func credentialProvisionAndManifestFromAGuestAreDropped() async throws {
        let fixture = try await SDKGuestFixture.start()
        await fixture.adapter.receiveCredentialProvision(
            SealedCredentialEnvelope(records: []), from: fixture.headlessGuest.deviceID)
        await fixture.adapter.receiveCredentialManifest(
            CredentialManifest(), from: fixture.headlessGuest.deviceID)
        let log = await Self.log(fixture)
        #expect(log.contains(
            "credentials: dropped 0 record(s) from guest \(fixture.headlessGuest.deviceID.prefix(8))"))
        #expect(await Self.logged(fixture, fixture.headlessGuest, "credentialManifest"))
        await fixture.node.stop()
    }

    @Test("A guest's materializing createProject reaches no dispatch delegate")
    func materializeFromAGuestReachesNoDelegate() async throws {
        let dispatch = FakeDispatchDelegate(createResult: WireProjectCreated(
            requestID: "materialize-request", projectID: ProjectID(rawValue: "project-peer"),
            acquisition: .materialized))
        let fixture = try await SDKGuestFixture.start(dispatchDelegate: dispatch)
        let request = WireCreateProjectRequest(
            gitURL: "", branch: "main", name: "Demo", requestID: "materialize-request",
            materialize: HydrangeaDispatchSeamTests.materializeSource())

        let answer = try await fixture.adapter.createProject(
            request, from: fixture.guestDeclaringMac.deviceID)
        #expect(answer.requestID == "materialize-request")
        #expect(answer.error == Self.refusal)
        #expect(answer.projectID == nil)
        #expect(await dispatch.recordedCreateCallCount() == 0)
        // The clone arm is refused too: a guest creates no project on this host.
        let clone = try await fixture.adapter.createProject(
            WireCreateProjectRequest(gitURL: "https://example.test/repo.git", requestID: "clone"),
            from: fixture.headlessGuest.deviceID)
        #expect(clone.error == Self.refusal)
        #expect(await Self.logged(fixture, fixture.guestDeclaringMac, "createProject"))

        // A member passes the backstop (whatever the node then answers).
        let member = try? await fixture.adapter.createProject(
            request, from: fixture.member.deviceID)
        #expect(member?.error != Self.refusal)
        #expect(!(await Self.logged(fixture, fixture.member, "createProject")))
        await fixture.node.stop()
    }

    @Test("A guest's acknowledged and direct starts are refused before dispatch")
    func startsFromAGuestAreRefused() async throws {
        let dispatch = FakeDispatchDelegate(runResult: WireChatStarted(
            requestID: "ignored", sessionID: SessionID(rawValue: "should-not-happen")))
        let fixture = try await SDKGuestFixture.start(dispatchDelegate: dispatch)
        let request = StartChatRequest(
            projectID: ProjectID(rawValue: "project-local"), message: "hi", requestID: "start-1")

        let acknowledged = await fixture.adapter.startChatAcknowledged(
            request, requestID: "start-1", from: fixture.guestDeclaringMac.deviceID)
        #expect(acknowledged == WireChatStarted(requestID: "start-1", error: Self.startRefusal))
        let direct = await fixture.adapter.startChatDirect(
            request, requestID: "start-2", from: fixture.headlessGuest.deviceID)
        #expect(direct == WireChatStarted(requestID: "start-2", error: Self.startRefusal))
        #expect(await dispatch.recordedRunCallCount() == 0)
        #expect(await fixture.runtime.delegate.directStarts().isEmpty)
        #expect(await Self.logged(fixture, fixture.guestDeclaringMac, "startChat"))
        #expect(await Self.logged(fixture, fixture.headlessGuest, "startChatDirect"))

        let member = await fixture.adapter.startChatAcknowledged(
            request, requestID: "start-3", from: fixture.member.deviceID)
        #expect(member.error != Self.startRefusal)
        // The member's start reached the dispatch delegate; the guests' never did.
        #expect(await dispatch.recordedRunCallCount() == 1)
        #expect(!(await Self.logged(fixture, fixture.member, "startChat")))
        await fixture.node.stop()
    }

    @Test("A guest's transfer offer stages nothing and is answered unauthorized")
    func transferOfferFromAGuestStagesNothing() async throws {
        let fixture = try await SDKGuestFixture.start()
        let offer = TransferOffer(
            transferID: "t-guest",
            record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s"), backend: .claudeCode, backendSessionID: nil,
                title: "t", branch: "nucleic/t", baseSHA: "b", model: nil, effort: nil,
                lastSeq: 1, createdAt: Date()),
            project: ProjectDescriptor(
                projectID: ProjectID(rawValue: "p"), name: "p", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [],
            backendPayloadItems: [])

        let replies = await fixture.adapter.receiveTransferOffer(
            offer, from: fixture.guestDeclaringMac.deviceID)
        #expect(replies == [.error(WireError(code: .unauthorized, message: Self.refusal))])
        #expect(await Self.logged(fixture, fixture.guestDeclaringMac, "transferOffer"))
        // A member's offer reaches the node's transfer engine, which answers for itself.
        let member = await fixture.adapter.receiveTransferOffer(offer, from: fixture.member.deviceID)
        #expect(member != [.error(WireError(code: .unauthorized, message: Self.refusal))])
        await fixture.node.stop()
    }

    @Test("A guest's agent login, app request, app events and typing never reach the host")
    func hostForwardsFromAGuestAreRefused() async throws {
        let fixture = try await SDKGuestFixture.start()
        let guest = fixture.headlessGuest
        let peer = SyncAppMessagePeer(
            deviceID: guest.deviceID, deviceName: guest.label, grantedScope: guest.scope)

        let sent = SDKGuestReplies()
        await fixture.adapter.beginAgentLogin(
            WireAgentLoginBegin(requestID: "login-1", provider: .claude),
            from: guest.deviceID, send: { await sent.record($0) })
        #expect(await sent.contains(.error(WireError(code: .unauthorized, message: Self.refusal))))

        await #expect(throws: WireError(code: .unauthorized, message: Self.refusal)) {
            try await fixture.adapter.handleAppRequest(
                SyncAppMessage(namespace: "com.example.app", body: .null), from: peer)
        }

        // A guest's app event stream finishes without forwarding anything. (Since T3 finding 6 the
        // host's stream is asked for synchronously, as for a member, and dropped by the relay.)
        var received = 0
        for await _ in fixture.adapter.appEvents(for: peer) { received += 1 }
        #expect(received == 0)

        await fixture.adapter.receiveComposerTyping(
            WireComposerTyping(sessionID: SessionID(rawValue: "s"), text: "x", active: true),
            from: guest.deviceID)
        await fixture.adapter.receiveIntelligenceResult(
            WireIntelligenceResult(id: "r"), from: guest.deviceID)
        let enrolled = SDKGuestReplies()
        await fixture.adapter.intelligenceWorkerConnected(
            deviceID: guest.deviceID, connectionID: "c1",
            profile: IntelligenceWorkerProfile(deviceClass: .desktop),
            send: { _ in await enrolled.record(.pong) })

        for verb in [
            "agentLoginBegin", "appRequest", "appEvents", "composerTyping",
            "intelligenceResult", "intelligenceWorker",
        ] {
            #expect(await Self.logged(fixture, guest, verb), "\(verb)")
        }
        // A member's app request passes the backstop and reaches the host bridge, whose own
        // answer is not the guest refusal.
        let memberPeer = SyncAppMessagePeer(
            deviceID: fixture.member.deviceID, deviceName: "m", grantedScope: .control)
        do {
            try await fixture.adapter.handleAppRequest(
                SyncAppMessage(namespace: "com.example.app", body: .null), from: memberPeer)
        } catch let error as WireError {
            #expect(error.message != Self.refusal)
        } catch {}
        #expect(!(await Self.logged(fixture, fixture.member, "appRequest")))
        await fixture.node.stop()
    }

    @Test("A guest is never served a lane, for any subject, and its lane acks are dropped")
    func laneVerbsFromAGuestAreRefused() async throws {
        let fixture = try await SDKGuestFixture.start()
        let subjects: [LaneSubject] = [
            .session(sessionID: SessionID(rawValue: "s-guest")),
            .projectRoot(projectUUID: UUID(), writerDeviceID: "node-test-host"),
            .lease(leaseID: UUID()),
        ]
        for guest in [fixture.guestDeclaringMac, fixture.headlessGuest] {
            for subject in subjects {
                let frames = SDKGuestLaneFrames()
                await fixture.adapter.laneFollow(
                    LaneFollowRequest(subject: subject),
                    from: SyncLanePeer(deviceID: guest.deviceID, grantedScope: guest.scope),
                    sink: { frame in await frames.record(frame); return true })
                #expect(await frames.ends() == [LaneEndReason.notDesignated], "\(subject)")
            }
            #expect(await Self.logged(fixture, guest, "laneFollow"))
            await fixture.adapter.laneAck(
                LaneAck(subject: subjects[0], epoch: 0, frameSeq: 0, appliedOpSeq: 0),
                from: SyncLanePeer(deviceID: guest.deviceID, grantedScope: guest.scope))
            #expect(await Self.logged(fixture, guest, "laneAck"))
        }
        // The node's own check (the adapter's backstop sits in front of it) refuses as well.
        let frames = SDKGuestLaneFrames()
        await fixture.node.serveLaneFollow(
            LaneFollowRequest(subject: subjects[1]),
            from: SyncLanePeer(
                deviceID: fixture.headlessGuest.deviceID, grantedScope: .view),
            sink: { frame in await frames.record(frame); return true })
        #expect(await frames.ends() == [LaneEndReason.notDesignated])
        await fixture.node.stop()
    }

    @Test("A guest cannot take, release or block on a lock, nor merge a roster")
    func lockAndRosterFromAGuestAreRefused() async throws {
        let fixture = try await SDKGuestFixture.start()
        let guest = fixture.guestDeclaringMac
        let lock = HydrangeaLockRequest(
            requestID: "lock-1", projectUUID: UUID(), domainRef: "refs/heads/main",
            sessionID: "s-guest", paths: ["Sources/a.swift"])
        #expect(await fixture.adapter.hydrangeaLockAcquire(lock, from: guest.deviceID) == .refused)
        #expect(await fixture.adapter.hydrangeaLockWouldBlock(lock, from: guest.deviceID))
        #expect(await fixture.adapter.hydrangeaLockRelease(lock, from: guest.deviceID) == false)
        #expect(await Self.logged(fixture, guest, "hydrangeaLockAcquire"))
        #expect(await Self.logged(fixture, guest, "hydrangeaLockRelease"))

        let before = await fixture.runtime.store(generation: 1).all().count
        await fixture.adapter.mergeMeshRoster(
            MeshRosterPush(members: [MeshMember(pinned: nodeTestDevice(id: "introduced-0000"))]),
            from: guest.deviceID)
        #expect(await fixture.runtime.store(generation: 1).all().count == before)
        #expect(await fixture.runtime.store(generation: 1).device("introduced-0000") == nil)
        #expect(await Self.logged(fixture, guest, "meshRoster"))
        await fixture.node.stop()
    }

    @Test("Each forward from a member passes the backstop with no G2")
    func memberSendersPassEveryBackstop() async throws {
        let fixture = try await SDKGuestFixture.start()
        let member = fixture.member
        let peer = SyncAppMessagePeer(
            deviceID: member.deviceID, deviceName: member.label, grantedScope: member.scope)
        await fixture.adapter.receiveCredentialManifest(CredentialManifest(), from: member.deviceID)
        await fixture.adapter.receiveComposerTyping(
            WireComposerTyping(sessionID: SessionID(rawValue: "s"), text: "x", active: true),
            from: member.deviceID)
        await fixture.adapter.receiveIntelligenceResult(
            WireIntelligenceResult(id: "r"), from: member.deviceID)
        let frames = SDKGuestLaneFrames()
        await fixture.adapter.laneFollow(
            LaneFollowRequest(subject: .session(sessionID: SessionID(rawValue: "s"))),
            from: SyncLanePeer(deviceID: member.deviceID, grantedScope: member.scope),
            sink: { frame in await frames.record(frame); return true })
        let events = Task { for await _ in fixture.adapter.appEvents(for: peer) {} }
        try await Task.sleep(for: .milliseconds(100))
        events.cancel()
        let log = await Self.log(fixture)
        #expect(!log.contains { $0.hasPrefix("mesh: guest \(member.deviceID.prefix(8))") })
        #expect(!log.contains { $0.hasPrefix("credentials: dropped") })
        await fixture.node.stop()
    }

    /// T3 finding 6: the adapter asks the host bridge for a member's app-event stream synchronously, as it did before
    /// the guest backstop, so a reply the host publishes right after the call (a phone's request answered at once
    /// after its `Welcome`) is not lost while the relay resolves the pin. A guest's relay still forwards nothing.
    @Test("A member's app events are subscribed at once; a guest's relay forwards nothing")
    func memberAppEventsAreSubscribedBeforeThePinIsResolved() async throws {
        let tap = AppEventsTap()
        let runtime = NodeTestRuntime(hostBridge: AppEventsHostBridge(tap: tap))
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        let granter = DeviceIdentity()
        let guest = try SDKGuestFixture.guestPin(
            id: "guesthdl-0000-0000", kind: .headless, grants: [.meshView], granter: granter)
        let member = nodeTestDevice(id: "membermac-000-0000")
        for pin in [guest, member] { await runtime.store(generation: 1).upsert(pin) }
        let adapter = runtime.bridge(generation: 1)
        let message = SyncAppMessage(namespace: "com.example.app", body: .null)

        let memberStream = adapter.appEvents(for: SyncAppMessagePeer(
            deviceID: member.deviceID, deviceName: member.label, grantedScope: .control))
        // Asked synchronously: the host's stream exists before `appEvents(for:)` returns…
        #expect(tap.subscribers(member.deviceID) == 1)
        // …so a reply published at once, before the relay has resolved the pin, is delivered.
        tap.yield(message, to: member.deviceID)
        tap.finish(member.deviceID)
        var delivered: [SyncAppMessage] = []
        for await event in memberStream { delivered.append(event) }
        #expect(delivered.count == 1)

        let guestStream = adapter.appEvents(for: SyncAppMessagePeer(
            deviceID: guest.deviceID, deviceName: guest.label, grantedScope: guest.scope))
        tap.yield(message, to: guest.deviceID)
        var forwarded = 0
        for await _ in guestStream { forwarded += 1 }
        #expect(forwarded == 0)
        #expect(await node.diagnostics.logSnapshot().map(\.message).contains {
            $0.hasPrefix(Self.refusedLine(guest, "appEvents"))
        })
        await node.stop()
    }

    /// T3 finding 7: `transferSession(_:to:)` carries a destination, and a destination pinned as a guest is refused
    /// before the node packages anything, whatever kind the guest declares.
    @Test("A device pinned as a guest is never a transfer destination")
    func transferToAGuestDestinationIsRefused() async throws {
        let fixture = try await SDKGuestFixture.start()
        for guest in [fixture.guestDeclaringMac, fixture.headlessGuest] {
            do {
                try await fixture.adapter.transferSession(
                    SessionID(rawValue: "s-local"), to: guest.deviceID)
                Issue.record("a transfer to guest \(guest.deviceID) was not refused")
            } catch let error as SessionTransferError {
                guard case .rejected = error else {
                    Issue.record("unexpected \(error)")
                    continue
                }
            }
            #expect(await Self.logged(fixture, guest, "transferSession"))
        }
        await fixture.node.stop()
    }
}

/// A host bridge whose app-event streams are made synchronously in `appEvents(for:)` and fed by the test (T3 finding
/// 6); everything else answers empty.
final class AppEventsTap: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [String: [AsyncStream<SyncAppMessage>.Continuation]] = [:]

    func stream(for deviceID: String) -> AsyncStream<SyncAppMessage> {
        let (stream, continuation) = AsyncStream<SyncAppMessage>.makeStream()
        lock.withLock { continuations[deviceID, default: []].append(continuation) }
        return stream
    }

    func subscribers(_ deviceID: String) -> Int { lock.withLock { continuations[deviceID]?.count ?? 0 } }

    func yield(_ message: SyncAppMessage, to deviceID: String) {
        for continuation in lock.withLock({ continuations[deviceID] ?? [] }) { continuation.yield(message) }
    }

    func finish(_ deviceID: String) {
        for continuation in lock.withLock({ continuations[deviceID] ?? [] }) { continuation.finish() }
    }
}

actor AppEventsHostBridge: SyncHostBridge {
    nonisolated let hostInfo = HostInfo(hostID: "app-events-host", hostName: "App Events Mac")
    nonisolated let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canRouteAppMessages: true)
    nonisolated let modelCatalog: WireModelCatalog = .empty
    nonisolated let tap: AppEventsTap

    init(tap: AppEventsTap) { self.tap = tap }

    nonisolated func appEvents(for peer: SyncAppMessagePeer) -> AsyncStream<SyncAppMessage> {
        tap.stream(for: peer.deviceID)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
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
    func hydrangeaLockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        false
    }
    func hydrangeaLockAcquire(_ request: HydrangeaLockRequest, from deviceID: String) async
        -> HydrangeaLockDecisionMsg.Outcome
    { .cancelled }
    func hydrangeaLockRelease(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        false
    }
    func broadcasts() async -> AsyncStream<HostBroadcast> { AsyncStream { _ in } }
    func credentialTombstones() async -> [CredentialTombstone]? { [] }
}

actor SDKGuestLaneFrames {
    private var frames: [LaneFrame] = []
    func record(_ frame: LaneFrame) { frames.append(frame) }
    func ends() -> [LaneEndReason] { frames.compactMap(\.end?.reason) }
}
