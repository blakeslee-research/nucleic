import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaMesh

/// The capability flip (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.3, N3): every dial this build's
/// peer client makes advertises `canServeHydrangeaTrace`, now that the node routes received `trace`
/// heads into the `hydrangea-trace/` root (see `HydrangeaTraceReplicationTests`).
@Suite("Hydrangea trace capability")
struct HydrangeaTraceCapabilityTests {
    @Test func thePeerClientAdvertisesTheCapabilityOnEveryDial() throws {
        let config = PeerClient.Config(deviceID: "mac-a", deviceLabel: "Mac A")
        #expect(config.clientCaps.canServeHydrangeaTrace)
        #expect(config.clientCaps(hydrangeaStorage: nil).canServeHydrangeaTrace)

        let encoded = try JSONEncoder().encode(config.clientCaps)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["canServeHydrangeaTrace"] as? Bool == true)
        let decoded = try JSONDecoder().decode(WireClientCapabilities.self, from: encoded)
        #expect(decoded.canServeHydrangeaTrace)
    }

    @Test func aDefaultClientStillOmitsIt() throws {
        // Protocol-only clients (the phone, smoke tools) build their own capabilities and keep the
        // byte-identical hello: the flag is encoded only when true.
        let encoded = try JSONEncoder().encode(WireClientCapabilities(mesh: 1, canCast: true))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("canServeHydrangeaTrace"))
    }
}
