import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// A host bridge for the vault transport tests: it offers a credential need and tombstones that mix vault and other kinds
/// (`SyncHost.register` pushes both on connect), and records the credential messages its clients send it.
actor VaultCredentialBridge: SyncHostBridge {
    nonisolated let hostInfo = HostInfo(hostID: "vault-host", hostName: "Vault Mac")
    nonisolated let capabilities: WireCapabilities
    nonisolated let modelCatalog: WireModelCatalog = .empty
    private var broadcastContinuation: AsyncStream<HostBroadcast>.Continuation?
    private let offeredNeed: WireCredentialNeed?
    private let offeredTombstones: [CredentialTombstone]

    private(set) var manifests: [CredentialManifest] = []
    private(set) var provisions: [SealedCredentialEnvelope] = []
    private(set) var revocations: [[CredentialTombstone]] = []

    init(
        holdsVaultEntries: Bool, need: WireCredentialNeed? = nil, tombstones: [CredentialTombstone] = []
    ) {
        capabilities = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
            canReceiveSealedCredentials: true, canRevokeCredentials: true,
            canHoldGuests: true, canEnforceGuests: true, canHoldVaultEntries: holdsVaultEntries)
        offeredNeed = need
        offeredTombstones = tombstones
    }

    func credentialNeed() async -> WireCredentialNeed? { offeredNeed }
    func credentialTombstones() async -> [CredentialTombstone]? { offeredTombstones }
    func receiveCredentialManifest(_ manifest: CredentialManifest, from deviceID: String) async {
        manifests.append(manifest)
    }
    func receiveCredentialProvision(_ envelope: SealedCredentialEnvelope, from deviceID: String) async {
        provisions.append(envelope)
    }
    func receiveCredentialRevocation(_ tombstones: [CredentialTombstone], from deviceID: String) async {
        revocations.append(tombstones)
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
    func broadcasts() async -> AsyncStream<HostBroadcast> {
        AsyncStream { continuation in broadcastContinuation = continuation }
    }
}

/// Credential vault V2, part W1 (vault plan §6.1.5): a device without `canHoldVaultEntries` is never sent a vault kind in
/// a manifest, a need, an update or a revocation, whichever path builds the message, while every other kind passes
/// unchanged; a guest receives nothing from the vault whatever it advertises (T3 N1, §6.1.1 item 8a). Both directions
/// through the production path: `SyncHost` and `ConnectionHandler` to a real `SyncClient` (host to client), and a real
/// `PeerClient` dialing a real `SyncHost` (client to host).
@Suite struct VaultTransportFilterTests {
    static let vault = CredentialKind.vaultEntry(UUID(uuidString: "11111111-2222-4333-8444-555555555555")!)
    /// A malformed vault kind: no entry id, still a vault kind, so it is filtered like one.
    static let malformed = CredentialKind(rawValue: "vault-entry/11111111-2222-4333-8444-55555555555X")
    static let stamp = Date(timeIntervalSince1970: 1_800_000_000)
    static let sealingKey = Data(repeating: 0x07, count: 32)

    static let mixedNeed = WireCredentialNeed(
        kinds: [.claudeOAuth, vault, malformed], sealingPublicKey: sealingKey)
    static func tombstone(_ kind: CredentialKind) -> CredentialTombstone {
        CredentialTombstone(kind: kind, deletedAt: stamp, originDeviceID: "origin")
    }
    static let mixedTombstones = [tombstone(.claudeOAuth), tombstone(vault), tombstone(malformed)]
    static func record(_ kind: CredentialKind) -> SealedCredentialRecord {
        SealedCredentialRecord(
            kind: kind, updatedAt: stamp,
            box: SealedCredentialBox(ephemeralPublicKey: Data(repeating: 1, count: 32), ciphertext: Data([1, 2, 3])))
    }
    static func envelope(_ kinds: [CredentialKind]) -> SealedCredentialEnvelope {
        SealedCredentialEnvelope(records: kinds.map(record))
    }

    // MARK: - Host to client (`ConnectionHandler`, `SyncHost`)

