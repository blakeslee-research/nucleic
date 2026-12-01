import Foundation
import HydrangeaProtocol

/// A client-to-daemon frame: `{"t": tag, "id": n, "body": {...}}`, `body` omitted for verbs that
/// carry none. `id` correlates the reply; a client numbers its requests (`hello` may use 0) and the
/// daemon answers requests concurrently, so replies can arrive out of order.
public struct ControlRequestFrame: Sendable, Equatable {
    public var id: UInt64
    public var request: ControlRequest

    public init(id: UInt64, request: ControlRequest) {
        self.id = id
        self.request = request
    }
}

/// A daemon-to-client frame: the same shape, `id` echoing the request's (0 for the unsolicited
/// `unauthorized` error sent before closing).
public struct ControlReplyFrame: Sendable, Equatable {
    public var id: UInt64
    public var reply: ControlReply

    public init(id: UInt64, reply: ControlReply) {
        self.id = id
        self.reply = reply
    }
}

/// Every request of version 1. The tag strings are the protocol; `ControlRequest.tags` lists them
/// in the order `welcome.verbs` reports.
public enum ControlRequest: Sendable, Equatable {
    case hello(ControlHello)
    case ping
    case status
    case check
    case leaseOpen(ControlLeaseOpen)
    case leaseRelease(ControlLeaseRelease)
    case approvals
    case approvalResolve(ControlApprovalResolve)
    case pairingOpen
    case pairingClose(ControlPairingClose)
    case pairingRequests
    case pairingRespond(ControlPairingRespond)
    case pairingJoin(ControlPairingJoin)
    case pairedDevices
    case pairedDeviceRevoke(ControlDeviceRevoke)
    case sessions
    case sessionStart(ControlSessionStart)
    case sessionInput(ControlSessionInput)
    case sessionStop(ControlSessionStop)
    /// Read a running session's events on from a cursor, optionally waiting for one (added to v1 by
    /// D1 slice 4b; a daemon lists it in `welcome.verbs`).
    case sessionEvents(ControlSessionEventsRequest)
    /// `sessions` with a body (node tenancy T1): the list's scope. The bodiless `.sessions` is the
    /// v1 form and stays its own case, so its bytes and every caller are unchanged.
    case sessionsQuery(ControlListQuery)
    /// `approvals` with a body (T1), as ``sessionsQuery(_:)``.
    case approvalsQuery(ControlListQuery)
    /// The client registry (T1): every client with its state and last connection. An approved
    /// client of the daemon's own uid holding `operator` only.
    case clients
    case clientApprove(ControlClientApprove)
    case clientRevoke(ControlClientRevoke)
    /// The mesh view (node tenancy T4; client right `mesh.view`): the hosts this daemon's node
    /// dials, as the node sees them. The bodiless form is the whole view; the body form narrows
    /// and bounds it (`meshPeers` with and without a body share one tag, as `sessions` does).
    case meshPeers
    case meshPeersQuery(ControlMeshQuery)
    /// Every dialed host's projects and sessions, paged, optionally parked until the view changes.
    case meshSessions
    case meshSessionsQuery(ControlMeshQuery)
    /// A page of one remote session's transcript, optionally parked for new events.
    case meshTranscript(ControlMeshTranscriptRequest)
    /// The runner cards the mesh publishes, by host.
    case meshPresence
    case meshPresenceQuery(ControlMeshQuery)
    /// One remote session's diff, cut at `maxBytes`.
    case meshDiff(ControlMeshDiffRequest)
    /// A tag this build does not know (a newer client); the daemon answers `unknownVerb`.
    case unknown(String)

    /// Every known request tag, `hello` first.
    public static let tags: [String] = [
        "hello", "ping", "status", "check", "leaseOpen", "leaseRelease", "approvals",
        "approvalResolve", "pairingOpen", "pairingClose", "pairingRequests", "pairingRespond",
        "pairingJoin", "pairedDevices", "pairedDeviceRevoke", "sessions", "sessionStart",
        "sessionInput", "sessionStop",
        "sessionEvents",
        "clients", "clientApprove", "clientRevoke",
        "meshPeers", "meshSessions", "meshTranscript", "meshPresence", "meshDiff",
    ]

