import Foundation
import HydrangeaProtocol

// The bodies the control verbs carry. Wherever the SDK already has a wire type (`SessionID`,
// `BackendID`, `ApprovalRequest`, `Decision`, `AgentInput`, `PeerKind`, `DeviceScope`) it is reused
// as is, so this is "the SDK surface, serialized" rather than a second vocabulary. Node-owned
// projections (pairing window, inbound request, paired device, mesh peer) get their own small
// bodies here, so a node DTO growing a field never silently changes this protocol's bytes.
//
// Evolution: every optional is omitted when nil and decoded with `decodeIfPresent`, and every
// string-valued state is an open `RawRepresentable` struct, so a newer daemon's additions decode
// on an older client. A body that cannot evolve additively starts protocol version 2.

/// An open string enumeration: unknown spellings from a newer peer decode and round-trip.
public protocol ControlOpenString: RawRepresentable, Codable, Sendable, Hashable,
    ExpressibleByStringLiteral, CustomStringConvertible where RawValue == String
{
    init(rawValue: String)
}

extension ControlOpenString {
    public init(stringLiteral value: String) { self.init(rawValue: value) }
    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    public var description: String { rawValue }
}

// MARK: - Handshake

/// The client's first frame. The daemon answers `welcome` with the highest common version, or
/// `error unsupportedVersion` and closes.
public struct ControlHello: Codable, Sendable, Equatable {
    public var api: String
    public var versions: [Int]
    /// A free-form client name for the daemon's log.
    public var client: String

    public init(
        api: String = HydrangeadControlAPI.name,
        versions: [Int] = HydrangeadControlAPI.supportedVersions, client: String
    ) {
        self.api = api
        self.versions = versions
        self.client = client
    }
}

/// Why the daemon admitted a peer.
public struct ControlGrant: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// The peer runs as the daemon's own user.
    public static let sameUser: ControlGrant = "sameUser"
    /// The peer's primary or a supplementary group is one the configuration allows.
    public static let group: ControlGrant = "group"
}

/// The connecting process as the kernel reported it (`SO_PEERCRED` / `LOCAL_PEERCRED`).
public struct ControlPeer: Codable, Sendable, Equatable {
    public var uid: UInt32
    public var gid: UInt32
    /// Absent where the platform does not report it.
    public var pid: Int32?
    public var grant: ControlGrant

    public init(uid: UInt32, gid: UInt32, pid: Int32?, grant: ControlGrant) {
        self.uid = uid
        self.gid = gid
        self.pid = pid
        self.grant = grant
    }
}

public struct ControlWelcome: Codable, Sendable, Equatable {
    public var api: String
    /// The version chosen for this connection.
    public var version: Int
    /// The daemon's own version string.
    public var daemon: String
    public var hostID: String
    public var hostName: String
    /// Every request tag this daemon serves. An additive verb is used only once it appears here.
    public var verbs: [String]
    /// The caller, as authenticated.
    public var peer: ControlPeer

    public init(
        api: String = HydrangeadControlAPI.name, version: Int, daemon: String, hostID: String,
        hostName: String, verbs: [String], peer: ControlPeer
    ) {
        self.api = api
        self.version = version
        self.daemon = daemon
        self.hostID = hostID
        self.hostName = hostName
        self.verbs = verbs
        self.peer = peer
    }
}

// MARK: - Status

public struct ControlBackendAvailability: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let installed: ControlBackendAvailability = "installed"
    /// The registry has no plugin for the backend on this host (owner decision 2026-10-16).
    public static let notInstalled: ControlBackendAvailability = "notInstalled"
}

public struct ControlPlugin: Codable, Sendable, Equatable {
    public var backend: BackendID
    public var availability: ControlBackendAvailability

    public init(backend: BackendID, availability: ControlBackendAvailability) {
        self.backend = backend
        self.availability = availability
    }
}

