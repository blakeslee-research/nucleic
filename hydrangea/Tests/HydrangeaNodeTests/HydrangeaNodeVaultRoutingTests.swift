import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaVault

@testable import HydrangeaNode

/// Credential vault plan §6.1.5, W4 step 5: every credential path routes `vault-entry/` kinds to the vault replicator and
/// never to the app's or the daemon's credential delegate, in any argument or in anything it returns. Each path is driven
/// with a well-formed vault kind, a malformed vault kind and an ordinary kind; the recording delegate (and, on the
/// adapter's non-node branches, the recording host bridge) must see the ordinary kind only, and the vault's own log
/// lines or learned keys show that the vault kinds reached the replicator. The numbering follows the plan's list of
/// twelve, plus the thirteenth this part found (the embedder's own tombstone push).
@Suite("Vault routing: no vault kind reaches the credential delegate", .serialized)
struct HydrangeaNodeVaultRoutingTests {
    @Test("Twelve credential paths (and the thirteenth) route vault kinds to the replicator and never to the delegate")
    func everyPathRoutesVaultKinds() async throws {
        let endpoint = VaultNodeEndpoint(name: "Routing Mac", kind: .mac, listener: .idle)
        let node = endpoint.makeNode()
        defer { endpoint.removePersistenceRoot() }
        await node.start()
        #expect(await nodeTestEventually(timeout: .seconds(10)) {
            let hasServer = await node.currentCommittedServer() != nil
            let hasClient = await node.currentCommittedClient() != nil
            return hasServer && hasClient
        })
        let server = try #require(await node.currentCommittedServer())
        let client = try #require(await node.currentCommittedClient())
        let serverGeneration = server.generationID
        let clientGeneration = client.generationID
        #expect(await node.advertisesCanHoldVaultEntries)
        #expect(await node.vaultIsActive())

        // A member Mac pinned here, not connected: it advertises no bit, so its vault records stop at row S6.
        let peer = VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac)
        await server.store.upsert(peer)
        let peer8 = String(peer.deviceID.prefix(8))
        // A guest pin, for the T3 backstop below.
        let guest = VaultNodeEndpoint.guestPin(id: "guestpin-0000-routing")
        await server.store.upsert(guest)

        // An entry this node authored and holds, and a vault deletion this node recorded for another entry, so the
        // tombstone table carries a vault kind (path 11 needs one to leave out).
        let authoring = try #require(await node.vaultAuthoring())
        let held = try authoring.create(VaultNodeEndpoint.entry(
            delivery: [endpoint.identity.hostID, peer.deviceID]))
        let replicator = try #require(await node.vaultReplicator())
        try await replicator.commitAuthored(held)
        let deletedID = UUID()
        await node.vaultDeleteLocally(deletedID)
        #expect(await node.credentialTombstones()?.contains { $0.kind == .vaultEntry(deletedID) } == true)

        let vault = CredentialKind.vaultEntry(held.id)
        let malformed = CredentialKind(rawValue: "vault-entry/NOT-A-LOWERCASE-UUID")
        let ordinary = CredentialKind.claudeOAuth
        let id8 = String(held.id.uuidString.lowercased().prefix(8))
        let envelope = SealedCredentialEnvelope(records: [vault, malformed, ordinary].map(VaultNodeEndpoint.dummyRecord))
        let stones = [vault, malformed, ordinary].map {
            CredentialTombstone(kind: $0, deletedAt: Date(timeIntervalSince1970: 1_000), originDeviceID: peer.deviceID)
        }
        let peerKey = DeviceIdentity().staticPublicKey

        // 1. The client's manifest: the vault's descriptor from the replicator, none of the delegate's vault kinds.
        let manifest = try #require(await node.clientCredentialManifest(generationID: clientGeneration))
        #expect(manifest.records.contains { $0.kind == vault })
        #expect(manifest.records.contains { $0.kind == ordinary })
        #expect(!manifest.records.contains { $0.kind == VaultNodeEndpoint.delegateVaultKind })
        #expect(!manifest.leases.contains { $0.kind.isVaultEntry })

        // 2. The identity-free seal: no vault kind sealed (row S1), the delegate asked for the ordinary kind only.
        let need = WireCredentialNeed(kinds: [vault, malformed, ordinary], sealingPublicKey: peerKey)
        let identityFree = await node.clientSealCredentials(need, generationID: clientGeneration)
        #expect(identityFree?.records.contains { $0.kind.isVaultEntry } != true)
        #expect(await endpoint.log().contains("vault: dropped need of 2 kind(s) from - reason unauthenticated"))

        // 3. The authenticated seal: the vault kinds go to the replicator, which learns the requester's key.
        let authenticated = await node.clientSealCredentials(
            need, requestedBy: peer.deviceID, kind: .mac, generationID: clientGeneration)
        #expect(authenticated?.records.contains { $0.kind.isVaultEntry } != true)
        #expect(await replicator.knownSealingKey(for: peer.deviceID) == peerKey)

        // 4. The identity-free landing: refused in the vault (row S1).
        await node.clientLandCredentialUpdate(envelope, generationID: clientGeneration)
        #expect(await endpoint.log().contains("vault: refused entry \(id8) from - reason unauthenticated"))

        // 5. The authenticated landing: the vault refuses a sender without the bit (row S6), and a malformed kind (S2).
        await node.clientLandCredentialUpdate(
            envelope, from: peer.deviceID, kind: .mac, generationID: clientGeneration)
        #expect(await endpoint.log().contains("vault: refused entry \(id8) from \(peer8) reason senderNoCapability"))
        #expect(await endpoint.log().contains("vault: refused entry - from \(peer8) reason malformedKind"))

        // 6. The host's provision (the adapter's node branch).
        let before6 = await endpoint.log().filter { $0.hasSuffix("reason senderNoCapability") }.count
        await server.bridge.receiveCredentialProvision(envelope, from: peer.deviceID)
        #expect(await endpoint.log().filter { $0.hasSuffix("reason senderNoCapability") }.count == before6 + 1)

        // 7. A revocation from the host side: vault tombstones go through table T (refused: no bit), never to the
        // delegate's freshness or deletion.
        await node.clientLandCredentialRevocation(stones, from: peer.deviceID, generationID: clientGeneration)
        #expect(await endpoint.log().contains(
            "vault: deletion refused entry \(id8) from \(peer8) reason senderNoCapability"))
        #expect(await endpoint.log().contains("vault: deletion refused entry - from \(peer8) reason malformedKind"))

        // 8. A client's manifest at this host: the replicator takes the key and the descriptors, the vault tombstone
        // goes through table T, and the host bridge is handed the manifest without any vault kind.
        let clientManifest = CredentialManifest(
            records: [vault, malformed, ordinary].map {
                CredentialRecordDescriptor(kind: $0, updatedAt: Date(timeIntervalSince1970: 5), provenanceDeviceID: "x")
            },
            leases: [CredentialRefreshLease(
                kind: vault, holderDeviceID: "x", acquiredAt: Date(timeIntervalSince1970: 1),
                expiresAt: Date(timeIntervalSince1970: 9_999_999_999))],
            sealingPublicKey: peerKey, tombstones: stones)
        let otherKey = DeviceIdentity().staticPublicKey
        let withOtherKey = CredentialManifest(
            records: clientManifest.records, leases: clientManifest.leases, sealingPublicKey: otherKey,
            tombstones: clientManifest.tombstones)
        await server.bridge.receiveCredentialManifest(withOtherKey, from: peer.deviceID)
        #expect(await replicator.knownSealingKey(for: peer.deviceID) == otherKey)
        let bridged = try #require(endpoint.bridge.manifests.last)
        #expect(bridged.records.map(\.kind) == [ordinary])
        #expect(bridged.leases.isEmpty)
        #expect(bridged.tombstones.map(\.kind) == [ordinary])

        // 9 and 10. The adapter's non-node branches: no vault here, and no vault kind reaches the host bridge.
        let notNodeOwned = HydrangeaServerBridgeAdapter(
            node: node, generationID: serverGeneration &+ 1_000, hostBridge: endpoint.bridge,
            transferPayloadsAvailable: false)
        await notNodeOwned.receiveCredentialProvision(envelope, from: peer.deviceID)
        #expect(endpoint.bridge.provisions.last?.records.map(\.kind) == [ordinary])
        await notNodeOwned.receiveCredentialRevocation(stones, from: peer.deviceID)
        #expect(endpoint.bridge.revocations.last?.map(\.kind) == [ordinary])
        await notNodeOwned.receiveCredentialManifest(clientManifest, from: peer.deviceID)
        #expect(endpoint.bridge.manifests.last?.records.map(\.kind) == [ordinary])
        // What the bridge returns loses its vault kinds too.
        #expect(await notNodeOwned.credentialNeed()?.kinds == [ordinary])
        #expect(await notNodeOwned.credentialTombstones()?.map(\.kind) == [ordinary])

        // 11. Every `tombstones:` argument and the host's need: checked in the delegate's record below; the host's own
        // need (sent to every client) carries no vault kind even when the delegate returns one.
        #expect(await node.hostCredentialNeed(generationID: serverGeneration)?.kinds == [ordinary])

        // 12. The post-hello tombstone push carries the vault tombstone; W1's `deliverCredentialRevocation` filter is
        // what keeps it from a peer without the bit (pinned in VaultTransportFilterTests).
        #expect(await node.hostCredentialTombstones(generationID: serverGeneration)?
            .contains { $0.kind == .vaultEntry(deletedID) } == true)

        // 13. The embedder's own tombstone push drops every vault kind before the send.
        await node.pushCredentialRevocation(stones, generationID: clientGeneration)
        #expect(await endpoint.log().contains("vault: dropped 2 tombstone(s) from the embedder"))

        // The delegate saw no vault kind in any argument, on any path.
        let seen = endpoint.credentials.seenKinds
        #expect(seen.contains(ordinary))
        #expect(!seen.contains { $0.isVaultEntry }, "\(seen.map(\.rawValue).sorted())")
        #expect(endpoint.credentials.calls.contains("credentialManifest"))
        #expect(endpoint.credentials.calls.contains("sealCredentials"))
        #expect(endpoint.credentials.calls.contains("sealCredentials(requestedBy:)"))
        #expect(endpoint.credentials.calls.contains("landCredentialUpdate"))
        #expect(endpoint.credentials.calls.contains("landCredentialUpdate(from:)"))
        #expect(endpoint.credentials.calls.contains("landCredentialProvision"))
        #expect(endpoint.credentials.calls.contains("credentialNeed"))
        // The host bridge saw no vault kind either.
        #expect(!endpoint.bridge.seenKinds.contains { $0.isVaultEntry })

        // T3's backstop: a guest sender on the three sender-attributed forwards is refused before the vault split.
        let guestLinesBefore = await endpoint.log().filter { $0.contains(String(guest.deviceID.prefix(8))) }
        let bridgeCallsBefore = endpoint.bridge.callCount
        await server.bridge.receiveCredentialManifest(clientManifest, from: guest.deviceID)
        await server.bridge.receiveCredentialProvision(envelope, from: guest.deviceID)
        await server.bridge.receiveCredentialRevocation(stones, from: guest.deviceID)
        let guestLines = await endpoint.log().filter { $0.contains(String(guest.deviceID.prefix(8))) }
        #expect(!guestLines.contains { $0.hasPrefix("vault:") })
        #expect(guestLines.count > guestLinesBefore.count)
        #expect(endpoint.bridge.callCount == bridgeCallsBefore)
        #expect(await replicator.knownSealingKey(for: guest.deviceID) == nil)
        await node.stop()
    }

    /// Hardening 4: the embedder's public record path (`HydrangeaNode.recordCredentialTombstones`, which the app's
    /// `applyCredentialRevocation` calls) records no vault kind, a malformed one included. A vault tombstone recorded
    /// there would skip the replicator and be served by the host's tombstone list after every hello. The node's own
    /// vault deletion still reaches the table through the replicator.
    @Test("The embedder's public tombstone record path drops vault kinds")
    func publicTombstoneRecordPathDropsVaultKinds() async throws {
        let endpoint = VaultNodeEndpoint(name: "Record Mac", kind: .mac, listener: .idle)
        let node = endpoint.makeNode()
        defer { endpoint.removePersistenceRoot() }
        await node.start()
        #expect(await nodeTestEventually(timeout: .seconds(10)) {
            guard await node.currentCommittedServer() != nil else { return false }
            return await node.vaultIsActive()
        })
        let server = try #require(await node.currentCommittedServer())

        let vault = CredentialKind.vaultEntry(UUID())
        let malformed = CredentialKind(rawValue: "vault-entry/NOT-A-LOWERCASE-UUID")
        let ordinary = CredentialKind.claudeOAuth
        // As the app builds them: deleted on this device, now.
        let stones = [vault, malformed, ordinary].map {
            CredentialTombstone(kind: $0, deletedAt: Date(), originDeviceID: endpoint.identity.hostID)
        }

        let recorded = try await node.recordCredentialTombstones(stones)
        #expect(recorded.map(\.kind) == [ordinary])
        #expect(await endpoint.log().contains("vault: dropped 2 tombstone(s) from the embedder"))
        let table = try #require(await node.credentialTombstones())
        #expect(table.contains { $0.kind == ordinary })
        #expect(!table.contains { $0.kind.isVaultEntry }, "\(table.map(\.kind.rawValue))")
        // What the host serves after every hello: the ordinary tombstone, no vault kind.
        let served = await node.hostCredentialTombstones(generationID: server.generationID) ?? []
        #expect(served.contains { $0.kind == ordinary })
        #expect(!served.contains { $0.kind == vault || $0.kind == malformed })

        // A batch made only of vault kinds records nothing and returns nothing.
        #expect(try await node.recordCredentialTombstones(Array(stones.prefix(2))).isEmpty)
        #expect(await endpoint.log().filter { $0 == "vault: dropped 2 tombstone(s) from the embedder" }.count == 2)

        // The control: the replicator's own deletion is recorded (it does not go through the embedder's entry point).
        let deletedID = UUID()
        await node.vaultDeleteLocally(deletedID)
        #expect(await node.credentialTombstones()?.contains { $0.kind == .vaultEntry(deletedID) } == true)
        await node.stop()
    }

    /// The second public record path: `HydrangeaPersistenceCoordinator.recordCredentialTombstones`, reachable through the
    /// public `HydrangeaNode.persistenceCoordinator`, drops vault kinds (a malformed one included) as the node's method
    /// does, so an embedder cannot record a vault deletion that skips the replicator by going one level down. The node's
    /// own recording (the replicator's deletions and the ones it honoured from peers) uses the `package` variant, so a
    /// deletion made through the replicator is still recorded.
    @Test("The persistence coordinator's public tombstone record path drops vault kinds")
    func coordinatorTombstoneRecordPathDropsVaultKinds() async throws {
        let endpoint = VaultNodeEndpoint(name: "Coordinator Mac", kind: .mac, listener: .idle)
        let node = endpoint.makeNode()
        defer { endpoint.removePersistenceRoot() }
        await node.start()
        #expect(await nodeTestEventually(timeout: .seconds(10)) {
            guard await node.currentCommittedServer() != nil else { return false }
            return await node.vaultIsActive()
        })
        let server = try #require(await node.currentCommittedServer())
        let coordinator = node.persistenceCoordinator

        let vault = CredentialKind.vaultEntry(UUID())
        let malformed = CredentialKind(rawValue: "vault-entry/NOT-A-LOWERCASE-UUID")
        let ordinary = CredentialKind.githubToken
        let stones = [vault, malformed, ordinary].map {
            CredentialTombstone(kind: $0, deletedAt: Date(), originDeviceID: endpoint.identity.hostID)
        }

        let recorded = try await coordinator.recordCredentialTombstones(stones)
        #expect(recorded.map(\.kind) == [ordinary])
        let table = try await coordinator.credentialTombstones()
        #expect(table.contains { $0.kind == ordinary })
        #expect(!table.contains { $0.kind.isVaultEntry }, "\(table.map(\.kind.rawValue))")
        let served = await node.hostCredentialTombstones(generationID: server.generationID) ?? []
        #expect(!served.contains { $0.kind == vault || $0.kind == malformed })

        // A batch made only of vault kinds records nothing and returns nothing.
        #expect(try await coordinator.recordCredentialTombstones(Array(stones.prefix(2))).isEmpty)
        #expect(try await !coordinator.credentialTombstones().contains { $0.kind.isVaultEntry })

        // The control: a deletion made through the replicator is still recorded, through the package variant.
        let deletedID = UUID()
        await node.vaultDeleteLocally(deletedID)
        #expect(try await coordinator.credentialTombstones().contains { $0.kind == .vaultEntry(deletedID) })
        await node.stop()
    }

    @Test("The capability overlay carries canHoldVaultEntries on both branches; the test seam turns the vault off")
    func capabilityOverlayCarriesTheBit() async throws {
        let base = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [])
        #expect(base.replacingNodeCapabilities(
            directPathEnabled: false, transferEnabled: true, canHoldVaultEntries: true).canHoldVaultEntries)
        #expect(base.replacingTransferEnabled(true, canHoldVaultEntries: true).canHoldVaultEntries)
        #expect(!base.replacingTransferEnabled(true).canHoldVaultEntries)
        #expect(!base.replacingNodeCapabilities(directPathEnabled: false, transferEnabled: true).canHoldVaultEntries)

        let endpoint = VaultNodeEndpoint(name: "Overlay Mac", kind: .mac, listener: .idle)
        let node = endpoint.makeNode()
        defer { endpoint.removePersistenceRoot() }
        await node.start()
        #expect(await nodeTestEventually(timeout: .seconds(10)) { await node.currentCommittedServer() != nil })
        let server = try #require(await node.currentCommittedServer())
        #expect(await server.bridge.capabilities.canHoldVaultEntries)
        await node.stop()

        // The seam: a node standing in for a build without the vault advertises nothing and runs no replicator.
        let legacyEndpoint = VaultNodeEndpoint(name: "Legacy Mac", kind: .mac, listener: .idle)
        let legacy = legacyEndpoint.makeNode()
        defer { legacyEndpoint.removePersistenceRoot() }
        await legacy.setAdvertisesCanHoldVaultEntriesForTesting(false)
        await legacy.start()
        #expect(await nodeTestEventually(timeout: .seconds(10)) { await legacy.currentCommittedServer() != nil })
        let legacyServer = try #require(await legacy.currentCommittedServer())
        #expect(await !legacyServer.bridge.capabilities.canHoldVaultEntries)
        #expect(await legacy.vaultReplicator() == nil)
        await legacy.stop()
    }
}

