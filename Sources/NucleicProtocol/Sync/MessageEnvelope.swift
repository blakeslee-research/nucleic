import Foundation

/// Client → Host messages (SYNC_PROTOCOL §5.1). The phone subscribes and acts; structural
/// git actions (`startSession`/`merge`/`discard`) stay reserved for `scope=control`, later.
public enum ClientMsg: Sendable, Equatable {
    case hello(Hello)
    case listSessions
    case subscribe(Subscribe)
    case unsubscribe(SessionID)
    case approvalRespond(ApprovalID, Decision)
    case sendInput(SessionID, AgentInput)     // scope ≥ approve
    case interrupt(SessionID)                 // scope ≥ control
    case ping
}

/// Host → Client messages (SYNC_PROTOCOL §5.2). Forward-compatible: unknown tags decode to
/// `.unknown` rather than throwing, so a newer host can add cases without breaking older
/// clients (SYNC §9).
public enum HostMsg: Sendable, Equatable {
    case welcome(Welcome)
    case sessionList([SessionSummary])
    case snapshot(SessionSnapshot)
    case events(EventBatch)
    case approvalRequested(ApprovalRequest)
    case approvalResolved(ApprovalResolved)
    case sessionUpdated(SessionSummary)
    case error(WireError)
    case pong
    /// An unrecognized future message tag (forward-compat); the client ignores it.
    case unknown(String)
}

// MARK: - Codable (tagged: {"t": <tag>, ...payload})

private enum EnvelopeKey: String, CodingKey { case t, sessionID, approvalID, decision, input, tag }

extension ClientMsg: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EnvelopeKey.self)
        switch try c.decode(String.self, forKey: .t) {
        case "hello": self = .hello(try Hello(from: decoder))
        case "listSessions": self = .listSessions
        case "subscribe": self = .subscribe(try Subscribe(from: decoder))
        case "unsubscribe": self = .unsubscribe(try c.decode(SessionID.self, forKey: .sessionID))
        case "approvalRespond":
            self = .approvalRespond(
                try c.decode(ApprovalID.self, forKey: .approvalID),
                try c.decode(Decision.self, forKey: .decision))
        case "sendInput":
            self = .sendInput(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(AgentInput.self, forKey: .input))
        case "interrupt": self = .interrupt(try c.decode(SessionID.self, forKey: .sessionID))
        case "ping": self = .ping
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .t, in: c, debugDescription: "Unknown ClientMsg \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EnvelopeKey.self)
        switch self {
        case .hello(let h):
            try c.encode("hello", forKey: .t); try h.encode(to: encoder)
        case .listSessions:
            try c.encode("listSessions", forKey: .t)
        case .subscribe(let s):
            try c.encode("subscribe", forKey: .t); try s.encode(to: encoder)
        case .unsubscribe(let id):
            try c.encode("unsubscribe", forKey: .t); try c.encode(id, forKey: .sessionID)
        case .approvalRespond(let id, let decision):
            try c.encode("approvalRespond", forKey: .t)
            try c.encode(id, forKey: .approvalID)
            try c.encode(decision, forKey: .decision)
        case .sendInput(let id, let input):
            try c.encode("sendInput", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(input, forKey: .input)
        case .interrupt(let id):
            try c.encode("interrupt", forKey: .t); try c.encode(id, forKey: .sessionID)
        case .ping:
            try c.encode("ping", forKey: .t)
        }
    }
}

extension HostMsg: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EnvelopeKey.self)
        let tag = try c.decode(String.self, forKey: .t)
        switch tag {
        case "welcome": self = .welcome(try Welcome(from: decoder))
        case "sessionList": self = .sessionList(try c.decode([SessionSummary].self, forKey: .input))
        case "snapshot": self = .snapshot(try SessionSnapshot(from: decoder))
        case "events": self = .events(try EventBatch(from: decoder))
        case "approvalRequested": self = .approvalRequested(try ApprovalRequest(from: decoder))
        case "approvalResolved": self = .approvalResolved(try ApprovalResolved(from: decoder))
        case "sessionUpdated": self = .sessionUpdated(try SessionSummary(from: decoder))
        case "error": self = .error(try WireError(from: decoder))
        case "pong": self = .pong
        default: self = .unknown(tag)  // forward-compatible
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EnvelopeKey.self)
        switch self {
        case .welcome(let w):
            try c.encode("welcome", forKey: .t); try w.encode(to: encoder)
        case .sessionList(let list):
            try c.encode("sessionList", forKey: .t); try c.encode(list, forKey: .input)
        case .snapshot(let s):
            try c.encode("snapshot", forKey: .t); try s.encode(to: encoder)
        case .events(let b):
            try c.encode("events", forKey: .t); try b.encode(to: encoder)
        case .approvalRequested(let r):
            try c.encode("approvalRequested", forKey: .t); try r.encode(to: encoder)
        case .approvalResolved(let r):
            try c.encode("approvalResolved", forKey: .t); try r.encode(to: encoder)
        case .sessionUpdated(let s):
            try c.encode("sessionUpdated", forKey: .t); try s.encode(to: encoder)
        case .error(let e):
            try c.encode("error", forKey: .t); try e.encode(to: encoder)
        case .pong:
            try c.encode("pong", forKey: .t)
        case .unknown(let tag):
            try c.encode(tag, forKey: .t)
        }
    }
}
