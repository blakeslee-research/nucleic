import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 §8.19: the heartbeat's stdin positions are an additive optional key.
@Suite("C5 heartbeat stdin positions: additive wire")
struct LeaseStdinPositionWireTests {
    private let leaseID = UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C5")!
    private let execID = UUID(uuidString: "E0EC0000-0000-4000-8000-0000000000C5")!

    @Test("without positions the heartbeat's bytes are unchanged; with them they round-trip")
    func additive() throws {
        let plain = LeaseHeartbeat(grantorEpoch: "boot-7", leaseIDs: [leaseID])
        let plainBytes = try ProtocolJSON.encode(plain)
        #expect(!String(decoding: plainBytes, as: UTF8.self).contains("stdin"))
        #expect(try ProtocolJSON.decode(LeaseHeartbeat.self, from: plainBytes).stdin == nil)

        // An empty list is the same as none: nothing is written.
        let empty = LeaseHeartbeat(grantorEpoch: "boot-7", leaseIDs: [leaseID], stdin: [])
        #expect(try ProtocolJSON.encode(empty) == plainBytes)

        let held = LeaseHeartbeat(
            grantorEpoch: "boot-7", leaseIDs: [leaseID],
            stdin: [LeaseStdinPosition(leaseID: leaseID, execID: execID, offset: 4_096, closed: true),
                    LeaseStdinPosition(leaseID: leaseID, execID: execID, offset: 0)])
        let bytes = try ProtocolJSON.encode(held)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains(#""closed":true"#))
        #expect(text.contains(#""offset":4096"#))
        #expect(try ProtocolJSON.decode(LeaseHeartbeat.self, from: bytes) == held)
    }

    @Test("an open position omits `closed`, and an older position without it decodes as open")
    func closedIsOptional() throws {
        let open = LeaseStdinPosition(leaseID: leaseID, execID: execID, offset: 7)
        let bytes = try ProtocolJSON.encode(open)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("closed"))
        #expect(try ProtocolJSON.decode(LeaseStdinPosition.self, from: bytes) == open)
    }
}
