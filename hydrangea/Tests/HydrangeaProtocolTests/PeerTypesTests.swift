import Foundation
import Testing

@testable import HydrangeaProtocol

@Suite("Peer wire types")
struct PeerTypesTests {
    @Test func writerHeadCapabilityDefaultsFalseWhenAbsent() throws {
        let legacy = LegacyClientCapabilities(mesh: 1)
        let json = try ProtocolJSON.encode(legacy)
        let jsonDecoded = try ProtocolJSON.decode(WireClientCapabilities.self, from: json)
        #expect(jsonDecoded.canReadHydrangeaWriterHeads == false)

        let cbor = try CBOREncoder().encode(legacy)
        let cborDecoded = try CBORDecoder().decode(WireClientCapabilities.self, from: cbor)
        #expect(cborDecoded.canReadHydrangeaWriterHeads == false)
    }

    @Test func writerHeadCapabilityIsOmittedWhenFalseAndRoundTripsWhenTrue() throws {
        for dialect in HydrangeaWireDialect.allCases {
            let disabled = WireClientCapabilities(canReadHydrangeaWriterHeads: false)
            let disabledJSON = try ProtocolJSON.encode(disabled, wireDialect: dialect)
            let disabledJSONProbe = try ProtocolJSON.decode(
                WriterHeadCapabilityProbe.self, from: disabledJSON)
            #expect(disabledJSONProbe.canReadHydrangeaWriterHeads == nil)
            let disabledCBOR = try CBOREncoder(wireDialect: dialect).encode(disabled)
            let disabledCBORProbe = try CBORDecoder().decode(
                WriterHeadCapabilityProbe.self, from: disabledCBOR)
            #expect(disabledCBORProbe.canReadHydrangeaWriterHeads == nil)

            let enabled = WireClientCapabilities(canReadHydrangeaWriterHeads: true)
            let enabledJSON = try ProtocolJSON.encode(enabled, wireDialect: dialect)
            let enabledJSONProbe = try ProtocolJSON.decode(
                WriterHeadCapabilityProbe.self, from: enabledJSON)
            #expect(enabledJSONProbe.canReadHydrangeaWriterHeads == true)
            #expect(try ProtocolJSON.decode(WireClientCapabilities.self, from: enabledJSON)
                .canReadHydrangeaWriterHeads == true)

            let enabledCBOR = try CBOREncoder(wireDialect: dialect).encode(enabled)
            let enabledCBORProbe = try CBORDecoder().decode(
                WriterHeadCapabilityProbe.self, from: enabledCBOR)
            #expect(enabledCBORProbe.canReadHydrangeaWriterHeads == true)
            #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: enabledCBOR)
                .canReadHydrangeaWriterHeads == true)
        }
    }

    private struct LegacyClientCapabilities: Codable {
        let mesh: Int
    }

    private struct WriterHeadCapabilityProbe: Decodable {
        let canReadHydrangeaWriterHeads: Bool?
    }
}
