import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Vault plan §6.1: the app cannot originate a vault deletion. A vault tombstone (a credential kind
/// of the form `vault-entry/<uuid>`, a malformed one included) must reach neither the node's ledger
/// nor the mesh from `AppStore.applyCredentialRevocation`, because a tombstone sent from here would
/// skip the replicator and be honoured by every member holding the vault capability as authored by
/// this Mac. Driven through the store's two real entry points (`receiveCredentialRevocation` and
/// `revokeCredentialMeshWide`) with a recording peer: a member that advertised `canHoldVaultEntries`,
/// which is the one kind of peer the transport would hand a vault tombstone to.
///
/// The peer is the host's own local renderer, paired over a loopback channel as
/// `AppStoreLocalRendererPairingTests` does. What the peer received is what `SyncHost` broadcast.
///
/// The node's ledger commit depends on the process's persistence: a swiftpm test process has no
/// writable defaults domain, so under the default persistence the commit fails and nothing is ever
/// broadcast. The node here runs on `makePurgeIsolatedPersistence` (from `CredentialMeshTests`), a
/// per-test defaults suite that commits as on a device, so an ordinary kind always lands and the
/// broadcast assertions always run.
@MainActor
@Suite(
    "AppStore vault tombstones", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreVaultTombstoneTests {
    private nonisolated static let vault =
        CredentialKind.vaultEntry(UUID(uuidString: "11111111-2222-4333-8444-555555555555")!)
    /// No entry id, still a vault kind.
    private nonisolated static let malformed =
        CredentialKind(rawValue: "vault-entry/11111111-2222-4333-8444-55555555555X")
    private nonisolated static let ordinary = CredentialKind.githubToken
    private nonisolated static let control = CredentialKind.claudeOAuth
    private nonisolated static let sender = "ORIGIN-OTHER-DEVICE"

    private nonisolated static func isOutcome(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .ready, .wireError, .failed, .closed: true
        default: false
        }
    }

    private nonisolated static func revokedKinds(_ event: SyncClient.Event) -> [CredentialKind]? {
        if case .credentialRevoked(let tombstones) = event { return tombstones.map(\.kind) }
        return nil
    }

    private final class LoopbackPeerChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        let peerDescription = "127.0.0.1:50321"
        let transport: SyncTransportHint? = .lan

        init(_ inner: MemoryChannel) { self.inner = inner }

        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) { inner.send(frame) }
        func close() { inner.close() }
    }

    private struct Harness {
        let runtime: AppHydrangeaNodeRuntime
        let fixture: AppStoreHydrangeaFixture
        let persistence: PurgeIsolatedPersistence
        let client: SyncClient
        let recorder: EventRecorder
        var store: AppStore { fixture.store }
    }

    /// A store serving a member that advertised `canHoldVaultEntries`, connected and registered, on
    /// a persistence runtime the node can commit through.
    private func makeHarness() async throws -> Harness {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        let fixture = try await AppStoreHydrangeaFixture()
        let persistence = try makePurgeIsolatedPersistence(
            database: fixture.database,
            dispatchGate: fixture.store.hydrangeaDispatchStore
                as? any HydrangeaPersistenceServingGate)
        // The probe's dependencies, with only the persistence runtime swapped, and only for this
        // fixture's store (the override is process-global).
        let target = fixture.store
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            var dependencies = runtime.replaceDependencies(appStore: store, live: live)
            guard store === target else { return dependencies }
            dependencies.persistenceRuntime = persistence.runtime
            return dependencies
        }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let code = try #require(await fixture.store.beginLocalRendererPairing(port: 50321))

        let identity = DeviceIdentity()
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(LoopbackPeerChannel(serverChannel))
        let client = SyncClient(
            channel: clientChannel, identity: identity,
            hostStaticKey: runtime.identity.staticPublicKey, mode: .pair(secret: code),
            deviceID: identity.hostID, deviceLabel: "WinUI renderer", scopeClaim: .control,
            deviceKind: "windows",
            clientCaps: WireClientCapabilities(
                mesh: 1, canSyncRoster: true, canHoldVaultEntries: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let outcome = await recorder.waitFor { Self.isOutcome($0) }
        let harness = Harness(
            runtime: runtime, fixture: fixture, persistence: persistence, client: client,
            recorder: recorder)
        guard case .ready = outcome else {
            Issue.record("the recording peer was not welcomed: \(outcome)")
            return harness
        }
        let host = try #require(fixture.store.syncHost)
        #expect(await hydrangeaEventually { await host.hasConnection(deviceID: identity.hostID) })
        return harness
    }

    private func tearDown(_ harness: Harness) async {
        await harness.client.disconnect()
        await harness.store.stopSyncServer()
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        harness.fixture.cleanup()
        harness.persistence.cleanup()
    }

    private static func tombstone(_ kind: CredentialKind) -> CredentialTombstone {
        CredentialTombstone(
            kind: kind, deletedAt: Date(timeIntervalSince1970: 1_800_000_000),
            originDeviceID: sender)
    }

    private func ledger(_ store: AppStore) async -> [CredentialTombstone] {
        await store.credentialTombstones() ?? []
    }

    /// Whether `kind` was committed to the node's ledger, with no failure to record reported. On the
    /// isolated persistence an ordinary kind always commits.
    private func landed(_ kind: CredentialKind, on store: AppStore) async -> Bool {
        let landed = await ledger(store).contains { $0.kind == kind }
        return landed && store.lastError?.contains("could not be recorded") != true
    }

    private func expectNoVaultKindRecorded(on store: AppStore) async {
        let stones = await ledger(store)
        #expect(!stones.contains { $0.kind.isVaultEntry })
    }

    /// What the peer was sent: exactly the ordinary kinds expected, in the first revocation it saw
    /// (a later control revocation of another kind proves nothing earlier was sent or is still on its
    /// way), and no vault kind in anything it has buffered.
    private func expectOnlyOrdinaryWasBroadcast(
        _ harness: Harness, expected: [CredentialKind]
    ) async {
        for kind in expected {
            let didLand = await landed(kind, on: harness.store)
            #expect(didLand, "\(kind.rawValue) did not commit on the isolated persistence")
            // A kind that did not commit is never broadcast, and waiting for it would never end.
            guard didLand else { return }
        }
        let event = await harness.recorder.waitFor { Self.revokedKinds($0) != nil }
        #expect(Self.revokedKinds(event) == expected)
        let sawVaultKind = await harness.recorder.hasBuffered {
            Self.revokedKinds($0)?.contains(where: \.isVaultEntry) == true
        }
        #expect(!sawVaultKind)
    }

    // MARK: A wire or gossip revocation (receiveCredentialRevocation)

    @Test("a revocation with vault kinds records and broadcasts only the ordinary one")
    func receivedMixedBatchKeepsOnlyTheOrdinaryKind() async throws {
        let harness = try await makeHarness()
        let store = harness.store
        store.lastError = nil

        await store.receiveCredentialRevocation(
            [Self.tombstone(Self.vault), Self.tombstone(Self.malformed),
             Self.tombstone(Self.ordinary)],
            from: Self.sender)

        await expectNoVaultKindRecorded(on: store)
        await expectOnlyOrdinaryWasBroadcast(harness, expected: [Self.ordinary])
        await tearDown(harness)
    }

    @Test("a revocation made only of vault kinds records and broadcasts nothing")
    func receivedVaultOnlyBatchDoesNothing() async throws {
        let harness = try await makeHarness()
        let store = harness.store
        store.lastError = nil
        let before = await ledger(store)

        await store.receiveCredentialRevocation(
            [Self.tombstone(Self.vault), Self.tombstone(Self.malformed)],
            from: Self.sender)

        // Nothing reached the record step: the ledger is as it was and no failure to record is
        // reported (a batch that got there would have written a vault kind or failed to).
        #expect(await ledger(store) == before)
        #expect(store.lastError?.contains("could not be recorded") != true)

        // A control revocation of another kind goes out next; if the vault-only batch had been
        // broadcast, the peer would have seen it first.
        await store.receiveCredentialRevocation([Self.tombstone(Self.control)], from: Self.sender)
        await expectOnlyOrdinaryWasBroadcast(harness, expected: [Self.control])
        await expectNoVaultKindRecorded(on: store)
        await tearDown(harness)
    }

    // MARK: The local entry point (revokeCredentialMeshWide)

    @Test("revoking a vault kind from the app does nothing, whether well formed or not")
    func revokingAVaultKindMeshWideDoesNothing() async throws {
        let harness = try await makeHarness()
        let store = harness.store
        store.lastError = nil
        let before = await ledger(store)

        await store.revokeCredentialMeshWide(Self.vault)
        await store.revokeCredentialMeshWide(Self.malformed)

        #expect(await ledger(store) == before)
        #expect(store.lastError?.contains("could not be recorded") != true)

        await store.revokeCredentialMeshWide(Self.control)
        await expectOnlyOrdinaryWasBroadcast(harness, expected: [Self.control])
        await expectNoVaultKindRecorded(on: store)
        await tearDown(harness)
    }

    @Test("revoking an ordinary kind from the app still records it")
    func revokingAnOrdinaryKindMeshWideStillWorks() async throws {
        let harness = try await makeHarness()
        let store = harness.store
        store.lastError = nil

        await store.revokeCredentialMeshWide(Self.ordinary)

        await expectOnlyOrdinaryWasBroadcast(harness, expected: [Self.ordinary])
        await tearDown(harness)
    }
}
