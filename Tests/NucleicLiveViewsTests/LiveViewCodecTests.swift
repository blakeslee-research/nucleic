import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Live view codec and facet")
struct LiveViewCodecTests {
    @Test("malformed headers throw")
    func malformed() {
        #expect(throws: LiveViewPayloadError.self) {
            try LiveViewBlobCodec.unpack(body: .object([:]), blob: Data())
        }
        #expect(throws: LiveViewPayloadError.self) {
            try LiveViewBlobCodec.unpack(
                body: .object(["kind": .string("k"), "z": .number(1)]), blob: Data([1, 2]))
        }
        #expect(throws: LiveViewPayloadError.self) {
            try LiveViewBlobCodec.unpack(
                body: .object([
                    "kind": .string("k"), "z": .number(1),
                    "n": .number(Double(LiveViewBlobCodec.maxInflatedBytes + 1)),
                ]), blob: Data([1, 2]))
        }
    }
}
