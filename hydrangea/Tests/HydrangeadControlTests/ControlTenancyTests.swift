import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

/// Node tenancy wave T2: the optional fields the pairing bodies gained. They are omitted when nil
/// (so every frame the corpus pins keeps its bytes: `ControlFixtureTests` encodes each vector's
/// frame, with these fields nil, and compares it to the committed bytes) and decode from an older
/// daemon's frame without them.
@Suite struct ControlTenancyTests {
    static let at = Date(timeIntervalSince1970: 1_700_000_000)
    static let request = "3B0A9C1E-0000-4000-8000-00000000BB02"

    static func json(_ frame: ControlRequestFrame) throws -> String {
        String(
            decoding: try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect),
            as: UTF8.self)
    }

    static func json(_ frame: ControlReplyFrame) throws -> String {
        String(
            decoding: try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect),
            as: UTF8.self)
    }

    @Test("a mesh peer and a paired device carry trust, and a paired device its grants")
    func trustRoundTrip() throws {
        let joined = ControlReplyFrame(
            id: 12,
            reply: .pairingJoined(
                ControlPairingJoined(
                    peer: ControlMeshPeer(
                        deviceID: "host-a", label: "build-01", kind: .mac, connected: true,
                        grantedScope: .view, trust: .guest))))
        let devices = ControlReplyFrame(
            id: 13,
            reply: .pairedDevices(
                ControlPairedDevices(devices: [
                    ControlPairedDevice(
                        deviceID: "device-b", label: "lab-02", kind: .headless, scope: .control,
                        pairedAt: Self.at, lastSeenAt: nil, trust: .guest,
                        grants: [.meshView, .meshDispatch]),
                    ControlPairedDevice(
                        deviceID: "device-c", label: "lab-03", kind: .mac, scope: .control,
                        pairedAt: Self.at, lastSeenAt: nil),
                ])))
        for frame in [joined, devices] {
            #expect(try ControlCodec.decodeReply(ControlCodec.encode(frame)) == frame)
            let json = try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect)
            #expect(try ProtocolJSON.decode(ControlReplyFrame.self, from: json) == frame)
        }
        // A member row (no trust, no grants) stays the pre-T2 shape.
        guard case .pairedDevices(let decoded) = try ProtocolJSON.decode(
            ControlReplyFrame.self,
            from: ProtocolJSON.encode(devices, wireDialect: HydrangeadControlAPI.wireDialect)).reply
        else {
            Issue.record("expected pairedDevices")
            return
        }
        #expect(decoded.devices[0].trust == .guest)
        #expect(decoded.devices[0].grants == [.meshView, .meshDispatch])
        #expect(decoded.devices[1].trust == nil)
        #expect(decoded.devices[1].grants == nil)
    }
}