public struct ControlNodeStatus: Codable, Sendable, Equatable {
    public var running: Bool
    /// The node profile (`headless` for the daemon).
    public var profile: String
    /// The peer kind presence reports (`cloud`).
    public var kind: String
    /// The configured inbound listeners (`lan`, `tailnet`, `relay`).
    public var transports: [String]
    /// The inbound server's state (`off`, `starting`, `running`).
    public var server: String
    /// The outbound mesh client's state.
    public var client: String
    public var pairingWindowOpen: Bool
    public var pendingPairings: Int
    public var pairedDevices: Int
    /// Why the node is not fully up: its server, client and durability errors and every failed
    /// persistence gate, one line each. Empty when healthy.
    public var problems: [String]

    public init(
        running: Bool, profile: String, kind: String, transports: [String], server: String,
        client: String, pairingWindowOpen: Bool, pendingPairings: Int, pairedDevices: Int,
        problems: [String]
    ) {
        self.running = running
        self.profile = profile
        self.kind = kind
        self.transports = transports
        self.server = server
        self.client = client
        self.pairingWindowOpen = pairingWindowOpen
        self.pendingPairings = pendingPairings
        self.pairedDevices = pairedDevices
        self.problems = problems
    }
}

public struct ControlStatus: Codable, Sendable, Equatable {
    public var daemon: String
    public var hostID: String
    public var hostName: String
    /// The workspace ladder rung the host runs on (`microVM`, `hostKernel`, `shellOnly`).
    public var rung: String
    public var activeLeases: Int
    public var activeSessions: Int
    /// Every backend, in `BackendID` declaration order.
    public var plugins: [ControlPlugin]
    public var node: ControlNodeStatus
    /// Why the host-kernel rung (rung 2) is not the one in use, spelled out as `--check` prints it
    /// (the writer cgroup, the capability, the cmdline); absent when it is in use or a better rung
    /// was taken. Added after the first v1 corpus, so an older daemon omits it.
    public var rungBlocker: String?

    public init(
        daemon: String, hostID: String, hostName: String, rung: String, activeLeases: Int,
        activeSessions: Int, plugins: [ControlPlugin], node: ControlNodeStatus,
        rungBlocker: String? = nil
    ) {
        self.daemon = daemon
        self.hostID = hostID
        self.hostName = hostName
        self.rung = rung
        self.activeLeases = activeLeases
        self.activeSessions = activeSessions
        self.plugins = plugins
        self.node = node
        self.rungBlocker = rungBlocker
    }
}

/// What `hydrangead --check` prints.
public struct ControlCheckReport: Codable, Sendable, Equatable {
    public var text: String
    public init(text: String) { self.text = text }
}

// MARK: - Tool endpoint leases

public struct ControlLeaseOpen: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    public var backend: BackendID
    /// `host` (the default when absent) is the only placement served on the shell-only rung.
    public var placement: String?

    public init(sessionID: SessionID, backend: BackendID, placement: String? = nil) {
        self.sessionID = sessionID
        self.backend = backend
        self.placement = placement
    }
}

public struct ControlLease: Codable, Sendable, Equatable {
    /// The lease's canonical document (the tool server's `ToolEndpointLeaseCoding`, version 1).
    public var lease: JSONValue
    /// The tool endpoint's Unix socket, which serves every lease.
    public var socketPath: String

    public init(lease: JSONValue, socketPath: String) {
        self.lease = lease
        self.socketPath = socketPath
    }
}

public struct ControlLeaseRelease: Codable, Sendable, Equatable {
    public var token: String
    public init(token: String) { self.token = token }
}

public struct ControlLeaseReleased: Codable, Sendable, Equatable {
    public var released: Bool
    public init(released: Bool) { self.released = released }
}

// MARK: - Approvals

public struct ControlApprovals: Codable, Sendable, Equatable {
    /// Every outstanding request on the host, oldest first.
    public var approvals: [ApprovalRequest]
    public init(approvals: [ApprovalRequest]) { self.approvals = approvals }
}

