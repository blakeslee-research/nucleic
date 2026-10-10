import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Live view codec and facet")
struct LiveViewCodecTests {
    @Test("small blobs are never deflated")
    func smallStaysRaw() throws {
        let packed = LiveViewBlobCodec.pack(bytes: Data("hi".utf8), kind: "k", deflate: true)
        #expect(packed.body == .object(["kind": .string("k")]))
        let unpacked = try LiveViewBlobCodec.unpack(body: packed.body, blob: packed.blob)
        #expect(unpacked.kind == "k")
        #expect(unpacked.blob == Data("hi".utf8))
    }

    @Test("repetitive blobs deflate where the platform can, and round-trip either way")
    func largeRoundTrips() throws {
        let rows = (0..<200).map { i in
            ShellViewRow(
                seq: UInt64(i), atMs: 1_780_000_000_000 + Int64(i), environment: 0, shell: 0,
                kind: "exec", summary: "swift build --product nucleic", details: .substitution)
        }
        let snapshot = ShellViewSnapshot(rows: rows)
        let packed = try LiveViewBlobCodec.pack(snapshot, kind: ShellViewSnapshot.kind, deflate: true)
        let raw = try CBOREncoder().encode(snapshot)
        if LiveViewBlobCodec.canDeflate {
            #expect(packed.body.objectValue?["z"]?.intValue == 1)
            #expect(packed.body.objectValue?["n"]?.intValue == raw.count)
            #expect(packed.blob.count < raw.count / 2)
        } else {
            #expect(packed.blob == raw)
        }
        let unpacked = try LiveViewBlobCodec.unpack(body: packed.body, blob: packed.blob)
        #expect(unpacked.kind == ShellViewSnapshot.kind)
        #expect(try LiveViewBlobCodec.decode(ShellViewSnapshot.self, from: unpacked) == snapshot)
    }

    @Test("deflate off sends raw")
    func deflateOff() throws {
        let bytes = Data(repeating: 0x41, count: 8192)
        let packed = LiveViewBlobCodec.pack(bytes: bytes, kind: "k", deflate: false)
        #expect(packed.blob == bytes)
        #expect(packed.body.objectValue?["z"] == nil)
    }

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

    @Test("the views facet round-trips through appFacets and gates on version")
    func facet() {
        let facets = NucleicViewsFacet.current.setting(in: ["other": .bool(true)])
        #expect(facets["other"] == .bool(true))
        let parsed = NucleicViewsFacet(facets: facets)
        #expect(parsed == NucleicViewsFacet.current)
        #expect(parsed?.serves(\.shell) == true)
        #expect(parsed?.serves(\.files) == true)
        #expect(NucleicViewsFacet(shell: 1).serves(\.files) == false)
        #expect(NucleicViewsFacet(facets: nil) == nil)
        #expect(NucleicViewsFacet(shell: 2).serves(\.shell) == false)
    }
}