    public var tag: String {
        switch self {
        case .hello: return "hello"
        case .ping: return "ping"
        case .status: return "status"
        case .check: return "check"
        case .leaseOpen: return "leaseOpen"
        case .leaseRelease: return "leaseRelease"
        case .approvals: return "approvals"
        case .approvalResolve: return "approvalResolve"
        case .pairingOpen: return "pairingOpen"
        case .pairingClose: return "pairingClose"
        case .pairingRequests: return "pairingRequests"
        case .pairingRespond: return "pairingRespond"
        case .pairingJoin: return "pairingJoin"
        case .pairedDevices: return "pairedDevices"
        case .pairedDeviceRevoke: return "pairedDeviceRevoke"
        case .sessions: return "sessions"
        case .sessionStart: return "sessionStart"
        case .sessionInput: return "sessionInput"
        case .sessionStop: return "sessionStop"
        case .sessionEvents: return "sessionEvents"
        case .sessionsQuery: return "sessions"
        case .approvalsQuery: return "approvals"
        case .clients: return "clients"
        case .clientApprove: return "clientApprove"
        case .clientRevoke: return "clientRevoke"
        case .meshPeers, .meshPeersQuery: return "meshPeers"
        case .meshSessions, .meshSessionsQuery: return "meshSessions"
        case .meshTranscript: return "meshTranscript"
        case .meshPresence, .meshPresenceQuery: return "meshPresence"
        case .meshDiff: return "meshDiff"
        case .unknown(let tag): return tag
        }
    }
}

/// Every reply of version 1.
public enum ControlReply: Sendable, Equatable {
    case welcome(ControlWelcome)
    case pong
    case status(ControlStatus)
    case check(ControlCheckReport)
    case lease(ControlLease)
    case leaseReleased(ControlLeaseReleased)
    case approvals(ControlApprovals)
    case approvalResolved(ControlApprovalResolved)
    case pairingWindow(ControlPairingWindow)
    /// A verb that answers nothing beyond success (`pairingClose`).
    case done
    case pairingRequests(ControlPairingRequests)
    case pairingResponded(ControlPairingResponded)
    case pairingJoined(ControlPairingJoined)
    case pairedDevices(ControlPairedDevices)
    case pairedDeviceRevoked(ControlDeviceRevoked)
    case sessions(ControlSessions)
    case sessionStarted(ControlSessionStarted)
    /// The session took the input.
    case inputAccepted
    case sessionStopped(ControlSessionStopped)
    /// The events of a running session past a cursor (the answer to the `sessionEvents` request).
    case sessionEvents(ControlSessionEvents)
    /// The client registry (the answer to `clients`, T1).
    case clients(ControlClients)
    case clientApproved(ControlClientApproved)
    case clientRevoked(ControlClientRevoked)
    /// The answers to the mesh view requests (node tenancy T4).
    case meshPeers(ControlMeshPeers)
    case meshSessions(ControlMeshSessions)
    case meshTranscript(ControlMeshTranscript)
    case meshPresence(ControlMeshPresence)
    case meshDiff(ControlMeshDiff)
    case error(ControlError)
    /// A tag this build does not know (a newer daemon).
    case unknown(String)

    public static let tags: [String] = [
        "welcome", "pong", "status", "check", "lease", "leaseReleased", "approvals",
        "approvalResolved", "pairingWindow", "done", "pairingRequests", "pairingResponded",
        "pairingJoined", "pairedDevices", "pairedDeviceRevoked", "sessions", "sessionStarted",
        "inputAccepted", "sessionStopped", "error",
        "sessionEvents",
        "clients", "clientApproved", "clientRevoked",
        "meshPeers", "meshSessions", "meshTranscript", "meshPresence", "meshDiff",
    ]

    public var tag: String {
        switch self {
        case .welcome: return "welcome"
        case .pong: return "pong"
        case .status: return "status"
        case .check: return "check"
        case .lease: return "lease"
        case .leaseReleased: return "leaseReleased"
        case .approvals: return "approvals"
        case .approvalResolved: return "approvalResolved"
        case .pairingWindow: return "pairingWindow"
        case .done: return "done"
        case .pairingRequests: return "pairingRequests"
        case .pairingResponded: return "pairingResponded"
        case .pairingJoined: return "pairingJoined"
        case .pairedDevices: return "pairedDevices"
        case .pairedDeviceRevoked: return "pairedDeviceRevoked"
        case .sessions: return "sessions"
        case .sessionStarted: return "sessionStarted"
        case .inputAccepted: return "inputAccepted"
        case .sessionStopped: return "sessionStopped"
        case .sessionEvents: return "sessionEvents"
        case .clients: return "clients"
        case .clientApproved: return "clientApproved"
        case .clientRevoked: return "clientRevoked"
        case .meshPeers: return "meshPeers"
        case .meshSessions: return "meshSessions"
        case .meshTranscript: return "meshTranscript"
        case .meshPresence: return "meshPresence"
        case .meshDiff: return "meshDiff"
        case .error: return "error"
        case .unknown(let tag): return tag
        }
    }
}

// MARK: - Codable

private enum FrameKey: String, CodingKey {
    case t, id, body
}

