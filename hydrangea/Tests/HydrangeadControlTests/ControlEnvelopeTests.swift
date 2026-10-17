import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

@Suite struct ControlEnvelopeTests {
    @Test("an unknown request tag decodes as unknown, keeping its id")
    func unknownRequest() throws {
        let frame = ControlRequestFrame(id: 41, request: .unknown("subscribe"))
        let decoded = try ControlCodec.decodeRequest(ControlCodec.encode(frame))
        #expect(decoded == frame)
    }

    @Test("an unknown reply tag and unknown open strings decode from a newer daemon")
    func newerDaemon() throws {
        let json = #"{"t":"sessions","id":3,"body":{"sessions":[{"sessionID":"S","backend":"codex","state":"migrating","startedAt":0,"extra":true}]}}"#
        let frame = try ProtocolJSON.decode(ControlReplyFrame.self, from: Data(json.utf8))
        guard case .sessions(let sessions) = frame.reply else {
            Issue.record("expected sessions")
            return
        }
        #expect(sessions.sessions.first?.state.rawValue == "migrating")
        let event = try ProtocolJSON.decode(
            ControlReplyFrame.self, from: Data(#"{"t":"event","id":0,"body":{"x":1}}"#.utf8))
        #expect(event.reply == .unknown("event"))
    }

    @Test("a malformed body still yields the request id")
    func peekID() throws {
        let payload = try CBOREncoder().encode(BadFrame(t: "leaseOpen", id: 77, body: ["sessionID": 5]))
        #expect(throws: (any Error).self) { _ = try ControlCodec.decodeRequest(payload) }
        #expect(ControlCodec.peekID(payload) == 77)
    }

    @Test("frames reassemble across arbitrary chunking")
    func framing() throws {
        let frames = [
            ControlRequestFrame(id: 1, request: .ping),
            ControlRequestFrame(id: 2, request: .pairingJoin(ControlPairingJoin(code: String(repeating: "x", count: 5000)))),
        ]
        var stream = Data()
        for frame in frames { stream += ControlCodec.framed(try ControlCodec.encode(frame)) }
        let accumulator = ControlCodec.accumulator()
        var decoded: [ControlRequestFrame] = []
        var offset = 0
        while offset < stream.count {
            let end = min(offset + 7, stream.count)
            for payload in try accumulator.push(stream.subdata(in: offset..<end)) {
                decoded.append(try ControlCodec.decodeRequest(payload))
            }
            offset = end
        }
        #expect(decoded == frames)
    }

    @Test("an oversized length prefix is refused")
    func oversize() {
        let accumulator = ControlCodec.accumulator()
        var header = UInt32(HydrangeadControlAPI.maxFrameSize + 1).bigEndian
        let bytes = withUnsafeBytes(of: &header) { Data($0) }
        #expect(throws: (any Error).self) { _ = try accumulator.push(bytes) }
    }

    @Test("notInstalled names the backend and the session")
    func notInstalled() {
        let error = ControlError.notInstalled(.grok, session: SessionID(rawValue: "S-9"))
        #expect(error.code == .notInstalled)
        #expect(error.backend == .grok)
        #expect(error.sessionID == SessionID(rawValue: "S-9"))
        #expect(error.message == "grok is not installed on this host")
    }

    private struct BadFrame: Encodable {
        let t: String
        let id: UInt64
        let body: [String: Int]
    }
}
