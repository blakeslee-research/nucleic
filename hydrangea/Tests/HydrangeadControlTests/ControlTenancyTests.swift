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

    @Test("pairingJoin carries requestedGrants and round-trips in both encodings")
    func joinRoundTrip() throws {
        let frame = ControlRequestFrame(
            id: 3,
            request: .pairingJoin(
                ControlPairingJoin(code: "c", requestedGrants: [.meshView, .meshDispatch])))
        #expect(try ControlCodec.decodeRequest(ControlCodec.encode(frame)) == frame)
        let json = try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect)
        #expect(try ProtocolJSON.decode(ControlRequestFrame.self, from: json) == frame)
        #expect(String(decoding: json, as: UTF8.self).contains("mesh.dispatch"))
    }

    @Test("a pairingJoin with no grants is the pre-T2 body")
    func joinWithoutGrantsKeepsItsBytes() throws {
        let frame = ControlRequestFrame(
            id: 12, request: .pairingJoin(ControlPairingJoin(code: "hydrangea-pair:v1:example")))
        let json = try Self.json(frame)
        #expect(!json.contains("requestedGrants"))
        #expect(json == #"{"body":{"code":"hydrangea-pair:v1:example"},"id":12,"t":"pairingJoin"}"#)
        // A frame from a client that predates the field decodes with it nil.
        guard case .pairingJoin(let join) = try ProtocolJSON.decode(
            ControlRequestFrame.self, from: Data(json.utf8)).request
        else {
            Issue.record("expected pairingJoin")
            return
        }
        #expect(join.requestedGrants == nil)
    }

    @Test("an inbound request shows the device's kind and the grants it asked for")
    func requestRoundTrip() throws {
        let asked = ControlPairingRequest(
            requestID: Self.request, deviceID: "device-b", label: "lab-02", staticPublicKey: nil,
            requestedAt: Self.at, deadline: Self.at.addingTimeInterval(120), kind: .headless,
            requestedGrants: [.meshView])
        let frame = ControlReplyFrame(
            id: 10, reply: .pairingRequests(ControlPairingRequests(requests: [asked])))
        #expect(try ControlCodec.decodeReply(ControlCodec.encode(frame)) == frame)
        let json = try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect)
        #expect(try ProtocolJSON.decode(ControlReplyFrame.self, from: json) == frame)
        let plain = ControlReplyFrame(
            id: 10,
            reply: .pairingRequests(
                ControlPairingRequests(requests: [
                    ControlPairingRequest(
                        requestID: Self.request, deviceID: "device-b", label: "lab-02",
                        staticPublicKey: nil, requestedAt: Self.at,
                        deadline: Self.at.addingTimeInterval(120))
                ])))
        let text = try Self.json(plain)
        #expect(!text.contains("requestedGrants"))
        #expect(!text.contains("\"kind\""))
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

    @Test("members and members' peers encode without any T2 key")
    func absentFieldsAreOmitted() throws {
        let peer = ControlReplyFrame(
            id: 12,
            reply: .pairingJoined(
                ControlPairingJoined(
                    peer: ControlMeshPeer(
                        deviceID: "host-a", label: "build-01", kind: .cloud, connected: true,
                        grantedScope: .control))))
        let device = ControlReplyFrame(
            id: 13,
            reply: .pairedDevices(
                ControlPairedDevices(devices: [
                    ControlPairedDevice(
                        deviceID: "device-b", label: "lab-02", kind: .cloud, scope: .control,
                        pairedAt: Self.at, lastSeenAt: Self.at.addingTimeInterval(60))
                ])))
        for frame in [peer, device] {
            let text = try Self.json(frame)
            #expect(!text.contains("trust"))
            #expect(!text.contains("grants"))
        }
    }

    @Test("a frame from a daemon that predates T2 decodes with the new fields nil")
    func olderDaemonFramesDecode() throws {
        let old = #"{"t":"pairedDevices","id":13,"body":{"devices":[{"deviceID":"d","label":"l","kind":"cloud","scope":"control","pairedAt":0}]}}"#
        guard case .pairedDevices(let list) = try ProtocolJSON.decode(
            ControlReplyFrame.self, from: Data(old.utf8)).reply
        else {
            Issue.record("expected pairedDevices")
            return
        }
        #expect(list.devices.first?.trust == nil)
        #expect(list.devices.first?.grants == nil)
        // A newer daemon's unknown trust value and grant name survive as raw values.
        let newer = #"{"t":"pairedDevices","id":13,"body":{"devices":[{"deviceID":"d","label":"l","kind":"cloud","scope":"control","pairedAt":0,"trust":"observer","grants":["mesh.teleport"]}]}}"#
        guard case .pairedDevices(let next) = try ProtocolJSON.decode(
            ControlReplyFrame.self, from: Data(newer.utf8)).reply
        else {
            Issue.record("expected pairedDevices")
            return
        }
        #expect(next.devices.first?.trust?.rawValue == "observer")
        #expect(next.devices.first?.grants == [DeviceGrant(rawValue: "mesh.teleport")])
    }
}