extension ControlRequestFrame: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: FrameKey.self)
        id = try c.decodeIfPresent(UInt64.self, forKey: .id) ?? 0
        let tag = try c.decode(String.self, forKey: .t)
        func body<T: Decodable>(_ type: T.Type) throws -> T {
            try c.decode(T.self, forKey: .body)
        }
        switch tag {
        case "hello": request = .hello(try body(ControlHello.self))
        case "ping": request = .ping
        case "status": request = .status
        case "check": request = .check
        case "leaseOpen": request = .leaseOpen(try body(ControlLeaseOpen.self))
        case "leaseRelease": request = .leaseRelease(try body(ControlLeaseRelease.self))
        case "approvals":
            request = c.contains(.body) ? .approvalsQuery(try body(ControlListQuery.self)) : .approvals
        case "approvalResolve": request = .approvalResolve(try body(ControlApprovalResolve.self))
        case "pairingOpen": request = .pairingOpen
        case "pairingClose": request = .pairingClose(try body(ControlPairingClose.self))
        case "pairingRequests": request = .pairingRequests
        case "pairingRespond": request = .pairingRespond(try body(ControlPairingRespond.self))
        case "pairingJoin": request = .pairingJoin(try body(ControlPairingJoin.self))
        case "pairedDevices": request = .pairedDevices
        case "pairedDeviceRevoke": request = .pairedDeviceRevoke(try body(ControlDeviceRevoke.self))
        case "sessions":
            request = c.contains(.body) ? .sessionsQuery(try body(ControlListQuery.self)) : .sessions
        case "sessionStart": request = .sessionStart(try body(ControlSessionStart.self))
        case "sessionInput": request = .sessionInput(try body(ControlSessionInput.self))
        case "sessionStop": request = .sessionStop(try body(ControlSessionStop.self))
        case "sessionEvents": request = .sessionEvents(try body(ControlSessionEventsRequest.self))
        case "clients": request = .clients
        case "clientApprove": request = .clientApprove(try body(ControlClientApprove.self))
        case "clientRevoke": request = .clientRevoke(try body(ControlClientRevoke.self))
        case "meshPeers":
            request = c.contains(.body) ? .meshPeersQuery(try body(ControlMeshQuery.self)) : .meshPeers
        case "meshSessions":
            request =
                c.contains(.body) ? .meshSessionsQuery(try body(ControlMeshQuery.self)) : .meshSessions
        case "meshTranscript": request = .meshTranscript(try body(ControlMeshTranscriptRequest.self))
        case "meshPresence":
            request =
                c.contains(.body) ? .meshPresenceQuery(try body(ControlMeshQuery.self)) : .meshPresence
        case "meshDiff": request = .meshDiff(try body(ControlMeshDiffRequest.self))
        default: request = .unknown(tag)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: FrameKey.self)
        try c.encode(request.tag, forKey: .t)
        try c.encode(id, forKey: .id)
        switch request {
        case .hello(let body): try c.encode(body, forKey: .body)
        case .leaseOpen(let body): try c.encode(body, forKey: .body)
        case .leaseRelease(let body): try c.encode(body, forKey: .body)
        case .approvalResolve(let body): try c.encode(body, forKey: .body)
        case .pairingClose(let body): try c.encode(body, forKey: .body)
        case .pairingRespond(let body): try c.encode(body, forKey: .body)
        case .pairingJoin(let body): try c.encode(body, forKey: .body)
        case .pairedDeviceRevoke(let body): try c.encode(body, forKey: .body)
        case .sessionStart(let body): try c.encode(body, forKey: .body)
        case .sessionInput(let body): try c.encode(body, forKey: .body)
        case .sessionStop(let body): try c.encode(body, forKey: .body)
        case .sessionEvents(let body): try c.encode(body, forKey: .body)
        case .sessionsQuery(let body): try c.encode(body, forKey: .body)
        case .approvalsQuery(let body): try c.encode(body, forKey: .body)
        case .clientApprove(let body): try c.encode(body, forKey: .body)
        case .clientRevoke(let body): try c.encode(body, forKey: .body)
        case .meshPeersQuery(let body): try c.encode(body, forKey: .body)
        case .meshSessionsQuery(let body): try c.encode(body, forKey: .body)
        case .meshTranscript(let body): try c.encode(body, forKey: .body)
        case .meshPresenceQuery(let body): try c.encode(body, forKey: .body)
        case .meshDiff(let body): try c.encode(body, forKey: .body)
        case .ping, .status, .check, .approvals, .pairingOpen, .pairingRequests, .pairedDevices,
            .sessions, .clients, .meshPeers, .meshSessions, .meshPresence, .unknown:
            break
        }
    }
}