    private static func hostFixture() async throws -> (GuestMeshFixture, SyncHost) {
        let bridge = VaultCredentialBridge(holdsVaultEntries: true, need: mixedNeed, tombstones: mixedTombstones)
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)
        let fixture = GuestMeshFixture(
            hostIdentity: hostIdentity, bridge: FakeSyncBridge(), store: store, host: host, listener: listener)
        return (fixture, host)
    }

    private static func caps(holdsVaultEntries: Bool) -> WireClientCapabilities {
        WireClientCapabilities(
            mesh: 1, canHost: true, canRunAgents: true, canSyncRoster: true, canCast: true,
            canHoldGuests: true, canEnforceGuests: true, canHoldVaultEntries: holdsVaultEntries)
    }

    private static func needKinds(_ event: SyncClient.Event) -> [CredentialKind]? {
        if case .credentialNeeded(let need) = event { return need.kinds }
        return nil
    }
    private static func updateKinds(_ event: SyncClient.Event) -> [CredentialKind]? {
        if case .credentialUpdate(let envelope) = event { return envelope.records.map(\.kind) }
        return nil
    }
    private static func revokedKinds(_ event: SyncClient.Event) -> [CredentialKind]? {
        if case .credentialRevoked(let tombstones) = event { return tombstones.map(\.kind) }
        return nil
    }
    /// Whether any credential message still buffered names a vault kind or is empty.
    private static func bufferedVaultOrEmpty(_ recorder: EventRecorder) async -> Bool {
        await recorder.hasBuffered { event in
            guard let kinds = Self.needKinds(event) ?? Self.updateKinds(event) ?? Self.revokedKinds(event)
            else { return false }
            return kinds.isEmpty || kinds.contains(where: \.isVaultEntry)
        }
    }

    /// A member without the bit: the post-hello need and tombstone pushes, an update, a later need and a revocation fan-out
    /// each arrive without their vault kinds (the malformed one included); a message made only of vault kinds is not sent
    /// at all. Each absence is checked after a control message of the same verb, sent by the same path, has landed.
    @Test func hostSendsNoVaultKindToAMemberWithoutTheBit() async throws {
        let (fixture, host) = try await Self.hostFixture()
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(member, caps: Self.caps(holdsVaultEntries: false))
        _ = try #require(connection.welcome)
        #expect(!(await host.clientAdvertisesVaultEntries(member.hostID)))

        let need = await connection.recorder.waitFor { Self.needKinds($0) != nil }
        #expect(Self.needKinds(need) == [.claudeOAuth])
        let revoked = await connection.recorder.waitFor { Self.revokedKinds($0) != nil }
        #expect(Self.revokedKinds(revoked) == [.claudeOAuth])

        #expect(await host.pushCredentialUpdate(to: member.hostID, Self.envelope([.githubToken, Self.vault, Self.malformed])))
        let update = await connection.recorder.waitFor { Self.updateKinds($0) != nil }
        #expect(Self.updateKinds(update) == [.githubToken])

        // Vault-only messages on every host-to-client path, then a control of each verb on the same path.
        #expect(await host.pushCredentialUpdate(to: member.hostID, Self.envelope([Self.vault, Self.malformed])))
        #expect(await host.pushCredentialNeed(
            to: member.hostID, WireCredentialNeed(kinds: [Self.vault, Self.malformed], sealingPublicKey: Self.sealingKey)))
        // Through the node's path (vault kinds kept), so the handler's own filter is what is tested.
        await host.broadcastCredentialRevocationKeepingVaultKinds(
            [Self.tombstone(Self.vault), Self.tombstone(Self.malformed)])
        #expect(await host.pushCredentialUpdate(to: member.hostID, Self.envelope([.codexAuth])))
        #expect(await host.pushCredentialNeed(
            to: member.hostID, WireCredentialNeed(kinds: [.codexAuth], sealingPublicKey: Self.sealingKey)))
        await host.broadcastCredentialRevocation([Self.tombstone(.codexAuth)])
        _ = await connection.recorder.waitFor { Self.updateKinds($0) == [.codexAuth] }
        _ = await connection.recorder.waitFor { Self.needKinds($0) == [.codexAuth] }
        _ = await connection.recorder.waitFor { Self.revokedKinds($0) == [.codexAuth] }
        await GuestMeshFixture.barrier(connection)
        #expect(!(await Self.bufferedVaultOrEmpty(connection.recorder)))

        await connection.client.disconnect()
        await host.stop()
    }

    /// The control: a member with the bit gets every message unchanged, vault-only ones included.
    @Test func hostSendsVaultKindsUnchangedToAMemberWithTheBit() async throws {
        let (fixture, host) = try await Self.hostFixture()
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(member, caps: Self.caps(holdsVaultEntries: true))
        _ = try #require(connection.welcome)
        #expect(await host.clientAdvertisesVaultEntries(member.hostID))

        let need = await connection.recorder.waitFor { Self.needKinds($0) != nil }
        #expect(Self.needKinds(need) == Self.mixedNeed.kinds)
        let revoked = await connection.recorder.waitFor { Self.revokedKinds($0) != nil }
        #expect(Self.revokedKinds(revoked) == Self.mixedTombstones.map(\.kind))

        let mixed: [CredentialKind] = [.githubToken, Self.vault, Self.malformed]
        #expect(await host.pushCredentialUpdate(to: member.hostID, Self.envelope(mixed)))
        let update = await connection.recorder.waitFor { Self.updateKinds($0) != nil }
        #expect(Self.updateKinds(update) == mixed)
        #expect(await host.pushCredentialNeed(
            to: member.hostID, WireCredentialNeed(kinds: [Self.vault], sealingPublicKey: Self.sealingKey)))
        let vaultNeed = await connection.recorder.waitFor { Self.needKinds($0) != nil }
        #expect(Self.needKinds(vaultNeed) == [Self.vault])
        await host.broadcastCredentialRevocationKeepingVaultKinds([Self.tombstone(Self.vault)])
        let vaultRevoked = await connection.recorder.waitFor { Self.revokedKinds($0) != nil }
        #expect(Self.revokedKinds(vaultRevoked) == [Self.vault])

        await connection.client.disconnect()
        await host.stop()
    }

    /// Hardening 4: the embedder's broadcast (`SyncHost.broadcastCredentialRevocation`, public, what the app calls) never
    /// carries a vault kind, a malformed one included, even to a member holding the bit; a vault deletion is gossiped only
    /// through the node's replicator path. Ordinary kinds pass unchanged.
    @Test func theEmbeddersBroadcastDropsVaultKindsEvenForAMemberWithTheBit() async throws {
        let (fixture, host) = try await Self.hostFixture()
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(member, caps: Self.caps(holdsVaultEntries: true))
        _ = try #require(connection.welcome)
        // The post-hello push (the bridge's own tombstone list) is unaffected.
        let registered = await connection.recorder.waitFor { Self.revokedKinds($0) != nil }
        #expect(Self.revokedKinds(registered) == Self.mixedTombstones.map(\.kind))

        await host.broadcastCredentialRevocation([Self.tombstone(Self.vault), Self.tombstone(Self.malformed)])
        await host.broadcastCredentialRevocation([Self.tombstone(.githubToken), Self.tombstone(Self.vault)])
        let mixed = await connection.recorder.waitFor { Self.revokedKinds($0) != nil }
        #expect(Self.revokedKinds(mixed) == [.githubToken])
        // The control: the node's path still carries the vault kind to the same member.
        await host.broadcastCredentialRevocationKeepingVaultKinds([Self.tombstone(Self.vault)])
        let kept = await connection.recorder.waitFor { Self.revokedKinds($0) != nil }
        #expect(Self.revokedKinds(kept) == [Self.vault])
        await GuestMeshFixture.barrier(connection)
        #expect(!(await connection.recorder.hasBuffered { Self.revokedKinds($0) != nil }))

        await connection.client.disconnect()
        await host.stop()
    }

    /// A guest holding `credentials.receive` for every vault kind, advertising the bit, receives no vault record, need or
    /// tombstone, and nothing else on these verbs either (T3 N1 stays in front of the vault filter).
    @Test func guestWithTheBitReceivesNothingFromTheVault() async throws {
        let (fixture, host) = try await Self.hostFixture()
        let guest = DeviceIdentity()
        let grant = try GuestGrant.issue(
            to: guest.hostID,
            terms: GuestGrantTerms(grants: [.credentialsReceive], kinds: [CredentialKind.vaultEntryPrefix + "*"]),
            revision: 1, grantedAtMilliseconds: 1_001, by: fixture.hostIdentity)
        await fixture.store.upsert(GuestMeshFixture.pin(
            guest, kind: .mac, trust: .guest, grant: grant, scope: grant.scopeFloor))
        let member = DeviceIdentity()
        await fixture.pinMember(member)

        // The control: a member on the same host gets the register pushes.
        let memberConnection = await fixture.connect(member, caps: Self.caps(holdsVaultEntries: true))
        _ = try #require(memberConnection.welcome)
        _ = await memberConnection.recorder.waitFor { Self.needKinds($0) != nil }
        _ = await memberConnection.recorder.waitFor { Self.revokedKinds($0) != nil }

        let connection = await fixture.connect(guest, caps: Self.caps(holdsVaultEntries: true))
        _ = try #require(connection.welcome)
        try await Task.sleep(for: .milliseconds(200))  // the register pushes each run in their own task
        await GuestMeshFixture.barrier(connection)
        _ = await host.pushCredentialUpdate(to: guest.hostID, Self.envelope([Self.vault]))
        _ = await host.pushCredentialNeed(
            to: guest.hostID, WireCredentialNeed(kinds: [Self.vault], sealingPublicKey: Self.sealingKey))
        await host.broadcastCredentialRevocationKeepingVaultKinds([Self.tombstone(Self.vault)])
        await GuestMeshFixture.barrier(connection)
        #expect(!(await connection.recorder.hasBuffered {
            Self.needKinds($0) != nil || Self.updateKinds($0) != nil || Self.revokedKinds($0) != nil
        }))

        await memberConnection.client.disconnect()
        await connection.client.disconnect()
        await host.stop()
    }

    @Test func hostReportsNoBitForADeviceNotConnected() async throws {
        let (_, host) = try await Self.hostFixture()
        #expect(!(await host.clientAdvertisesVaultEntries("not-connected")))
        #expect(!(await host.pushCredentialNeed(to: "not-connected", Self.mixedNeed)))
        await host.stop()
    }

    // MARK: - Client to host (`PeerClient`)

    /// One dialed host: a `SyncHost` over `VaultCredentialBridge` that admits the dialer as a member Mac.
    private struct HostEnd {
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let bridge: VaultCredentialBridge
        let host: SyncHost

        init(holdsVaultEntries: Bool) async throws {
            bridge = VaultCredentialBridge(holdsVaultEntries: holdsVaultEntries, need: VaultTransportFilterTests.mixedNeed)
            host = SyncHost(identity: identity, bridge: bridge, store: store)
            try await host.start(listener: listener)
        }

        func admit(_ dialer: DeviceIdentity) async {
            await store.upsert(PairedDevice(
                deviceID: dialer.hostID, label: "Dialer", staticPublicKey: dialer.staticPublicKey,
                signingPublicKey: dialer.signingPublicKey, scope: .control,
                pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac, capabilities: .hostAndAgents))
        }

        var pin: PairedDevice {
            PairedDevice(
                deviceID: identity.hostID, label: "Host", staticPublicKey: identity.staticPublicKey,
                signingPublicKey: identity.signingPublicKey, scope: .control,
                pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac, capabilities: .hostAndAgents,
                addresses: PeerAddresses(lanHint: "host.local:41000"))
        }
    }

    static let mixedManifest = CredentialManifest(
        records: [
            CredentialRecordDescriptor(kind: .claudeOAuth, updatedAt: stamp, provenanceDeviceID: "me"),
            CredentialRecordDescriptor(kind: vault, updatedAt: stamp, provenanceDeviceID: "me"),
            CredentialRecordDescriptor(kind: malformed, updatedAt: stamp, provenanceDeviceID: "me"),
        ],
        leases: [CredentialRefreshLease(kind: vault, holderDeviceID: "me", acquiredAt: stamp, expiresAt: stamp + 60)],
        sealingPublicKey: sealingKey,
        tombstones: [tombstone(.codexAuth), tombstone(vault)])

    /// Dials a host with or without the bit, from a device that advertises the bit, and checks every client-to-host
    /// credential path: the manifest at `.ready`, the reply to the host's need, the manifest re-sent after a project-key
    /// landing, `pushCredentialRevocation`, and `pushCredentialProvision`.
    @Test(arguments: [false, true])
    func peerClientSendsNoVaultKindToAHostWithoutTheBit(_ hostHolds: Bool) async throws {
        let end = try await HostEnd(holdsVaultEntries: hostHolds)
        let me = DeviceIdentity()
        await end.admit(me)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "host.local", to: end.listener)
        var config = PeerClient.Config(
            deviceID: me.hostID, deviceLabel: "Dialer",
            maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50), directEnabled: false)
        config.advertisesCanHoldVaultEntries = true
        let client = PeerClient(
            identity: me, store: InMemoryPairedDeviceStore(seed: [end.pin]), dialer: dialer, config: config)
        await client.setCredentialHandlers(
            manifest: { VaultTransportFilterTests.mixedManifest },
            // Answers every kind asked, so the transport filter alone decides what reaches the host.
            seal: { need in VaultTransportFilterTests.envelope(need.kinds) },
            landUpdate: { _ in })
        _ = await client.start()

        let manifests = await poll(timeout: .seconds(10)) { await end.bridge.manifests }
        let first = try #require(manifests.first)
        #expect(first == (hostHolds ? Self.mixedManifest : Self.mixedManifest.removingVaultEntryKinds()))
        if !hostHolds {
            #expect(first.records.map(\.kind) == [.claudeOAuth])
            #expect(first.leases.isEmpty)
            #expect(first.tombstones.map(\.kind) == [.codexAuth])
            #expect(first.sealingPublicKey == Self.sealingKey)
        }
        #expect(await client.peerAdvertisesVaultEntries(end.identity.hostID) == hostHolds)
        #expect(!(await client.peerAdvertisesVaultEntries("not-connected")))

        // The host's need (sent because this client advertises the bit) is answered without vault records for a host
        // that lacks it.
        let provisions = await poll(timeout: .seconds(10)) { await end.bridge.provisions }
        let reply = try #require(provisions.first)
        #expect(reply.records.map(\.kind) == (hostHolds ? Self.mixedNeed.kinds : [.claudeOAuth]))

        // A project-key landing re-sends the manifest on the same channel, filtered the same way.
        let projectKeyRecord = Self.record(.hydrangeaProjectKeyBundle)
        #expect(await end.host.pushCredentialUpdate(
            to: me.hostID, SealedCredentialEnvelope(records: [projectKeyRecord])))
        let twoManifests = await poll(timeout: .seconds(10)) {
            let all = await end.bridge.manifests
            return all.count >= 2 ? all : []
        }
        #expect(twoManifests.count >= 2)
        if twoManifests.count >= 2 {
            #expect(twoManifests[1] == first)
        }

        // Revocations: a vault-only one is not sent to a host without the bit; a mixed one loses its vault tombstones.
        await client.pushCredentialRevocation([Self.tombstone(Self.vault), Self.tombstone(Self.malformed)])
        await client.pushCredentialRevocation([Self.tombstone(.githubToken), Self.tombstone(Self.vault)])
        let revocations = await poll(timeout: .seconds(10)) {
            let all = await end.bridge.revocations
            return all.contains { $0.contains { $0.kind == .githubToken } } ? all : []
        }
        if hostHolds {
            #expect(revocations.map { $0.map(\.kind) } == [
                [Self.vault, Self.malformed], [.githubToken, Self.vault],
            ])
        } else {
            #expect(revocations.map { $0.map(\.kind) } == [[.githubToken]])
        }

        // `pushCredentialProvision` carries vault records only, and only to a host with the bit.
        let sent = await client.pushCredentialProvision(
            Self.envelope([.githubToken, Self.vault]), to: end.identity.hostID)
        #expect(sent == hostHolds)
        // Followed by a reply-path control, so an absence is checked after the channel has carried later traffic.
        if hostHolds {
            let all = await poll(timeout: .seconds(10)) {
                let all = await end.bridge.provisions
                return all.count >= 2 ? all : []
            }
            #expect(all.last?.records.map(\.kind) == [Self.vault])
        } else {
            try await Task.sleep(for: .milliseconds(200))
            #expect(await end.bridge.provisions.count == 1)
        }
        #expect(!(await client.pushCredentialProvision(Self.envelope([.githubToken]), to: end.identity.hostID)))
        #expect(!(await client.pushCredentialProvision(Self.envelope([Self.vault]), to: "not-connected")))

        await client.stop()
        await end.host.stop()
    }

    /// Hardening 7: a dialed host that holds the bit but has since been pinned here as a guest is sent no vault tombstone
    /// by `pushCredentialRevocation` (its pin is read fresh, as `pushCredentialProvision` does); ordinary tombstones
    /// still go. Before the pin changes, the same host receives the vault tombstone (the control).
    @Test func peerClientSendsNoVaultTombstoneToAHostPinnedAsAGuest() async throws {
        let end = try await HostEnd(holdsVaultEntries: true)
        let me = DeviceIdentity()
        await end.admit(me)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "host.local", to: end.listener)
        var config = PeerClient.Config(
            deviceID: me.hostID, deviceLabel: "Dialer",
            maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50), directEnabled: false)
        config.advertisesCanHoldVaultEntries = true
        let clientStore = InMemoryPairedDeviceStore(seed: [end.pin])
        let client = PeerClient(identity: me, store: clientStore, dialer: dialer, config: config)
        await client.setCredentialHandlers(
            manifest: { VaultTransportFilterTests.mixedManifest },
            seal: { need in VaultTransportFilterTests.envelope(need.kinds) },
            landUpdate: { _ in })
        _ = await client.start()
        _ = await poll(timeout: .seconds(10)) { await end.bridge.manifests }
        #expect(await client.peerAdvertisesVaultEntries(end.identity.hostID))

        // The control: as a member, the host gets the vault tombstone.
        await client.pushCredentialRevocation([Self.tombstone(.codexAuth), Self.tombstone(Self.vault)])
        let control = await poll(timeout: .seconds(10)) { await end.bridge.revocations }
        #expect(control.map { $0.map(\.kind) } == [[.codexAuth, Self.vault]])

        // The host is now pinned here as a guest (a held one: no grant), while its session is still up.
        let host = end.pin
        await clientStore.upsert(PairedDevice(
            deviceID: host.deviceID, label: host.label, staticPublicKey: host.staticPublicKey,
            signingPublicKey: host.signingPublicKey, scope: .view, pairedAt: host.pairedAt, kind: host.kind,
            capabilities: host.capabilities, addresses: host.addresses, trust: .guest, grant: nil))
        let before = await end.bridge.revocations.count
        await client.pushCredentialRevocation([Self.tombstone(.githubToken), Self.tombstone(Self.vault)])
        await client.pushCredentialRevocation([Self.tombstone(Self.vault), Self.tombstone(Self.malformed)])
        // Whether the session was still up when those were sent: `manage` stops dialing a guest pin, so it may end.
        let live = await client.peerAdvertisesVaultEntries(end.identity.hostID)
        #expect(!(await client.pushCredentialProvision(Self.envelope([Self.vault]), to: end.identity.hostID)))
        if live {
            let after = await poll(timeout: .seconds(10)) {
                let all = await end.bridge.revocations
                return all.count > before ? Array(all[before...]) : []
            }
            #expect(after.map { $0.map(\.kind) } == [[.githubToken]])
        } else {
            try await Task.sleep(for: .milliseconds(200))
        }
        let sinceFlip = await end.bridge.revocations.dropFirst(before)
        #expect(!sinceFlip.contains { $0.contains { $0.kind.isVaultEntry } })

        await client.stop()
        await end.host.stop()
    }
}