// MARK: - Endpoint

/// One node with a rooted persistence store (the daemon's shape, so the credential tombstone table is live), a recording
/// credential delegate, a recording host bridge and a test vault delegate. `.idle` serves on an in-memory listener that
/// never accepts (both platforms); `.loopback` serves on the production LAN listener at 127.0.0.1 (the Linux two-node
/// suite).
final class VaultNodeEndpoint: @unchecked Sendable {
    enum Listener { case idle, loopback }

    /// A vault kind the recording delegate puts in everything it returns, to prove the node drops it.
    static let delegateVaultKind = CredentialKind.vaultEntry(UUID(uuidString: "0d0d0d0d-0000-4000-8000-000000000001")!)

    let identity = DeviceIdentity()
    let store = InMemoryPairedDeviceStore()
    let control: NodeTestHostDelegate
    let credentials = VaultRecordingCredentialDelegate()
    let vault: VaultTestHostDelegate
    let bridge: VaultRecordingHostBridge
    let name: String
    let kind: PeerKind
    let listener: Listener
    let persistenceRoot: URL
    private(set) weak var node: HydrangeaNode?

    init(name: String, kind: PeerKind, listener: Listener, keepsRecentlyDeleted: Bool? = nil) {
        self.name = name
        self.kind = kind
        self.listener = listener
        self.control = NodeTestHostDelegate(advertisedCapabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
            canReceiveSealedCredentials: true, canRevokeCredentials: true))
        self.vault = VaultTestHostDelegate(keepsRecentlyDeleted: keepsRecentlyDeleted ?? (kind == .mac))
        self.bridge = VaultRecordingHostBridge(
            base: HydrangeaHostDelegateBridge(delegate: control), kind: kind)
        self.persistenceRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-node-\(UUID().uuidString)", isDirectory: true)
    }

    func removePersistenceRoot() { try? FileManager.default.removeItem(at: persistenceRoot) }

    func makeNode() -> HydrangeaNode {
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: control, hostControl: control, persistenceRoot: persistenceRoot)
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(load: { [identity] in identity })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [store] _ in store },
            resetStore: { _, store in
                for device in await store.all() { await store.remove(device.deviceID) }
            })
        dependencies.pairedStoreURL = nil
        dependencies.durabilityRuntimeFactory = .nodeTestInert
        dependencies.hostBridge = bridge
        if listener == .idle {
            let idle = VaultIdleListener()
            dependencies.listenerFactory = HydrangeaListenerFactory(
                makeLANListener: { _ in
                    HydrangeaLANListenerCandidate(
                        listener: idle, assignedPort: { 9 }, localHost: { "127.0.0.1" })
                },
                makeComposite: dependencies.listenerFactory.makeComposite)
        }
        var client = dependencies.clientDependencies
        client.discoveryFactory = HydrangeaLANDiscoveryFactory { _ in nil }
        client.pathMonitorFactory = HydrangeaPathMonitorFactory { _, _ in nil }
        dependencies.clientDependencies = client

        var configuration = HydrangeaNode.Configuration(
            hostName: name,
            selfKind: kind,
            transports: TransportSelection(
                enabled: [.lan], directPathEnabled: false,
                lanListener: LANListenerConfiguration(
                    bindHost: "127.0.0.1", port: 0, advertisedHosts: ["127.0.0.1"])),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: persistenceRoot.appendingPathComponent("durability", isDirectory: true),
            profile: .headless)
        configuration.persistenceRoot = persistenceRoot
        var delegates = HydrangeaNode.Delegates(
            hostObservation: control, hostControl: control,
            durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil, credentials: credentials)
        delegates.vault = vault
        let node = HydrangeaNode(
            uncheckedForTesting: configuration, delegates: delegates, serverDependencies: dependencies)
        self.node = node
        return node
    }

    func log() async -> [String] {
        guard let node else { return [] }
        return await node.diagnostics.logSnapshot().map(\.message)
    }

    static func memberPin(_ identity: DeviceIdentity, kind: PeerKind, scope: DeviceScope = .control) -> PairedDevice {
        PairedDevice(
            deviceID: identity.hostID, label: identity.hostID, staticPublicKey: identity.staticPublicKey,
            signingPublicKey: identity.signingPublicKey, scope: scope,
            pairedAt: Date(timeIntervalSince1970: 1_704_164_645), kind: kind, capabilities: .hostAndAgents)
    }

    static func guestPin(id: String) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: id, staticPublicKey: Data(repeating: 9, count: 32), scope: .approve,
            pairedAt: Date(timeIntervalSince1970: 1_704_164_645), kind: .headless, capabilities: .hostAndAgents,
            trust: .guest)
    }

    /// An unsigned draft; `VaultAuthoring.create` stamps the version, clock, lineage and signature.
    static func entry(id: UUID = UUID(), delivery: [String], autoAccept: Set<String> = []) -> VaultEntry {
        VaultEntry(
            id: id,
            clock: VaultEntryClock(ms: 0, deviceID: "draft"),
            lineage: Date(timeIntervalSince1970: 0),
            label: "Vault e2e",
            kind: .webLogin,
            username: "e2e@example.com",
            secret: .password("e2e-password-1"),
            bindings: [.web(VaultWebBinding(host: "login.example.com"))],
            delivery: delivery.map { VaultDelivery(deviceID: $0, autoAccept: autoAccept.contains($0)) },
            grant: VaultGrant(mode: .perUse, devices: delivery, executors: ["executor-class.e2e"], minTier: .B),
            grantLease: VaultGrantLease(
                expiresAt: Date().addingTimeInterval(7 * 86_400), renewedBy: delivery.first ?? "draft"))
    }

    static func dummyRecord(_ kind: CredentialKind) -> SealedCredentialRecord {
        SealedCredentialRecord(
            kind: kind, updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            box: SealedCredentialBox(ephemeralPublicKey: Data(repeating: 1, count: 32), ciphertext: Data([0])),
            lineage: Date(timeIntervalSince1970: 1_800_000_000))
    }
}

