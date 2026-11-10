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

    // MARK: Node tenancy T1

    @Test("the T1 optionals round-trip in both encodings and are omitted when absent")
    func clientOptionals() throws {
        let session = SessionID(rawValue: "S-1")
        let frames: [ControlRequestFrame] = [
            .init(id: 0, request: .hello(ControlHello(client: "com.example.agent", clientVersion: "1.4.2"))),
            .init(id: 1, request: .sessionsQuery(ControlListQuery(scope: .all))),
            .init(id: 2, request: .approvalsQuery(ControlListQuery(scope: .own))),
            .init(id: 3, request: .sessionsQuery(ControlListQuery())),
            .init(
                id: 4,
                request: .sessionEvents(
                    ControlSessionEventsRequest(sessionID: session, waitSeconds: 5, scope: .all))),
        ]
        for frame in frames {
            #expect(try ControlCodec.decodeRequest(ControlCodec.encode(frame)) == frame)
            let json = try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect)
            #expect(try ProtocolJSON.decode(ControlRequestFrame.self, from: json) == frame)
        }
        // The scoped list rides the v1 tag with a body; the bodiless form stays the v1 bytes.
        #expect(ControlRequest.sessionsQuery(ControlListQuery(scope: .all)).tag == "sessions")
        #expect(ControlRequest.approvalsQuery(ControlListQuery()).tag == "approvals")
        let bare = try ProtocolJSON.encode(
            ControlRequestFrame(id: 15, request: .sessions), wireDialect: HydrangeadControlAPI.wireDialect)
        #expect(String(decoding: bare, as: UTF8.self) == #"{"id":15,"t":"sessions"}"#)
        let scoped = try ProtocolJSON.encode(
            ControlRequestFrame(id: 15, request: .sessionsQuery(ControlListQuery(scope: .all))),
            wireDialect: HydrangeadControlAPI.wireDialect)
        #expect(String(decoding: scoped, as: UTF8.self) == #"{"body":{"scope":"all"},"id":15,"t":"sessions"}"#)
        // Absent optionals leave the pre-T1 bytes alone.
        let hello = try ProtocolJSON.encode(
            ControlRequestFrame(id: 0, request: .hello(ControlHello(client: "x"))),
            wireDialect: HydrangeadControlAPI.wireDialect)
        #expect(!String(decoding: hello, as: UTF8.self).contains("clientVersion"))
    }

    @Test("an older daemon's welcome (no client) and a newer client state or right decode")
    func clientEvolution() throws {
        let old = #"{"t":"welcome","id":0,"body":{"api":"hydrangead-control","version":1,"daemon":"d","hostID":"h","hostName":"n","verbs":["ping"],"peer":{"uid":1,"gid":1,"grant":"sameUser"}}}"#
        guard case .welcome(let welcome) = try ProtocolJSON.decode(ControlReplyFrame.self, from: Data(old.utf8)).reply
        else {
            Issue.record("expected welcome")
            return
        }
        #expect(welcome.client == nil)
        let newer = #"{"t":"clients","id":1,"body":{"clients":[{"clientID":"c-1","name":"a.b","state":"quarantined","rights":["mesh.teleport"],"uid":1,"gid":1,"firstSeenAt":0,"lastSeenAt":0}]}}"#
        guard case .clients(let list) = try ProtocolJSON.decode(ControlReplyFrame.self, from: Data(newer.utf8)).reply
        else {
            Issue.record("expected clients")
            return
        }
        #expect(list.clients.first?.state.rawValue == "quarantined")
        #expect(list.clients.first?.rights == [ControlClientRight(rawValue: "mesh.teleport")])
        #expect(ControlErrorCode.clientNotApproved.rawValue == "clientNotApproved")
        #expect(ControlErrorCode.busy.rawValue == "busy")
    }

    @Test("declared client names: reverse-DNS names stand, anything else maps to legacy.<sanitized>")
    func clientNames() {
        #expect(ControlClientName.isConforming("com.example.agent"))
        #expect(ControlClientName.isConforming("tests"))
        #expect(!ControlClientName.isConforming(""))
        #expect(!ControlClientName.isConforming("hydrangead control"))
        #expect(!ControlClientName.isConforming("com.example/agent"))
        #expect(!ControlClientName.isConforming(String(repeating: "a", count: 129)))
        let named = ControlClientName.resolve("com.example.agent")
        #expect(named.name == "com.example.agent" && !named.legacy)
        let spaced = ControlClientName.resolve("hydrangead control")
        #expect(spaced.name == "legacy.hydrangead-control" && spaced.legacy)
        #expect(ControlClientName.resolve("").name == "legacy.unnamed")
        #expect(ControlClientName.resolve("é").name == "legacy.--")
        let long = ControlClientName.resolve(String(repeating: "x", count: 300) + " ")
        #expect(long.legacy && long.name.utf8.count == ControlClientName.maxLength)
        #expect(ControlClientName.isConforming(long.name))
    }

    private struct BadFrame: Encodable {
        let t: String
        let id: UInt64
        let body: [String: Int]
    }
}
