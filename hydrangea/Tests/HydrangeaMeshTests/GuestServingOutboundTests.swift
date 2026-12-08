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

    // MARK: Table E

    // MARK: Table C

    // MARK: Owed snapshots (critic)

    // MARK: Pure policy

}