/// A listener that accepts nothing.
final class VaultIdleListener: SyncListener, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<any FrameChannel>.Continuation?
    func start() throws -> AsyncStream<any FrameChannel> {
        AsyncStream { continuation in lock.withLock { self.continuation = continuation } }
    }
    func stop() {
        let open = lock.withLock { () -> AsyncStream<any FrameChannel>.Continuation? in
            defer { continuation = nil }
            return continuation
        }
        open?.finish()
    }
}

/// The host half of the vault for tests: the node's rooted store, a sealing key of its own, opened boxes counted,
/// published audit payloads kept.
final class VaultTestHostDelegate: HydrangeaVaultHostDelegate, @unchecked Sendable {
    let sealing = DeviceIdentity()
    let keepsRecentlyDeleted: Bool
    private let lock = NSLock()
    private var published: [Data] = []
    private var opened = 0

    init(keepsRecentlyDeleted: Bool) { self.keepsRecentlyDeleted = keepsRecentlyDeleted }

    var publishedPayloads: [Data] { lock.withLock { published } }
    var openCount: Int { lock.withLock { opened } }

    func vaultSecretStore() -> (any EnumerableSecretStore)? { nil }
    func vaultSealingPublicKey() async -> Data? { sealing.staticPublicKey }
    func vaultOpen(_ box: SealedCredentialBox, additionalData: Data) async -> Data? {
        lock.withLock { opened += 1 }
        return try? box.open(with: sealing.staticKey, additionalData: additionalData)
    }
    func vaultPublishAudit(_ payload: Data) async -> Bool {
        lock.withLock { published.append(payload) }
        return true
    }
    func vaultKeepsRecentlyDeleted() -> Bool { keepsRecentlyDeleted }
}

