import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

/// Byte-for-byte pins for the daemon control protocol v1 (`hydrangea/fixtures/hydrangead-control/v1/`).
///
/// Its own corpus, not `protocol-abi`: the control socket is a local API with its own version (SDK
/// design §4), so it never touches the mesh's frozen v2 corpus. One vector per request tag under
/// `request/` and one per reply tag under `reply/`, each as `<tag>.cbor.hex` (the wire bytes:
/// the SDK CBOR encoder's deterministic output) and `<tag>.json` (the same frame through
/// `ProtocolJSON`, for review and for non-Swift clients).
///
/// After an intentional change, regenerate from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES=1 swift test --filter ControlFixtureTests
///
/// and review the diff as a protocol change. Additive changes (an optional field, a new tag listed
/// in `welcome.verbs`) stay version 1; anything else starts `v2/`.
@Suite struct ControlFixtureTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeadControlTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/hydrangead-control/v1", isDirectory: true)

    static let updating =
        ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES"] == "1"

    @Test("every request and reply tag has exactly one vector")
    func coverage() {
        #expect(ControlFixtureVectors.requests.map(\.request.tag) == ControlRequest.tags)
        #expect(ControlFixtureVectors.replies.map(\.reply.tag) == ControlReply.tags)
    }

    @Test("request vectors match the codecs byte for byte")
    func requests() throws {
        try Self.verify(
            ControlFixtureVectors.requests, directory: "request", tag: \.request.tag,
            decode: { try ControlCodec.decodeRequest($0) }, decodeJSON: {
                try ProtocolJSON.decode(ControlRequestFrame.self, from: $0)
            })
    }

    @Test("reply vectors match the codecs byte for byte")
    func replies() throws {
        try Self.verify(
            ControlFixtureVectors.replies, directory: "reply", tag: \.reply.tag,
            decode: { try ControlCodec.decodeReply($0) }, decodeJSON: {
                try ProtocolJSON.decode(ControlReplyFrame.self, from: $0)
            })
    }

    @Test("the corpus holds request/, reply/ and the README, nothing else")
    func treeShape() throws {
        let top = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        #expect(top == ["README.md", "request", "reply"])
    }

    static func verify<Frame: Codable & Equatable>(
        _ frames: [Frame], directory: String, tag: (Frame) -> String,
        decode: (Data) throws -> Frame, decodeJSON: (Data) throws -> Frame
    ) throws {
        let folder = corpus.appendingPathComponent(directory, isDirectory: true)
        let encoder = CBOREncoder(wireDialect: HydrangeadControlAPI.wireDialect)
        if updating {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for frame in frames {
                try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect).write(
                    to: folder.appendingPathComponent("\(tag(frame)).json"), options: .atomic)
                try Data((try encoder.encode(frame).hex + "\n").utf8).write(
                    to: folder.appendingPathComponent("\(tag(frame)).cbor.hex"), options: .atomic)
            }
        }
        let expectedNames = Set(frames.flatMap { ["\(tag($0)).json", "\(tag($0)).cbor.hex"] })
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == expectedNames)
        for frame in frames {
            let name = tag(frame)
            let json = try Data(contentsOf: folder.appendingPathComponent("\(name).json"))
            let hex = try String(
                contentsOf: folder.appendingPathComponent("\(name).cbor.hex"), encoding: .utf8
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let cbor = try encoder.encode(frame)
            #expect(cbor.hex == hex, "CBOR drift for \(directory)/\(name)")
            #expect(
                try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect) == json,
                "JSON drift for \(directory)/\(name)")
            #expect(try decode(Data(hex: hex)) == frame, "CBOR decode of \(directory)/\(name)")
            #expect(try decodeJSON(json) == frame, "JSON decode of \(directory)/\(name)")
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