public struct ControlApprovalResolve: Codable, Sendable, Equatable {
    public var approvalID: ApprovalID
    public var decision: Decision
    /// Recorded as the responder; the daemon names the control peer when absent.
    public var responder: String?

    public init(approvalID: ApprovalID, decision: Decision, responder: String? = nil) {
        self.approvalID = approvalID
        self.decision = decision
        self.responder = responder
    }
}

public struct ControlApprovalOutcome: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let resolved: ControlApprovalOutcome = "resolved"
    /// Another responder answered first.
    public static let alreadyResolved: ControlApprovalOutcome = "alreadyResolved"
    public static let unknownID: ControlApprovalOutcome = "unknownID"
}

public struct ControlApprovalResolved: Codable, Sendable, Equatable {
    public var outcome: ControlApprovalOutcome
    public init(outcome: ControlApprovalOutcome) { self.outcome = outcome }
}

// MARK: - Pairing

/// The armed one-time pairing code another device joins this host's mesh with.
public struct ControlPairingWindow: Codable, Sendable, Equatable {
    public var windowID: String
    /// The pairing payload a joining device consumes (the string a QR code would carry).
    public var code: String
    public var openedAt: Date

    public init(windowID: String, code: String, openedAt: Date) {
        self.windowID = windowID
        self.code = code
        self.openedAt = openedAt
    }
}

public struct ControlPairingClose: Codable, Sendable, Equatable {
    public var windowID: String
    public init(windowID: String) { self.windowID = windowID }
}

/// A device asking to join through the open window; the handshake waits for an answer.
public struct ControlPairingRequest: Codable, Sendable, Equatable {
    public var requestID: String
    /// The device's claim; the key below is what the handshake authenticated.
    public var deviceID: String
    public var label: String
    /// The authenticated static key, lowercase hex. Compare it out of band before approving.
    public var staticPublicKey: String?
    public var requestedAt: Date
    public var deadline: Date

    public init(
        requestID: String, deviceID: String, label: String, staticPublicKey: String?,
        requestedAt: Date, deadline: Date
    ) {
        self.requestID = requestID
        self.deviceID = deviceID
        self.label = label
        self.staticPublicKey = staticPublicKey
        self.requestedAt = requestedAt
        self.deadline = deadline
    }
}

public struct ControlPairingRequests: Codable, Sendable, Equatable {
    public var requests: [ControlPairingRequest]
    public init(requests: [ControlPairingRequest]) { self.requests = requests }
}

public struct ControlPairingRespond: Codable, Sendable, Equatable {
    public var requestID: String
    public var approve: Bool

    public init(requestID: String, approve: Bool) {
        self.requestID = requestID
        self.approve = approve
    }
}

public struct ControlPairingResponded: Codable, Sendable, Equatable {
    /// Whether a pending request with that id was waiting.
    public var settled: Bool
    public init(settled: Bool) { self.settled = settled }
}

/// Join another host's mesh with the code it shows. The reply waits for its owner's approval.
public struct ControlPairingJoin: Codable, Sendable, Equatable {
    public var code: String
    public init(code: String) { self.code = code }
}

public struct ControlMeshPeer: Codable, Sendable, Equatable {
    public var deviceID: String
    public var label: String
    public var kind: PeerKind
    public var connected: Bool
    public var grantedScope: DeviceScope?

    public init(
        deviceID: String, label: String, kind: PeerKind, connected: Bool,
        grantedScope: DeviceScope?
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.connected = connected
        self.grantedScope = grantedScope
    }
}

public struct ControlPairingJoined: Codable, Sendable, Equatable {
    public var peer: ControlMeshPeer
    public init(peer: ControlMeshPeer) { self.peer = peer }
}