extension ControlReplyFrame: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: FrameKey.self)
        id = try c.decodeIfPresent(UInt64.self, forKey: .id) ?? 0
        let tag = try c.decode(String.self, forKey: .t)
        func body<T: Decodable>(_ type: T.Type) throws -> T {
            try c.decode(T.self, forKey: .body)
        }
        switch tag {
        case "welcome": reply = .welcome(try body(ControlWelcome.self))
        case "pong": reply = .pong
        case "status": reply = .status(try body(ControlStatus.self))
        case "check": reply = .check(try body(ControlCheckReport.self))
        case "lease": reply = .lease(try body(ControlLease.self))
        case "leaseReleased": reply = .leaseReleased(try body(ControlLeaseReleased.self))
        case "approvals": reply = .approvals(try body(ControlApprovals.self))
        case "approvalResolved": reply = .approvalResolved(try body(ControlApprovalResolved.self))
        case "pairingWindow": reply = .pairingWindow(try body(ControlPairingWindow.self))
        case "done": reply = .done
        case "pairingRequests": reply = .pairingRequests(try body(ControlPairingRequests.self))
        case "pairingResponded": reply = .pairingResponded(try body(ControlPairingResponded.self))
        case "pairingJoined": reply = .pairingJoined(try body(ControlPairingJoined.self))
        case "pairedDevices": reply = .pairedDevices(try body(ControlPairedDevices.self))
        case "pairedDeviceRevoked": reply = .pairedDeviceRevoked(try body(ControlDeviceRevoked.self))
        case "sessions": reply = .sessions(try body(ControlSessions.self))
        case "sessionStarted": reply = .sessionStarted(try body(ControlSessionStarted.self))
        case "inputAccepted": reply = .inputAccepted
        case "sessionStopped": reply = .sessionStopped(try body(ControlSessionStopped.self))
        case "sessionEvents": reply = .sessionEvents(try body(ControlSessionEvents.self))
        case "clients": reply = .clients(try body(ControlClients.self))
        case "clientApproved": reply = .clientApproved(try body(ControlClientApproved.self))
        case "clientRevoked": reply = .clientRevoked(try body(ControlClientRevoked.self))
        case "meshPeers": reply = .meshPeers(try body(ControlMeshPeers.self))
        case "meshSessions": reply = .meshSessions(try body(ControlMeshSessions.self))
        case "meshTranscript": reply = .meshTranscript(try body(ControlMeshTranscript.self))
        case "meshPresence": reply = .meshPresence(try body(ControlMeshPresence.self))
        case "meshDiff": reply = .meshDiff(try body(ControlMeshDiff.self))
        case "error": reply = .error(try body(ControlError.self))
        default: reply = .unknown(tag)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: FrameKey.self)
        try c.encode(reply.tag, forKey: .t)
        try c.encode(id, forKey: .id)
        switch reply {
        case .welcome(let body): try c.encode(body, forKey: .body)
        case .status(let body): try c.encode(body, forKey: .body)
        case .check(let body): try c.encode(body, forKey: .body)
        case .lease(let body): try c.encode(body, forKey: .body)
        case .leaseReleased(let body): try c.encode(body, forKey: .body)
        case .approvals(let body): try c.encode(body, forKey: .body)
        case .approvalResolved(let body): try c.encode(body, forKey: .body)
        case .pairingWindow(let body): try c.encode(body, forKey: .body)
        case .pairingRequests(let body): try c.encode(body, forKey: .body)
        case .pairingResponded(let body): try c.encode(body, forKey: .body)
        case .pairingJoined(let body): try c.encode(body, forKey: .body)
        case .pairedDevices(let body): try c.encode(body, forKey: .body)
        case .pairedDeviceRevoked(let body): try c.encode(body, forKey: .body)
        case .sessions(let body): try c.encode(body, forKey: .body)
        case .sessionStarted(let body): try c.encode(body, forKey: .body)
        case .sessionStopped(let body): try c.encode(body, forKey: .body)
        case .sessionEvents(let body): try c.encode(body, forKey: .body)
        case .clients(let body): try c.encode(body, forKey: .body)
        case .clientApproved(let body): try c.encode(body, forKey: .body)
        case .clientRevoked(let body): try c.encode(body, forKey: .body)
        case .meshPeers(let body): try c.encode(body, forKey: .body)
        case .meshSessions(let body): try c.encode(body, forKey: .body)
        case .meshTranscript(let body): try c.encode(body, forKey: .body)
        case .meshPresence(let body): try c.encode(body, forKey: .body)
        case .meshDiff(let body): try c.encode(body, forKey: .body)
        case .error(let body): try c.encode(body, forKey: .body)
        case .pong, .done, .inputAccepted, .unknown:
            break
        }
    }
}