/// A credential delegate that records every kind it is handed, in any argument, and returns a vault kind beside an
/// ordinary one from everything it answers.
final class VaultRecordingCredentialDelegate: HydrangeaCredentialDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: Set<CredentialKind> = []
    private var calledNames: [String] = []

    var seenKinds: Set<CredentialKind> { lock.withLock { kinds } }
    var calls: [String] { lock.withLock { calledNames } }

    private func record(_ name: String, _ seen: [CredentialKind]) {
        lock.withLock {
            calledNames.append(name)
            kinds.formUnion(seen)
        }
    }

    private static let returned: [CredentialKind] = [VaultNodeEndpoint.delegateVaultKind, .claudeOAuth]
    private static func envelope() -> SealedCredentialEnvelope {
        SealedCredentialEnvelope(records: returned.map(VaultNodeEndpoint.dummyRecord))
    }

    func runnerPoolCredential() async -> WireRunnerPoolCredential? { nil }
    func mergeRunnerPoolCredential(_ credential: WireRunnerPoolCredential) async {}

    func credentialManifest(tombstones: [CredentialTombstone]) async -> CredentialManifest? {
        record("credentialManifest", tombstones.map(\.kind))
        return CredentialManifest(
            records: Self.returned.map {
                CredentialRecordDescriptor(kind: $0, updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                           provenanceDeviceID: "delegate")
            },
            leases: [CredentialRefreshLease(
                kind: VaultNodeEndpoint.delegateVaultKind, holderDeviceID: "delegate",
                acquiredAt: Date(timeIntervalSince1970: 1), expiresAt: Date(timeIntervalSince1970: 9_999_999_999))])
    }

    func sealCredentials(for need: WireCredentialNeed, tombstones: [CredentialTombstone]) async
        -> SealedCredentialEnvelope?
    {
        record("sealCredentials", need.kinds + tombstones.map(\.kind))
        return Self.envelope()
    }

    func sealCredentials(
        for need: WireCredentialNeed, requestedBy deviceID: String, kind: PeerKind, tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? {
        record("sealCredentials(requestedBy:)", need.kinds + tombstones.map(\.kind))
        return Self.envelope()
    }

    func landCredentialUpdate(_ envelope: SealedCredentialEnvelope, tombstones: [CredentialTombstone]) async
        -> HydrangeaCredentialLandingResult
    {
        record("landCredentialUpdate", envelope.records.map(\.kind) + tombstones.map(\.kind))
        return HydrangeaCredentialLandingResult(landedKinds: envelope.records.map(\.kind))
    }

    func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope, from deviceID: String, kind: PeerKind, tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        record("landCredentialUpdate(from:)", envelope.records.map(\.kind) + tombstones.map(\.kind))
        return HydrangeaCredentialLandingResult(landedKinds: envelope.records.map(\.kind))
    }

    func credentialRevisionStamps(for kinds: [CredentialKind]) async -> [HydrangeaCredentialRevisionStamp] {
        record("credentialRevisionStamps", kinds)
        return Self.returned.map {
            HydrangeaCredentialRevisionStamp(kind: $0, updatedAt: Date(timeIntervalSince1970: 2))
        }
    }

    func deleteCredentialMaterial(_ batch: HydrangeaCredentialDeletionBatch) async {
        record("deleteCredentialMaterial", batch.tombstones.map(\.kind))
    }

    func credentialNeed(tombstones: [CredentialTombstone]) async -> WireCredentialNeed? {
        record("credentialNeed", tombstones.map(\.kind))
        return WireCredentialNeed(kinds: Self.returned, sealingPublicKey: Data(repeating: 3, count: 32))
    }

    func landCredentialProvision(
        _ envelope: SealedCredentialEnvelope, from deviceID: String, tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        record("landCredentialProvision", envelope.records.map(\.kind) + tombstones.map(\.kind))
        return HydrangeaCredentialLandingResult(landedKinds: envelope.records.map(\.kind))
    }

    func providerAuthStatuses() async -> [WireProviderAuthStatus] { [] }
    func beginAgentLogin(_ request: WireAgentLoginBegin, from deviceID: String) async
        -> AsyncStream<HydrangeaAgentLoginEvent>
    {
        AsyncStream { $0.finish() }
    }
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async {}
    func cancelAgentLogin(requestID: String) async {}
}

