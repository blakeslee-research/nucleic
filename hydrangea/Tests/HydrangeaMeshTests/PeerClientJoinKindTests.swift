import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// T3-8 (owner decision v): a Mac that pastes another host's code joins only a host that declares `mac` or `cloud`. Any
/// other declared kind is refused after its `Welcome` and before the pin, with `PeerPairError.declined` and the T3-8
/// text (G15); a joiner of another kind (a `hydrangead` pairing as `headless`) is unchanged. A real `PeerClient` pairs
/// with a real `SyncHost` whose fake bridge declares the host kind.
@Suite struct PeerClientJoinKindTests {
    private struct Outcome {
        let error: (any Error)?
        let pins: [PairedDevice]
        let hostID: String
    }

    private func pair(selfKind: PeerKind, hostKind: PeerKind) async throws -> Outcome {
        let bridge = FakeSyncBridge()
        await bridge.setHostKind(hostKind)
        let hostIdentity = DeviceIdentity()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore())
        let listener = ManualListener()
        try await host.start(listener: listener)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "host.local", to: listener)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let client = PeerClient(
            identity: identity, store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: "Joiner", selfKind: selfKind,
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        let payload = await host.beginPairing(lanHost: "host.local", lanPort: 41000)
        var failure: (any Error)?
        do {
            try await client.pair(with: payload.qrString())
        } catch {
            failure = error
        }
        let pins = await store.all()
        await client.stop()
        await host.stop()
        return Outcome(error: failure, pins: pins, hostID: hostIdentity.hostID)
    }

    private static func t38Text(_ kind: PeerKind) -> String {
        "This device declares itself \(kind.rawValue), not a Mac or a runner. "
            + "Pair it from its own side (hydrangead pair --code)."
    }

    @Test(arguments: [PeerKind.headless, PeerKind.iphone])
    func macRefusesToJoinAHostOfAnotherKind(_ hostKind: PeerKind) async throws {
        let outcome = try await pair(selfKind: .mac, hostKind: hostKind)
        let refusal = outcome.error as? PeerPairError
        #expect(refusal == PeerPairError.declined(Self.t38Text(hostKind)))
        #expect(outcome.pins.isEmpty)
        #expect(GuestMeshFixture.logLines(
            "pairing: refused to join \(GuestMeshFixture.short(outcome.hostID)): host declares "
                + hostKind.rawValue).count == 1)
    }

    @Test(arguments: [PeerKind.mac, PeerKind.cloud])
    func macJoinsAMacOrARunnerAsToday(_ hostKind: PeerKind) async throws {
        let outcome = try await pair(selfKind: .mac, hostKind: hostKind)
        #expect(outcome.error == nil)
        #expect(outcome.pins.map(\.deviceID) == [outcome.hostID])
        #expect(outcome.pins.first?.kind == hostKind)
        #expect(outcome.pins.first?.isGuest == false)
    }

    @Test func headlessJoinerPairsWithAHeadlessHostAsToday() async throws {
        let outcome = try await pair(selfKind: .headless, hostKind: .headless)
        #expect(outcome.error == nil)
        #expect(outcome.pins.map(\.deviceID) == [outcome.hostID])
        #expect(outcome.pins.first?.kind == .headless)
    }
}
