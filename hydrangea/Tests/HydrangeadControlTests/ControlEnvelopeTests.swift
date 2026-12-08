import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

@Suite struct ControlEnvelopeTests {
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

    // MARK: Node tenancy T4: the mesh view

    private static func json<T: Encodable>(_ value: T) throws -> String {
        String(
            decoding: try ProtocolJSON.encode(value, wireDialect: HydrangeadControlAPI.wireDialect),
            as: UTF8.self)
    }

    @Test("every mesh view body round-trips in both encodings, with and without its optionals")
    func meshBodies() throws {
        let session = SessionID(rawValue: "S-1")
        let at = Date(timeIntervalSinceReferenceDate: 813_000_000)
        let cursor = ControlMeshCursor(epoch: 1, generation: 2, sequence: 3)
        let diff = WireSessionDiff(
            sessionID: session, stat: DiffStat(filesChanged: 0, added: 0, removed: 0), files: [],
            patch: "")
        let presence = RunnerPresence(
            hostName: "n", kind: .mac, canRunAgents: true, acceptsMeshDispatch: false,
            activeSessionCount: 0, backends: [], projects: [], updatedAt: at)
        let requests: [ControlRequestFrame] = [
            .init(id: 1, request: .meshPeersQuery(ControlMeshQuery())),
            .init(
                id: 2,
                request: .meshSessionsQuery(
                    ControlMeshQuery(
                        hosts: ["h"], project: "p", after: cursor, waitSeconds: 1.5, limit: 2,
                        maxBytes: 3, page: "t"))),
            .init(id: 3, request: .meshTranscript(ControlMeshTranscriptRequest(host: "h", sessionID: session))),
            .init(
                id: 4,
                request: .meshTranscript(
                    ControlMeshTranscriptRequest(
                        host: "h", sessionID: session, after: 0, limit: 1, maxBytes: 2, waitSeconds: 3))),
            .init(id: 5, request: .meshPresenceQuery(ControlMeshQuery(hosts: []))),
            .init(id: 6, request: .meshDiff(ControlMeshDiffRequest(host: "h", sessionID: session))),
            .init(id: 7, request: .meshDiff(ControlMeshDiffRequest(host: "h", sessionID: session, maxBytes: 9))),
        ]
        let replies: [ControlReplyFrame] = [
            .init(id: 1, reply: .meshPeers(ControlMeshPeers(cursor: cursor, hosts: []))),
            .init(
                id: 2,
                reply: .meshPeers(
                    ControlMeshPeers(
                        cursor: cursor,
                        hosts: [
                            ControlMeshHost(
                                deviceID: "h", label: "l", kind: .headless, connected: false,
                                sessionListReceived: false, servesTranscripts: false),
                            ControlMeshHost(
                                deviceID: "g", label: "m", kind: .mac, connected: true, transport: "relay",
                                grantedScope: .view, dialFailure: "timed out", sessionListReceived: true,
                                servesTranscripts: true),
                        ],
                        truncated: true))),
            .init(id: 3, reply: .meshSessions(ControlMeshSessions(cursor: cursor, hosts: []))),
            .init(
                id: 4,
                reply: .meshSessions(
                    ControlMeshSessions(
                        cursor: cursor,
                        hosts: [ControlMeshHostSessions(deviceID: "h", projects: [], sessions: [])],
                        nextPage: "t", truncated: true))),
            .init(
                id: 5,
                reply: .meshTranscript(ControlMeshTranscript(host: "h", sessionID: session, events: [], next: 0))),
            .init(
                id: 6,
                reply: .meshTranscript(
                    ControlMeshTranscript(
                        host: "h", sessionID: session, events: [], next: 4, missed: true,
                        ended: "reverted"))),
            .init(
                id: 7,
                reply: .meshPresence(
                    ControlMeshPresence(
                        cards: [ControlMeshPresenceCard(hostID: "h", presence: presence)]))),
            .init(id: 8, reply: .meshPresence(ControlMeshPresence(cards: [], truncated: true))),
            .init(id: 9, reply: .meshDiff(ControlMeshDiff(host: "h", diff: diff))),
        ]
        for frame in requests {
            #expect(try ControlCodec.decodeRequest(ControlCodec.encode(frame)) == frame)
            let json = try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect)
            #expect(try ProtocolJSON.decode(ControlRequestFrame.self, from: json) == frame)
        }
        for frame in replies {
            #expect(try ControlCodec.decodeReply(ControlCodec.encode(frame)) == frame)
            let json = try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect)
            #expect(try ProtocolJSON.decode(ControlReplyFrame.self, from: json) == frame)
        }
        // Every optional is omitted when nil.
        let bareQuery = try Self.json(ControlMeshQuery())
        #expect(bareQuery == "{}")
        let quiet = try Self.json(ControlMeshPeers(cursor: cursor, hosts: []))
        #expect(!quiet.contains("truncated"))
        let transcript = try Self.json(
            ControlMeshTranscript(host: "h", sessionID: session, events: [], next: 0))
        #expect(!transcript.contains("missed") && !transcript.contains("ended"))
        let host = try Self.json(
            ControlMeshHost(
                deviceID: "h", label: "l", kind: .mac, connected: true, sessionListReceived: true,
                servesTranscripts: true))
        #expect(
            !host.contains("transport") && !host.contains("grantedScope") && !host.contains("dialFailure"))
        let sessions = try Self.json(ControlMeshSessions(cursor: cursor, hosts: []))
        #expect(!sessions.contains("nextPage") && !sessions.contains("truncated"))
    }

}
