import Foundation
import Testing

@testable import HydrangeaProtocol

/// The JSON view of the wire message set (docs/WINDOWS_PORT.md §6, work item 10).
///
/// `ProtocolJSON` has no per-case mapping to test — it rides `ClientMsg`/`HostMsg`'s existing
/// `Codable` conformance, the same one the CBOR wire codec drives, so per-message correctness is
/// true by construction and already covered by `WireMessageTests`. What these tests pin is the
/// short list of things that *are* choices: the coder strategies the C# DTOs
/// (`windows/NucleicProtocol.Interop`) will be written against, and the `"t"` discriminator they
/// switch on. Changing any of them should break here, loudly, rather than in a renderer.
@Suite struct ProtocolJSONTests {
    private let sid = SessionID(rawValue: "s1")

    // MARK: - Round trips

    // MARK: - The tag surface

    /// `tag(of:)` is a hand-written exhaustive switch; this is what keeps it honest against the
    /// `"t"` the encoder actually emits. A typo in one of the ~115 labels shows up here.
    @Test func tagMatchesTheEncodedDiscriminator() throws {
        func check(_ msg: ClientMsg) throws {
            #expect(try discriminator(of: ProtocolJSON.encode(msg)) == ProtocolJSON.tag(of: msg))
        }
        func check(_ msg: HostMsg) throws {
            #expect(try discriminator(of: ProtocolJSON.encode(msg)) == ProtocolJSON.tag(of: msg))
        }
        try check(ClientMsg.ping)
        try check(ClientMsg.listSessions)
        try check(ClientMsg.unsubscribe(sid))
        try check(ClientMsg.setFavorite(sid, true))
        try check(ClientMsg.markSessionDone(sid))
        try check(ClientMsg.hello(Hello(deviceID: "d", deviceLabel: "PC")))
        try check(HostMsg.pong)
        try check(HostMsg.directGo)
        try check(HostMsg.transferReady("t1"))
        try check(HostMsg.error(WireError(code: .backpressure, message: "x")))
    }

    private func discriminator(of json: Data) throws -> String? {
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        return object?["t"] as? String
    }

    // MARK: - Pinned coder decisions

    /// CBOR and JSON are two views of one value: whatever survives one survives the other. This
    /// is the property the golden fixtures generalize across every message kind.
    @Test func jsonAndCBORAgreeOnTheValue() throws {
        let msg = HostMsg.sessionUpdated(
            SessionSummary(
                sessionID: sid, projectID: "p1", projectName: "ProjA",
                backend: .claudeCode, status: .awaitingApproval, disposition: .completed,
                title: "auth-refactor", branch: "nucleic/auth", lastSeq: 120,
                diffStat: DiffStat(filesChanged: 3, added: 312, removed: 40),
                pendingApprovalCount: 1, favorite: true, archived: false,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)))
        let viaJSON = try ProtocolJSON.decode(HostMsg.self, from: ProtocolJSON.encode(msg))
        let viaCBOR = try CBORDecoder().decode(HostMsg.self, from: CBOREncoder().encode(msg))
        #expect(viaJSON == msg)
        #expect(viaCBOR == msg)
        #expect(viaJSON == viaCBOR)
    }
}
