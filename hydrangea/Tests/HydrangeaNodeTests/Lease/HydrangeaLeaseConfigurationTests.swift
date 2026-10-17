import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

@Suite("Lease serving configuration")
struct HydrangeaLeaseConfigurationTests {
    private func configuration() -> HydrangeaNode.Configuration {
        HydrangeaNode.Configuration(
            hostName: "Lease Config", selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: URL(fileURLWithPath: "/tmp/lease-config"), profile: .headless)
    }

    @Test("Empty serves nothing and is omitted when encoded")
    func emptyIsOmitted() throws {
        let config = configuration()
        #expect(config.leaseServing.isEmpty)
        let json = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        #expect(!json.contains("leaseServing"))
    }

    @Test("Served classes round-trip sorted; an unknown class is dropped, not fatal")
    func roundTrip() throws {
        var config = configuration()
        config.leaseServing = [.linuxVM, .macOSVM]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(config)
        #expect(String(decoding: data, as: UTF8.self)
            .contains(#""leaseServing":["linuxVM","macOSVM"]"#))
        #expect(try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: data) == config)

        var object = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["leaseServing"] = ["linuxVM", "quantumVM"]
        let future = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: future)
        #expect(decoded.leaseServing == [.linuxVM])
    }

    @Test("A full window of output frames stays under the mux's append cap on either path")
    func frameSizeFitsTheMuxCap() {
        let window = LiveViewLimits.windowRange.upperBound
        for (pathClass, cap) in [(LiveViewPath.PathClass.local, 256 * 1024), (.relayed, 64 * 1024)] {
            let bytes = HydrangeaLeaseGrantor.frameBytes(
                for: LiveViewPath(pathClass: pathClass, budgetBytesPerSecond: nil))
            // `approximateByteCount` adds the view id, the epoch and 48 bytes per frame.
            #expect(window * (bytes + 128 + 64 + 48) < cap)
        }
    }

    @Test("Stamps answer each borrowed session's grantors and report changes")
    func stamps() {
        let stamps = HydrangeaLeaseGrantorStamps()
        let a = SessionID(rawValue: "a")
        let b = SessionID(rawValue: "b")
        #expect(stamps.replace([a: ["desk", "attic"]]) == [a])
        #expect(stamps.grantorIDs(for: a) == ["desk", "attic"])
        #expect(stamps.grantorIDs(for: b).isEmpty)
        #expect(stamps.replace([a: ["desk", "attic"]]).isEmpty)
        #expect(stamps.replace([:]) == [a])
        #expect(stamps.grantorIDs(for: a).isEmpty)
    }
}