/// The node's host bridge: forwards to the delegate bridge, records the credential messages it is handed, and returns
/// a vault kind beside an ordinary one from its own need and tombstones (the adapter's non-node branch must drop them).
final class VaultRecordingHostBridge: SyncHostBridge, @unchecked Sendable {
    private let base: any SyncHostBridge
    private let kind: PeerKind
    private let lock = NSLock()
    private var recordedManifests: [CredentialManifest] = []
    private var recordedProvisions: [SealedCredentialEnvelope] = []
    private var recordedRevocations: [[CredentialTombstone]] = []
    private var calls = 0

    init(base: any SyncHostBridge, kind: PeerKind) {
        self.base = base
        self.kind = kind
    }

    var manifests: [CredentialManifest] { lock.withLock { recordedManifests } }
    var provisions: [SealedCredentialEnvelope] { lock.withLock { recordedProvisions } }
    var revocations: [[CredentialTombstone]] { lock.withLock { recordedRevocations } }
    var callCount: Int { lock.withLock { calls } }
    var seenKinds: Set<CredentialKind> {
        lock.withLock {
            var kinds: Set<CredentialKind> = []
            for manifest in recordedManifests {
                kinds.formUnion(manifest.records.map(\.kind))
                kinds.formUnion(manifest.leases.map(\.kind))
                kinds.formUnion(manifest.tombstones.map(\.kind))
            }
            for envelope in recordedProvisions { kinds.formUnion(envelope.records.map(\.kind)) }
            for tombstones in recordedRevocations { kinds.formUnion(tombstones.map(\.kind)) }
            return kinds
        }
    }

