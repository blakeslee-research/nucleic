import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Credential vault V3, part P1 (vault plan §6.2.2, §6.2.4): the `canHostVaultExecutors` bit seen from the dialing side.
/// The bit is a host fact: it rides `Welcome` only, `PeerClient.observation(from:at:)` records it, and
/// `peerHostsVaultExecutors(_:)` answers from the live session's `Welcome` so a broker opens `org.hydrangea.vault.fill`
/// only to a host that serves it. A real `PeerClient` dials a real `SyncHost` over in-memory pipes; every wait is bounded.
@Suite struct VaultExecutorBitTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func welcome(hosting: Bool, holding: Bool = false) -> Welcome {
        Welcome(
            grantedScope: .control, host: HostInfo(hostID: "host", hostName: "Host"),
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canHoldVaultEntries: holding,
                canHostVaultExecutors: hosting))
    }

    // MARK: The observation built from a Welcome

    @Test(arguments: [false, true])
    func observationRecordsTheBitFromTheWelcome(_ hosting: Bool) {
        let observation = PeerClient.observation(from: Self.welcome(hosting: hosting), at: Self.now)
        #expect(observation.lastAdvertisedCanHostVaultExecutors == hosting)
        // The neighbouring bit is its own fact.
        #expect(observation.lastAdvertisedCanHoldVaultEntries == false)
        #expect(observation.observedAt == Self.now)
    }

    @Test func theTwoVaultBitsAreRecordedIndependently() {
        let holdingOnly = PeerClient.observation(from: Self.welcome(hosting: false, holding: true), at: Self.now)
        #expect(holdingOnly.lastAdvertisedCanHoldVaultEntries == true)
        #expect(holdingOnly.lastAdvertisedCanHostVaultExecutors == false)
        let both = PeerClient.observation(from: Self.welcome(hosting: true, holding: true), at: Self.now)
        #expect(both.lastAdvertisedCanHoldVaultEntries == true)
        #expect(both.lastAdvertisedCanHostVaultExecutors == true)
    }

    @Test func theObservationFoldsLiveNotSticky() {
        var record = PeerWireObservation()
        record.merge(PeerClient.observation(from: Self.welcome(hosting: true), at: Self.now))
        #expect(record.lastAdvertisedCanHostVaultExecutors == true)
        // A host that stops hosting executors (its vault turned off, a build without the bit) clears it on the next
        // welcome: a fill view is never opened on a stale record.
        record.merge(PeerClient.observation(from: Self.welcome(hosting: false), at: Self.now + 5))
        #expect(record.lastAdvertisedCanHostVaultExecutors == false)
        // A late-delivered older observation is dropped.
        record.merge(PeerClient.observation(from: Self.welcome(hosting: true), at: Self.now + 1))
        #expect(record.lastAdvertisedCanHostVaultExecutors == false)
    }

    // MARK: The live accessor

    private struct Rig {
        let client: PeerClient
        let host: SyncHost
        let hostID: String
        let store: InMemoryPairedDeviceStore

        func stop() async {
            await client.stop()
            await host.stop()
        }
    }

    /// A node that dials one member host whose bridge advertises `capabilities`.
    private static func rig(capabilities: WireCapabilities) async throws -> Rig {
        let bridge = FakeSyncBridge(capabilities: capabilities)
        let hostIdentity = DeviceIdentity()
        let hostStore = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: hostStore)
        try await host.start(listener: listener)

        let me = DeviceIdentity()
        await hostStore.upsert(PairedDevice(
            deviceID: me.hostID, label: "Broker", staticPublicKey: me.staticPublicKey,
            signingPublicKey: me.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac, capabilities: .hostAndAgents))

        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: listener)
        let store = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: hostIdentity.hostID, label: "Host", staticPublicKey: hostIdentity.staticPublicKey,
            signingPublicKey: hostIdentity.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-a.local:41000"))])
        let client = PeerClient(
            identity: me, store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: me.hostID, deviceLabel: "Broker",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50), directEnabled: false))
        _ = await client.start()
        return Rig(client: client, host: host, hostID: hostIdentity.hostID, store: store)
    }

    private static func waitUntilConnected(_ rig: Rig) async -> Bool {
        let live = await poll(timeout: .seconds(10)) { () -> [Bool] in
            let presence = await rig.client.presences().first { $0.deviceID == rig.hostID }
            return presence?.connected == true ? [true] : []
        }
        return !live.isEmpty
    }

    @Test(arguments: [false, true])
    func theAccessorFollowsTheLiveWelcome(_ hosting: Bool) async throws {
        let rig = try await Self.rig(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true, canHostVaultExecutors: hosting))
        let connected = await Self.waitUntilConnected(rig)
        #expect(connected, "the dialer never connected")
        // The welcome is folded in before the session is ready; wait for the answer rather than for a sleep.
        if hosting {
            let seen = await poll(timeout: .seconds(10)) { () -> [Bool] in
                await rig.client.peerHostsVaultExecutors(rig.hostID) ? [true] : []
            }
            #expect(!seen.isEmpty, "a host that serves the fill view was never reported")
        } else {
            try await Task.sleep(for: .milliseconds(200))
            #expect(!(await rig.client.peerHostsVaultExecutors(rig.hostID)))
        }
        #expect(await rig.client.peerHostsVaultExecutors(rig.hostID) == hosting)
        // The other bit is not set by this host, and a device that is not connected is not a host.
        #expect(!(await rig.client.peerAdvertisesVaultEntries(rig.hostID)))
        #expect(!(await rig.client.peerHostsVaultExecutors("not-connected")))
        // The stored fleet record carries the same fact, written from the welcome.
        let record = await poll(timeout: .seconds(10)) { () -> [Bool] in
            guard let observed = await rig.store.device(rig.hostID)?.wireObservation?.lastAdvertisedCanHostVaultExecutors
            else { return [] }
            return [observed]
        }
        #expect(record == [hosting])
        // Once the client stops there is no live session: the answer is false whatever the host advertised.
        await rig.client.stop()
        #expect(!(await rig.client.peerHostsVaultExecutors(rig.hostID)))
        await rig.host.stop()
    }

    @Test func aHostWithBothBitsAnswersForEachSeparately() async throws {
        let rig = try await Self.rig(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true, canHoldVaultEntries: true,
            canHostVaultExecutors: true))
        let both = await poll(timeout: .seconds(10)) { () -> [Bool] in
            let hosts = await rig.client.peerHostsVaultExecutors(rig.hostID)
            let holds = await rig.client.peerAdvertisesVaultEntries(rig.hostID)
            return hosts && holds ? [true] : []
        }
        #expect(!both.isEmpty)
        await rig.stop()
    }
}