public struct ControlPairedDevice: Codable, Sendable, Equatable {
    public var deviceID: String
    public var label: String
    public var kind: PeerKind
    public var scope: DeviceScope
    public var pairedAt: Date
    public var lastSeenAt: Date?

    public init(
        deviceID: String, label: String, kind: PeerKind, scope: DeviceScope, pairedAt: Date,
        lastSeenAt: Date?
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.scope = scope
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }
}

public struct ControlPairedDevices: Codable, Sendable, Equatable {
    public var devices: [ControlPairedDevice]
    public init(devices: [ControlPairedDevice]) { self.devices = devices }
}

public struct ControlDeviceRevoke: Codable, Sendable, Equatable {
    public var deviceID: String
    public init(deviceID: String) { self.deviceID = deviceID }
}

public struct ControlDeviceRevoked: Codable, Sendable, Equatable {
    public var revoked: Bool
    public init(revoked: Bool) { self.revoked = revoked }
}

// MARK: - Sessions

public struct ControlSessionState: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// An out-of-process client holds a tool-endpoint lease for it.
    public static let leased: ControlSessionState = "leased"
    /// A plugin backend runs it in the daemon.
    public static let running: ControlSessionState = "running"
    /// Its backend is not installed on this host; input and starts answer `notInstalled`.
    public static let unavailable: ControlSessionState = "unavailable"
    public static let finished: ControlSessionState = "finished"
    /// A plugin backend session restored after a daemon restart (or kept by a daemon that went
    /// down): no agent process runs, and the next input resumes the provider's session. Open
    /// string, so a client that predates it reads an unknown state.
    public static let resumable: ControlSessionState = "resumable"
}

public struct ControlSession: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    public var backend: BackendID
    public var state: ControlSessionState
    public var startedAt: Date
    public var finishedAt: Date?

    public init(
        sessionID: SessionID, backend: BackendID, state: ControlSessionState, startedAt: Date,
        finishedAt: Date?
    ) {
        self.sessionID = sessionID
        self.backend = backend
        self.state = state
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

public struct ControlSessions: Codable, Sendable, Equatable {
    public var sessions: [ControlSession]
    public init(sessions: [ControlSession]) { self.sessions = sessions }
}

public struct ControlSessionStart: Codable, Sendable, Equatable {
    /// The id to start under; the daemon generates one when absent.
    public var sessionID: SessionID?
    public var backend: BackendID
    /// The opening turn; absent starts the agent idle.
    public var input: AgentInput?
    /// Where the agent runs; the daemon's configured workdir when absent.
    public var workdir: String?
    public var model: String?
    public var effort: String?

    public init(
        sessionID: SessionID? = nil, backend: BackendID, input: AgentInput? = nil,
        workdir: String? = nil, model: String? = nil, effort: String? = nil
    ) {
        self.sessionID = sessionID
        self.backend = backend
        self.input = input
        self.workdir = workdir
        self.model = model
        self.effort = effort
    }
}

public struct ControlSessionStarted: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    public init(sessionID: SessionID) { self.sessionID = sessionID }
}

public struct ControlSessionInput: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    public var input: AgentInput

    public init(sessionID: SessionID, input: AgentInput) {
        self.sessionID = sessionID
        self.input = input
    }
}

public struct ControlSessionStop: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    public init(sessionID: SessionID) { self.sessionID = sessionID }
}

public struct ControlSessionStopped: Codable, Sendable, Equatable {
    public var stopped: Bool
    public init(stopped: Bool) { self.stopped = stopped }
}

// The event stream of a session a plugin backend runs (D1 slice 4b), as request and reply: the
// daemon keeps the session's most recent events under a cursor of its own (monotonic from 1, one per
// event, independent of the events' provider-stamped `seq`), and a client reads on from the last
// cursor it saw. A read with `waitSeconds` parks until an event past the cursor exists, the session
// ends, or the wait runs out, so a client follows a session with one request in flight and no
// polling interval. Requests run concurrently on a connection, so a parked read blocks nothing.