    func receiveCredentialManifest(_ manifest: CredentialManifest, from deviceID: String) async {
        lock.withLock { recordedManifests.append(manifest); calls += 1 }
    }
    func receiveCredentialProvision(_ envelope: SealedCredentialEnvelope, from deviceID: String) async {
        lock.withLock { recordedProvisions.append(envelope); calls += 1 }
    }
    func receiveCredentialRevocation(_ tombstones: [CredentialTombstone], from deviceID: String) async {
        lock.withLock { recordedRevocations.append(tombstones); calls += 1 }
    }
    func credentialNeed() async -> WireCredentialNeed? {
        WireCredentialNeed(
            kinds: [VaultNodeEndpoint.delegateVaultKind, .claudeOAuth], sealingPublicKey: Data(repeating: 4, count: 32))
    }
    func credentialTombstones() async -> [CredentialTombstone]? {
        [VaultNodeEndpoint.delegateVaultKind, .claudeOAuth].map {
            CredentialTombstone(kind: $0, deletedAt: Date(timeIntervalSince1970: 1), originDeviceID: "bridge")
        }
    }

    var hostInfo: HostInfo { get async { await base.hostInfo } }
    var capabilities: WireCapabilities { get async { await base.capabilities } }
    var hostKind: PeerKind { get async { kind } }
    var modelCatalog: WireModelCatalog { get async { await base.modelCatalog } }
    var intelligenceCatalog: WireIntelligenceCatalog { get async { await base.intelligenceCatalog } }
    var releaseChannel: ReleaseChannel? { get async { await base.releaseChannel } }
    func sessionSummaries() async -> [WireSessionSummary] { await base.sessionSummaries() }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await base.snapshot(id, sinceSeq: sinceSeq)
    }
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {
        try await base.respondToApproval(id, decision, by: responder)
    }
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws { try await base.sendInput(id, input) }
    func interrupt(_ id: SessionID, reason: String? = nil) async throws {
        try await base.interrupt(id, reason: reason)
    }
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {
        try await base.cancelQueuedMessage(id, messageID)
    }
    func dashboardSnapshot() async -> DashboardSnapshot { await base.dashboardSnapshot() }
    func startChat(_ request: StartChatRequest) async throws { try await base.startChat(request) }
    func captureTodo(_ request: CaptureTodoRequest) async throws { try await base.captureTodo(request) }
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {
        try await base.dispatchTodo(id, in: projectID)
    }
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {
        try await base.remoteSetTodoStatus(id, status)
    }
    func remoteDeleteTodo(_ id: TodoID) async throws { try await base.remoteDeleteTodo(id) }
    func renameSession(_ id: SessionID, to title: String) async throws { try await base.renameSession(id, to: title) }
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws { try await base.setFavorite(id, favorite) }
    func setArchived(_ id: SessionID, _ archived: Bool) async throws { try await base.setArchived(id, archived) }
    func deleteSessionRemote(_ id: SessionID) async throws { try await base.deleteSessionRemote(id) }
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws { try await base.integrate(id, mode) }
    func discard(_ id: SessionID) async throws { try await base.discard(id) }
    func setSessionModel(_ id: SessionID, _ model: String?) async throws { try await base.setSessionModel(id, model) }
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {
        try await base.setSessionEffort(id, effort)
    }
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws { try await base.setSessionAuto(id, auto) }
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {
        try await base.setSessionAutoShip(id, autoShip)
    }
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {
        try await base.setSessionShipBranch(id, branch)
    }
    func broadcasts() async -> AsyncStream<HostBroadcast> { await base.broadcasts() }
    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        await base.hydrangeaHeads(projectUUID: projectUUID)
    }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await base.hydrangeaManifestBlob(id: id, projectUUID: projectUUID)
    }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? {
        await base.hydrangeaShardBlob(id: id, projectUUID: projectUUID)
    }
    func hydrangeaLockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        await base.hydrangeaLockWouldBlock(request, from: deviceID)
    }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome {
        await base.hydrangeaLockAcquire(request, from: deviceID)
    }
    func hydrangeaLockRelease(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        await base.hydrangeaLockRelease(request, from: deviceID)
    }
}
