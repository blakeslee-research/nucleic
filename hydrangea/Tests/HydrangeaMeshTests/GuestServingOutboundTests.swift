import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// A host bridge that offers everything `SyncHost.register` pushes on connect (tenancy plan §7.1, table C): a
/// runner-pool credential, a credential need, credential tombstones and provider auth statuses. Everything else
/// answers empty. Also used by `PeerClientGuestDialTests` (a host whose first push after the welcome is a
/// `credentialRevoked`).
actor GuestOfferingBridge: SyncHostBridge {
    nonisolated let hostInfo = HostInfo(hostID: "offering-host", hostName: "Offering Mac")
    nonisolated let capabilities: WireCapabilities
    nonisolated let modelCatalog: WireModelCatalog = .empty
    private var broadcastContinuation: AsyncStream<HostBroadcast>.Continuation?

    static let tombstone = CredentialTombstone(
        kind: .claudeOAuth, deletedAt: Date(timeIntervalSince1970: 1_700_000_000),
        originDeviceID: "device-1")
    static let poolCredential = WireRunnerPoolCredential(
        poolID: "pool-1", secret: "pool-secret", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    static let need = WireCredentialNeed(
        kinds: [.claudeOAuth], sealingPublicKey: Data(repeating: 0x07, count: 32))
    static let authStatus = WireProviderAuthStatus(
        provider: .claude, name: "Claude", installed: true, authenticated: true,
        accountLabel: "owner@example.com")

    init(capabilities: WireCapabilities = GuestMeshFixture.hostCapabilities) {
        self.capabilities = capabilities
    }

    func credentialTombstones() async -> [CredentialTombstone]? { [Self.tombstone] }
    func runnerPoolCredential() async -> WireRunnerPoolCredential? { Self.poolCredential }
    func credentialNeed() async -> WireCredentialNeed? { Self.need }
    func providerAuthStatuses() async -> [WireProviderAuthStatus] { [Self.authStatus] }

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
    func broadcasts() async -> AsyncStream<HostBroadcast> {
        AsyncStream { continuation in broadcastContinuation = continuation }
    }
}

/// Tenancy plan §7.1.2 tables B, C and E through the production path: the fake bridge's broadcast stream fans out
/// through a real `SyncHost` to a real `ConnectionHandler`, and a real `SyncClient` records what reaches it.
@Suite struct GuestServingOutboundTests {
    private static func received(
        _ recorder: EventRecorder, _ predicate: @escaping @Sendable (SyncClient.Event) -> Bool
    ) async -> Bool {
        await recorder.hasBuffered(predicate)
    }

    // MARK: Table B

    /// The broadcasts table B never sends a guest: a member with the same capabilities receives each of them (the
    /// control), the strongest guest none.
    @Test func neverBroadcastsDoNotReachAGuest() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinStrongestGuest(guest)
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let guestConnection = await fixture.connect(guest)
        let memberConnection = await fixture.connect(member)
        _ = try #require(guestConnection.welcome)
        _ = try #require(memberConnection.welcome)

        let head = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: UUID(), stream: .history,
                sessionID: GuestMeshFixture.grantedSession.rawValue),
            manifestID: "manifest-1", ownerGeneration: 1, snapshotSeq: 1, keyMissing: false)
        let broadcasts: [HostBroadcast] = [
            .approvalResolved(ApprovalResolved(
                id: ApprovalID(rawValue: "approval-1"), decision: .allow(updatedInput: nil),
                decidedBy: "Mac", decidedAt: Date(timeIntervalSince1970: 2))),
            .macPairRequested(WireMacPairRequest(deviceID: "joiner", label: "Laptop")),
            .macPairResolved(deviceID: "joiner", approved: true),
            .settings(SyncedSettings(resolveApprovalsViaCloud: true)),
            .intelligenceCatalog(.empty),
            .hydrangeaHeadAdvanced(head),
            .hydrangeaStorageChanged(WireHydrangeaStoragePresence(
                hydrangeaStorageMode: .optimize, hydrangeaRemainingBudgetBytes: 1,
                hydrangeaAcceptsNewPlacements: true, hydrangeaAlwaysOn: false)),
            .hydrangeaLockLedgerAdvanced(head),
        ]
        for broadcast in broadcasts { await fixture.bridge.push(broadcast) }
        await fixture.broadcastBarrier(guestConnection)
        await fixture.broadcastBarrier(memberConnection)

        // The control: a member gets the account settings, the Mac-pair prompt and the lock pushes.
        #expect(await Self.received(memberConnection.recorder) {
            if case .settings = $0 { return true } else { return false }
        })
        #expect(await Self.received(memberConnection.recorder) {
            if case .macPairRequested = $0 { return true } else { return false }
        })
        // The guest gets none of them.
        let never: [@Sendable (SyncClient.Event) -> Bool] = [
            { if case .approvalResolved = $0 { return true } else { return false } },
            { if case .macPairRequested = $0 { return true } else { return false } },
            { if case .macPairResolved = $0 { return true } else { return false } },
            { if case .settings = $0 { return true } else { return false } },
            { if case .intelligenceCatalog = $0 { return true } else { return false } },
            { if case .hydrangeaHeadAdvanced = $0 { return true } else { return false } },
            { if case .hydrangeaStorageChanged = $0 { return true } else { return false } },
            { if case .hydrangeaLockLedgerAdvanced = $0 { return true } else { return false } },
        ]
        for predicate in never {
            #expect(!(await Self.received(guestConnection.recorder, predicate)))
        }
        await guestConnection.client.disconnect()
        await memberConnection.client.disconnect()
        await fixture.host.stop()
    }

    /// `sessionUpdated`, `transcriptReverted` and `sessionList` reach a guest only for its visible sessions. The guest
    /// lists its sessions first, as a client does after its `Welcome`: since T3 finding 4 a broadcast decides
    /// visibility from what this connection was last told, and a revert for a session the guest was never shown is
    /// not sent (it holds no copy to truncate).
    @Test func sessionBroadcastsAreFilteredToVisibleSessions() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)

        let granted = GuestMeshFixture.sessions[0]
        let other = GuestMeshFixture.sessions[1]
        await fixture.bridge.push(.sessionUpdated(other))
        await fixture.bridge.push(.transcriptReverted(other.sessionID, throughSeq: 0, revertEpoch: 1))
        await fixture.bridge.push(.sessionUpdated(granted))
        await fixture.bridge.push(.transcriptReverted(granted.sessionID, throughSeq: 0, revertEpoch: 1))
        await fixture.bridge.push(.sessionList(GuestMeshFixture.sessions))
        await fixture.broadcastBarrier(connection)

        #expect(await Self.received(connection.recorder) {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == GuestMeshFixture.grantedSession }
            return false
        })
        #expect(await Self.received(connection.recorder) {
            if case .transcriptReverted(let r) = $0 { return r.sessionID == GuestMeshFixture.grantedSession }
            return false
        })
        #expect(!(await Self.received(connection.recorder) {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == GuestMeshFixture.otherSession }
            return false
        }))
        #expect(!(await Self.received(connection.recorder) {
            if case .transcriptReverted(let r) = $0 { return r.sessionID == GuestMeshFixture.otherSession }
            return false
        }))
        #expect(await Self.received(connection.recorder) {
            if case .sessionList(let list) = $0 {
                return list.map(\.sessionID) == [GuestMeshFixture.grantedSession]
            }
            return false
        })
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: T3 finding 4: a guest's broadcasts ask the bridge for nothing

    /// `SyncHost.fanout` delivers to connections one after another, so a guest's filter is on every member's path.
    /// Once the guest has listed its sessions, `sessionUpdated`, `transcriptReverted` and `sessionList` broadcasts to
    /// it make no `sessionSummaries()` call and fetch no project keys, and are still filtered to its visible sessions.
    @Test func broadcastsToAViewGuestAskTheBridgeForNoSessionList() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(guest)
        let memberConnection = await fixture.connect(member)
        _ = try #require(connection.welcome)
        _ = try #require(memberConnection.welcome)
        await GuestMeshFixture.barrier(connection)
        let summariesCalls = await fixture.bridge.sessionSummariesCalls
        let keysCalls = await fixture.bridge.guestProjectKeysCalls

        let granted = GuestMeshFixture.sessions[0]
        let other = GuestMeshFixture.sessions[1]
        for _ in 0..<5 {
            await fixture.bridge.push(.sessionUpdated(granted))
            await fixture.bridge.push(.sessionUpdated(other))
            await fixture.bridge.push(.transcriptReverted(
                granted.sessionID, throughSeq: 0, revertEpoch: 1))
            await fixture.bridge.push(.transcriptReverted(
                other.sessionID, throughSeq: 0, revertEpoch: 1))
        }
        await fixture.bridge.push(.sessionList(GuestMeshFixture.sessions))
        await fixture.broadcastBarrier(connection)
        await fixture.broadcastBarrier(memberConnection)

        #expect(await fixture.bridge.sessionSummariesCalls == summariesCalls)
        #expect(await fixture.bridge.guestProjectKeysCalls == keysCalls)
        #expect(await Self.received(connection.recorder) {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == GuestMeshFixture.grantedSession }
            return false
        })
        #expect(await Self.received(connection.recorder) {
            if case .transcriptReverted(let r) = $0 { return r.sessionID == GuestMeshFixture.grantedSession }
            return false
        })
        #expect(!(await Self.received(connection.recorder) {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == GuestMeshFixture.otherSession }
            return false
        }))
        #expect(!(await Self.received(connection.recorder) {
            if case .transcriptReverted(let r) = $0 { return r.sessionID == GuestMeshFixture.otherSession }
            return false
        }))
        // The member, behind the guest in the fan-out, got everything.
        #expect(await Self.received(memberConnection.recorder) {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == GuestMeshFixture.otherSession }
            return false
        })
        await connection.client.disconnect()
        await memberConnection.client.disconnect()
        await fixture.host.stop()
    }

    /// A session of unknown visibility is never sent from the fan-out. A new one in a granted project is looked up
    /// once, off the fan-out path, and then reaches the guest; one that is not in the host's own list (a mirror) is
    /// looked up once and then left alone.
    @Test func sessionOfUnknownVisibilityIsLookedUpOnceOffTheFanOut() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)
        let base = await fixture.bridge.sessionSummariesCalls

        // A session created after the list, in the granted project: its first updates schedule one lookup.
        let created = GuestMeshFixture.summary(
            SessionID(rawValue: "session-created"), project: GuestMeshFixture.grantedProject)
        await fixture.bridge.setSessions(GuestMeshFixture.sessions + [created])
        for _ in 0..<3 { await fixture.bridge.push(.sessionUpdated(created)) }
        _ = await connection.recorder.waitFor {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == created.sessionID }
            return false
        }
        let afterCreated = await fixture.bridge.sessionSummariesCalls
        #expect(afterCreated > base)
        #expect(afterCreated <= base + 2)
        // Known now: later updates are sent with no lookup.
        await fixture.bridge.push(.sessionUpdated(created))
        await fixture.broadcastBarrier(connection)
        #expect(await fixture.bridge.sessionSummariesCalls == afterCreated)

        // A mirrored session (granted project, not in the host's own list): one lookup, never sent.
        let mirrored = GuestMeshFixture.summary(
            SessionID(rawValue: "session-mirrored"), project: GuestMeshFixture.grantedProject)
        await fixture.bridge.push(.sessionUpdated(mirrored))
        let looked = await poll {
            await fixture.bridge.sessionSummariesCalls > afterCreated ? [true] : []
        }
        #expect(looked.first == true)
        try await Task.sleep(for: .milliseconds(100))
        let afterMirrored = await fixture.bridge.sessionSummariesCalls
        for _ in 0..<3 { await fixture.bridge.push(.sessionUpdated(mirrored)) }
        await fixture.broadcastBarrier(connection)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await fixture.bridge.sessionSummariesCalls == afterMirrored)
        #expect(!(await Self.received(connection.recorder) {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == mirrored.sessionID }
            return false
        }))
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    /// The project keys are cached per connection and fetched again only when the dashboard's project set changes;
    /// then every visible session is re-checked, and a subscription to one whose project no longer maps to a granted
    /// key ends: its updates and reverts stop.
    @Test func projectKeysAreRefetchedWhenTheProjectSetChangesAndSubscriptionsRechecked() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)
        await connection.client.send(.subscribe(Subscribe(
            sessionID: GuestMeshFixture.grantedSession, sinceSeq: nil, verbosity: .full)))
        _ = await connection.recorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        let keysCalls = await fixture.bridge.guestProjectKeysCalls

        // The baseline project set: the first dashboard this connection sees fetches nothing.
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        // The granted key stops mapping to the project (a re-keyed repository, say), and the projects change.
        await fixture.bridge.setGuestProjectKeys([GuestMeshFixture.projectKeys[1]])
        await fixture.bridge.push(.dashboard(.empty))
        let refetched = await poll {
            await fixture.bridge.guestProjectKeysCalls == keysCalls + 1 ? [true] : []
        }
        #expect(refetched.first == true)
        // T4: the re-read happens in the host's task, which applies the keys to this connection and sends the guest a
        // catch-up list and dashboard (until then nothing key-dependent reaches it). Wait for both, so that what follows
        // is judged against the new keys and the barrier below is still a barrier.
        _ = await connection.recorder.waitFor {
            if case .sessionList(let list) = $0 { return list.isEmpty } else { return false }
        }
        _ = await connection.recorder.waitFor {
            if case .dashboard = $0 { return true } else { return false }
        }
        await fixture.bridge.push(.sessionUpdated(GuestMeshFixture.sessions[0]))
        await fixture.bridge.push(.transcriptReverted(
            GuestMeshFixture.grantedSession, throughSeq: 0, revertEpoch: 2))
        // A list broadcast after them is the barrier (the fan-out is in order), and is empty now.
        await fixture.bridge.push(.sessionList(GuestMeshFixture.sessions))
        let barrier = await connection.recorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
        guard case .sessionList(let list) = barrier else { Issue.record("not a list"); return }
        #expect(list.isEmpty)

        #expect(await fixture.bridge.guestProjectKeysCalls == keysCalls + 1)
        #expect(!(await Self.received(connection.recorder) {
            if case .transcriptReverted(let r) = $0 { return r.revertEpoch == 2 }
            return false
        }))
        #expect(!(await Self.received(connection.recorder) {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == GuestMeshFixture.grantedSession }
            return false
        }))
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    /// The next event that matches, waiting at most `timeout`: a bounded `waitFor` (new T4 tests only).
    private static func nextEvent(
        _ connection: GuestMeshFixture.Connection, timeout: Duration = .seconds(5),
        where predicate: @escaping @Sendable (SyncClient.Event) -> Bool
    ) async -> SyncClient.Event? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await connection.recorder.hasBuffered(predicate) {
                return await connection.recorder.waitFor(predicate)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// What a guest must not be sent while its project keys are stale: everything that depends on them.
    private static func dependsOnKeys(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .events, .sessionUpdated, .transcriptReverted, .sessionList, .dashboard: return true
        default: return false
        }
    }

    /// T4: between a dashboard that changed the project set and the re-read keys reaching the connection, the guest is
    /// sent nothing that depends on the keys (it fails closed, not open); nothing withheld is replayed; and once the keys
    /// are applied the guest is caught up with exactly its grant. The host's re-read is held at a gate in the fake bridge,
    /// so the window is open for as long as the test needs.
    @Test func staleKeysWindowSendsAGuestNothingThatDependsOnThem() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(guest)
        let memberConnection = await fixture.connect(member)
        _ = try #require(connection.welcome)
        _ = try #require(memberConnection.welcome)
        await GuestMeshFixture.barrier(connection)
        await connection.client.send(.subscribe(Subscribe(
            sessionID: GuestMeshFixture.grantedSession, sinceSeq: nil, verbosity: .full)))
        _ = await connection.recorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        // The baseline project set, delivered; then the keys change and the re-read is held at the gate.
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        _ = await connection.recorder.waitFor {
            if case .dashboard = $0 { return true } else { return false }
        }
        await fixture.bridge.setGuestProjectKeys([GuestMeshFixture.projectKeys[1]])
        await fixture.bridge.holdGuestProjectKeys()
        await fixture.bridge.push(.dashboard(.empty))
        // The host's task is at the gate with the read: the connection is stale, and the read has not landed.
        let held = await poll { () -> [Int] in
            let waiting = await fixture.bridge.guestProjectKeysWaiting
            return waiting > 0 ? [waiting] : []
        }
        #expect(held == [1])

        // A broadcast pushed in the window: events, an update, a revert, a list and a dashboard. None reaches the guest.
        let granted = GuestMeshFixture.sessions[0]
        let event = AgentEvent(
            sessionID: granted.sessionID, seq: 2, at: Date(timeIntervalSince1970: 2), backend: .claudeCode,
            nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m", text: "withheld", isPartial: false)))
        await fixture.bridge.push(.events(granted.sessionID, [event]))
        await fixture.bridge.push(.sessionUpdated(granted))
        await fixture.bridge.push(.transcriptReverted(granted.sessionID, throughSeq: 0, revertEpoch: 3))
        await fixture.bridge.push(.sessionList(GuestMeshFixture.sessions))
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        // A sentinel: once the member has it, every broadcast before it has been through the guest's gate.
        let sentinel = GuestMeshFixture.sessions[1]
        await fixture.bridge.push(.sessionUpdated(sentinel))
        _ = await memberConnection.recorder.waitFor {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == sentinel.sessionID }
            return false
        }
        // Frames already sent to the guest have had time to arrive (the member has the sentinel, and the guest's pipe is
        // in order), so what the guest's recorder holds is all it was sent.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!(await Self.received(connection.recorder, Self.dependsOnKeys)),
                "a key-dependent message reached the guest while its keys were stale")

        // The re-read lands: the keys are applied, and the guest is caught up with a list and a dashboard that hold nothing
        // of the project it no longer has. Nothing withheld is replayed.
        await fixture.bridge.releaseGuestProjectKeys()
        let list = await Self.nextEvent(connection) {
            if case .sessionList = $0 { return true } else { return false }
        }
        guard case .sessionList(let caughtUp) = list else { Issue.record("no catch-up list"); return }
        #expect(caughtUp.isEmpty)
        let dashboard = await Self.nextEvent(connection) {
            if case .dashboard = $0 { return true } else { return false }
        }
        guard case .dashboard(let caughtUpDashboard) = dashboard else {
            Issue.record("no catch-up dashboard"); return
        }
        #expect(caughtUpDashboard.projects.isEmpty)
        // A broadcast pushed after is judged by the new keys: the session is not the guest's any more.
        await fixture.bridge.push(.sessionUpdated(granted))
        await fixture.bridge.push(.sessionUpdated(sentinel))
        _ = await memberConnection.recorder.waitFor {
            if case .sessionUpdated(let s) = $0 { return s.sessionID == sentinel.sessionID }
            return false
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!(await Self.received(connection.recorder) {
            switch $0 {
            case .events, .sessionUpdated, .transcriptReverted: return true
            default: return false
            }
        }))
        await connection.client.disconnect()
        await memberConnection.client.disconnect()
        await fixture.host.stop()
    }

    /// T4: a stale period ends with the host's next read whether or not the keys changed: the guest is caught up, keeps
    /// the session it still may see, and its open subscription still delivers.
    @Test func staleKeysThatTurnOutUnchangedCatchTheGuestUpAndKeepItsSubscription() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)
        await connection.client.send(.subscribe(Subscribe(
            sessionID: GuestMeshFixture.grantedSession, sinceSeq: nil, verbosity: .full)))
        _ = await connection.recorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        _ = await connection.recorder.waitFor {
            if case .dashboard = $0 { return true } else { return false }
        }

        // The project set changes, the keys do not: the guest is held, then caught up.
        await fixture.bridge.push(.dashboard(.empty))
        let list = await Self.nextEvent(connection) {
            if case .sessionList = $0 { return true } else { return false }
        }
        guard case .sessionList(let caughtUp) = list else { Issue.record("no catch-up list"); return }
        #expect(caughtUp.map(\.sessionID) == [GuestMeshFixture.grantedSession])
        let catchUpDashboard = await Self.nextEvent(connection) {
            if case .dashboard = $0 { return true } else { return false }
        }
        #expect(catchUpDashboard != nil)
        let event = AgentEvent(
            sessionID: GuestMeshFixture.grantedSession, seq: 2, at: Date(timeIntervalSince1970: 2),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m", text: "delivered", isPartial: false)))
        await fixture.bridge.push(.events(GuestMeshFixture.grantedSession, [event]))
        let delivered = await Self.nextEvent(connection) {
            if case .events(let batch) = $0 { return batch.sessionID == GuestMeshFixture.grantedSession }
            return false
        }
        guard case .events = delivered else { Issue.record("the subscription did not deliver"); return }
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: Table E

    private static func cast(_ channel: String, origin: String, seq: UInt64) -> WireCast {
        WireCast(
            originHostID: origin, channel: channel, castSeq: seq, mode: .stream, typeID: "t.v1",
            payload: Data([UInt8(truncatingIfNeeded: seq)]),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// Table E, catch-up and live: `runner.presence` is admitted for a guest with `mesh.view` or `mesh.dispatch`;
    /// `activity`, `messages`, `composer.typing` and a channel this build does not name are not.
    @Test func castChannelsAreFilteredForAGuest() async throws {
        let fixture = try await GuestMeshFixture.make()
        let origin = String(repeating: "ab", count: 32)
        let channels = [
            MeshCastChannel.runnerPresence, MeshCastChannel.activity, MeshCastChannel.messages,
            MeshCastChannel.composerTyping, "vendor.unknown",
        ]
        var batches: [String: [CastCatchUp]] = [:]
        for channel in channels {
            batches["\(origin)/\(channel)"] = [CastCatchUp(
                originHostID: origin, channel: channel, mode: .stream, batchIndex: 0,
                casts: [Self.cast(channel, origin: origin, seq: 1)], complete: true, tipSeq: 1)]
        }
        await fixture.bridge.setCastCatchUp(
            tips: channels.map {
                CastTip(originHostID: origin, channel: $0, mode: .stream, tipSeq: 1, floorSeq: 1)
            },
            batches: batches)
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)

        await connection.client.send(.castSubscribe(CastSubscribe()))
        _ = await connection.recorder.waitFor {
            if case .castCatchUp(let c) = $0 { return c.channel == MeshCastChannel.runnerPresence }
            return false
        }
        for channel in channels {
            await fixture.bridge.push(.casts([Self.cast(channel, origin: origin, seq: 2)]))
        }
        await fixture.broadcastBarrier(connection)

        for channel in channels.dropFirst() {
            #expect(!(await Self.received(connection.recorder) {
                if case .castCatchUp(let c) = $0 { return c.channel == channel }
                return false
            }))
            #expect(!(await Self.received(connection.recorder) {
                if case .casts(let batch) = $0 { return batch.casts.contains { $0.channel == channel } }
                return false
            }))
        }
        #expect(await Self.received(connection.recorder) {
            if case .casts(let batch) = $0 {
                return batch.casts.map(\.channel) == [MeshCastChannel.runnerPresence]
            }
            return false
        })
        // The catch-up for refused channels was never asked of the bridge.
        let asked = await fixture.bridge.castCatchUpRequests.map { $0.channel }
        #expect(asked == [MeshCastChannel.runnerPresence])
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: Table C

    /// Table C: the pushes `SyncHost.register` makes on connect (pool credential, credential need, credential
    /// tombstones, provider auth statuses) never reach a guest, and its `Welcome` carries no synced settings; a member
    /// on the same host gets every one (the control). A guest offering intelligence is not enrolled.
    @Test func registerPushesNeverReachAGuest() async throws {
        let bridge = GuestOfferingBridge()
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)
        let fixture = GuestMeshFixture(
            hostIdentity: hostIdentity, bridge: FakeSyncBridge(), store: store, host: host,
            listener: listener)
        let guest = DeviceIdentity()
        try await fixture.pinStrongestGuest(guest)
        let member = DeviceIdentity()
        await fixture.pinMember(member)

        let memberConnection = await fixture.connect(member)
        let memberWelcome = try #require(memberConnection.welcome)
        #expect(memberWelcome.settings != nil)
        let registerPushes: [@Sendable (SyncClient.Event) -> Bool] = [
            { if case .runnerPoolCredential = $0 { return true } else { return false } },
            { if case .credentialNeeded = $0 { return true } else { return false } },
            { if case .credentialRevoked = $0 { return true } else { return false } },
            { if case .agentAuthStatus = $0 { return true } else { return false } },
        ]
        for predicate in registerPushes {
            _ = await memberConnection.recorder.waitFor(predicate)
        }

        let guestConnection = await fixture.connect(guest)
        let guestWelcome = try #require(guestConnection.welcome)
        #expect(guestWelcome.settings == nil)
        #expect(guestWelcome.intelligence == .empty)
        // Let the register pushes (each its own task) run, then flush the pipe.
        try await Task.sleep(for: .milliseconds(200))
        await GuestMeshFixture.barrier(guestConnection)
        // And the later fan-outs: a credential update to the guest, a revocation and auth status to everyone.
        let pushed = await host.pushCredentialUpdate(
            to: guest.hostID, SealedCredentialEnvelope(records: []))
        #expect(pushed)
        await host.broadcastCredentialRevocation([GuestOfferingBridge.tombstone])
        await host.broadcastAgentAuthStatus([GuestOfferingBridge.authStatus])
        await GuestMeshFixture.barrier(guestConnection)
        let neverToAGuest: [@Sendable (SyncClient.Event) -> Bool] = [
            { if case .runnerPoolCredential = $0 { return true } else { return false } },
            { if case .credentialNeeded = $0 { return true } else { return false } },
            { if case .credentialRevoked = $0 { return true } else { return false } },
            { if case .credentialUpdate = $0 { return true } else { return false } },
            { if case .agentAuthStatus = $0 { return true } else { return false } },
            { if case .intelligenceRequest = $0 { return true } else { return false } },
            { if case .settings = $0 { return true } else { return false } },
        ]
        for predicate in neverToAGuest {
            #expect(!(await Self.received(guestConnection.recorder, predicate)))
        }
        await memberConnection.client.disconnect()
        await guestConnection.client.disconnect()
        await host.stop()
    }

    // MARK: Owed snapshots (critic)

    /// The server end of a `MemoryChannel` pair whose reported write backlog the test sets.
    private final class BackloggedChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let lock = NSLock()
        private var backlog = 0

        init(_ inner: MemoryChannel) { self.inner = inner }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { .lan }
        var outboundBacklogBytes: Int? { lock.withLock { backlog } }
        func setBacklog(_ bytes: Int) { lock.withLock { backlog = bytes } }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) { inner.send(frame) }
        func close() { inner.close() }
    }

    /// Critic, table B: a guest that drains slowly makes the host owe it a `sessionList` and a `dashboard`; the copies
    /// re-read from the bridge once the backlog drains pass the same guest filter as a reply.
    @Test func owedSnapshotsAreFilteredForAGuest() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        var server: BackloggedChannel?
        let connection = await fixture.connect(guest) { channel in
            let wrapped = BackloggedChannel(channel)
            server = wrapped
            return wrapped
        }
        _ = try #require(connection.welcome)
        let backlogged = try #require(server)

        backlogged.setBacklog(ConnectionHandler.snapshotDeferBacklogBytes + 1)
        await fixture.bridge.push(.sessionList(GuestMeshFixture.sessions))
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        try await Task.sleep(for: ConnectionHandler.snapshotFlushInterval * 3)
        #expect(!(await Self.received(connection.recorder) {
            if case .sessionList = $0 { return true } else { return false }
        }))

        backlogged.setBacklog(0)
        let list = await connection.recorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
        guard case .sessionList(let summaries) = list else { Issue.record("not a list"); return }
        #expect(summaries.map(\.sessionID) == [GuestMeshFixture.grantedSession])
        let dashboardEvent = await connection.recorder.waitFor {
            if case .dashboard = $0 { return true } else { return false }
        }
        guard case .dashboard(let dashboard) = dashboardEvent else { return }
        #expect(dashboard.projects.map(\.id.rawValue) == [GuestMeshFixture.grantedProject])
        #expect(dashboard.projects.allSatisfy { $0.rootPath == nil })
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: Pure policy

    @Test func policyDecisions() throws {
        let issuer = DeviceIdentity()
        func grant(_ grants: [DeviceGrant], _ projects: [String]) throws -> GuestGrant {
            try GuestGrant.issue(
                to: "guest", terms: GuestGrantTerms(grants: grants, projects: projects),
                revision: 1, grantedAtMilliseconds: 1_000, by: issuer)
        }
        let keys = GuestMeshFixture.projectKeys
        let view = try grant([.meshView], [GuestMeshFixture.grantedKey])
        let dispatch = try grant([.meshDispatch], [GuestGrant.allProjects])
        let runner = try grant([.meshRunner], [GuestGrant.allProjects])

        #expect(GuestServingPolicy.mayView(
            projectID: GuestMeshFixture.grantedProject, grant: view, projectKeys: keys))
        #expect(!GuestServingPolicy.mayView(
            projectID: GuestMeshFixture.otherProject, grant: view, projectKeys: keys))
        #expect(!GuestServingPolicy.mayView(
            projectID: GuestMeshFixture.unkeyedProject, grant: view, projectKeys: keys))
        #expect(!GuestServingPolicy.mayView(
            projectID: GuestMeshFixture.grantedProject, grant: dispatch, projectKeys: keys))
        #expect(!GuestServingPolicy.mayView(
            projectID: GuestMeshFixture.grantedProject, grant: nil, projectKeys: keys))

        for namespace in ["org.hydrangea.workspace.lease", "com.nucleic.view.terminal", "x.y"] {
            #expect(!GuestServingPolicy.admitsLiveView(namespace: namespace, grant: view))
        }
        #expect(GuestServingPolicy.admitsCastChannel(MeshCastChannel.runnerPresence, grant: view))
        #expect(GuestServingPolicy.admitsCastChannel(MeshCastChannel.runnerPresence, grant: dispatch))
        #expect(!GuestServingPolicy.admitsCastChannel(MeshCastChannel.runnerPresence, grant: runner))
        #expect(!GuestServingPolicy.admitsCastChannel(MeshCastChannel.runnerPresence, grant: nil))
        for channel in [
            MeshCastChannel.activity, MeshCastChannel.messages, MeshCastChannel.composerTyping,
            "vault.audit", "anything.else",
        ] {
            #expect(!GuestServingPolicy.admitsCastChannel(channel, grant: view))
        }
    }
}