public struct ControlSessionEventsRequest: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    /// The last cursor the client has; absent (or 0) reads from the oldest event the daemon holds.
    public var after: UInt64?
    /// How long to wait for an event past `after` when there is none, in seconds; absent returns at
    /// once. The daemon caps it (60 s).
    public var waitSeconds: Double?
    /// The most events one reply carries; absent takes the daemon's default (256).
    public var limit: Int?

    public init(
        sessionID: SessionID, after: UInt64? = nil, waitSeconds: Double? = nil, limit: Int? = nil
    ) {
        self.sessionID = sessionID
        self.after = after
        self.waitSeconds = waitSeconds
        self.limit = limit
    }
}

/// One event with the cursor the daemon filed it under.
public struct ControlSessionEvent: Codable, Sendable, Equatable {
    public var cursor: UInt64
    public var event: AgentEvent

    public init(cursor: UInt64, event: AgentEvent) {
        self.cursor = cursor
        self.event = event
    }
}

public struct ControlSessionEvents: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    /// Oldest first; empty when the wait ran out (or the session had nothing more to say).
    public var events: [ControlSessionEvent]
    /// The cursor to read on from: the last event's, else the request's `after`.
    public var next: UInt64
    /// The session has ended and `next` is its last cursor: nothing more will arrive.
    public var finished: Bool
    /// How many events were dropped between the request's `after` and the first one returned,
    /// because the daemon's backlog (`sessions.eventBacklog`) moved past them; absent when none.
    public var missed: UInt64?

    public init(
        sessionID: SessionID, events: [ControlSessionEvent], next: UInt64, finished: Bool,
        missed: UInt64? = nil
    ) {
        self.sessionID = sessionID
        self.events = events
        self.next = next
        self.finished = finished
        self.missed = missed
    }
}

// MARK: - Errors

public struct ControlErrorCode: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// The frame did not decode, or its body is not the tag's body.
    public static let malformed: ControlErrorCode = "malformed"
    /// `hello` named another API or no version in common; the connection closes.
    public static let unsupportedVersion: ControlErrorCode = "unsupportedVersion"
    /// The peer's credentials are not admitted; sent once with id 0, then the connection closes.
    public static let unauthorized: ControlErrorCode = "unauthorized"
    /// A request arrived before `hello`.
    public static let helloRequired: ControlErrorCode = "helloRequired"
    /// The tag is not one this daemon serves (see `welcome.verbs`).
    public static let unknownVerb: ControlErrorCode = "unknownVerb"
    /// The body decoded but asks for something this host refuses (a placement, an empty id).
    public static let invalidRequest: ControlErrorCode = "invalidRequest"
    /// The registry has no plugin for `backend` on this host. `sessionID` names the session the
    /// answer concerns.
    public static let notInstalled: ControlErrorCode = "notInstalled"
    public static let unknownSession: ControlErrorCode = "unknownSession"
    /// The node is not running, or has no listener a pairing code could name.
    public static let nodeUnavailable: ControlErrorCode = "nodeUnavailable"
    public static let pairingFailed: ControlErrorCode = "pairingFailed"
    public static let failed: ControlErrorCode = "failed"
}

public struct ControlError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public var code: ControlErrorCode
    public var message: String
    public var backend: BackendID?
    public var sessionID: SessionID?

    public init(
        code: ControlErrorCode, message: String, backend: BackendID? = nil,
        sessionID: SessionID? = nil
    ) {
        self.code = code
        self.message = message
        self.backend = backend
        self.sessionID = sessionID
    }

    /// The answer for a backend the registry does not hold.
    public static func notInstalled(_ backend: BackendID, session: SessionID? = nil) -> ControlError {
        ControlError(
            code: .notInstalled, message: "\(backend.rawValue) is not installed on this host",
            backend: backend, sessionID: session)
    }

    public var description: String { "\(code.rawValue): \(message)" }
}
