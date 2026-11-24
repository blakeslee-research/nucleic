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
    /// The declared client name (node tenancy §3.2, T1): a reverse-DNS string
    /// (`com.example.agent`, ``ControlClientName/isConforming(_:)``). The daemon keys its client
    /// registry on it and the peer's uid. A name that does not conform (any free-form string, as
    /// clients before T1 sent) maps to `legacy.<sanitized>` and keeps today's behaviour for the
    /// daemon's own user. Not an authenticator: any process of the same uid can claim any name.
    public var client: String
    /// The client's own version, recorded in the registry (T1). Absent from older clients.
    public var clientVersion: String?

    public init(
        api: String = HydrangeadControlAPI.name,
        versions: [Int] = HydrangeadControlAPI.supportedVersions, client: String,
        clientVersion: String? = nil
    ) {
        self.api = api
        self.versions = versions
        self.client = client
        self.clientVersion = clientVersion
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
    /// The client record the connection resolved to: its id, name, admission state and rights
    /// (T1). Absent from a daemon that predates the client registry.
    public var client: ControlClientInfo?

    public init(
        api: String = HydrangeadControlAPI.name, version: Int, daemon: String, hostID: String,
        hostName: String, verbs: [String], peer: ControlPeer, client: ControlClientInfo? = nil
    ) {
        self.api = api
        self.version = version
        self.daemon = daemon
        self.hostID = hostID
        self.hostName = hostName
        self.verbs = verbs
        self.peer = peer
        self.client = client
    }
}

// MARK: - Clients (node tenancy §3.2, T1)

/// The declared client name's rules: `[A-Za-z0-9.-]{1,128}`. Anything else is a legacy name.
public enum ControlClientName {
    public static let maxLength = 128
    /// The prefix a non-conforming declared name is filed under.
    public static let legacyPrefix = "legacy."

    public static func isConforming(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= maxLength else { return false }
        return name.utf8.allSatisfy(isAllowed)
    }

    /// The name the daemon files a declared name under, and whether it is a legacy one: a
    /// conforming name as is, anything else as `legacy.<sanitized>` (each disallowed byte becomes
    /// `-`, cut to 128 bytes in all; an empty name is `legacy.unnamed`).
    public static func resolve(_ declared: String) -> (name: String, legacy: Bool) {
        if isConforming(declared) { return (declared, false) }
        var sanitized = String(
            decoding: declared.utf8.map { isAllowed($0) ? $0 : UInt8(ascii: "-") }, as: UTF8.self)
        if sanitized.isEmpty { sanitized = "unnamed" }
        let room = maxLength - legacyPrefix.utf8.count
        if sanitized.utf8.count > room {
            sanitized = String(decoding: Array(sanitized.utf8.prefix(room)), as: UTF8.self)
        }
        return (legacyPrefix + sanitized, true)
    }

    private static func isAllowed(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"):
            return true
        default: return false
        }
    }
}

/// Where a client stands with the daemon.
public struct ControlClientState: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Admitted with its recorded rights.
    public static let approved: ControlClientState = "approved"
    /// Unknown to the operator: today's v1 verbs on its own sessions and leases only; anything
    /// beyond them answers `clientNotApproved`.
    public static let pending: ControlClientState = "pending"
    /// Revoked by the operator: its `hello` answers `clientNotApproved` until it is approved again.
    public static let revoked: ControlClientState = "revoked"
}

/// A right a client may hold: a subset of what the daemon's device may do (§3.2).
public struct ControlClientRight: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Sessions, leases and approvals the client itself opened.
    public static let sessionsOwn: ControlClientRight = "sessions.own"
    /// Every session, lease and approval on the daemon (with `scope: all`).
    public static let sessionsAll: ControlClientRight = "sessions.all"
    public static let meshView: ControlClientRight = "mesh.view"
    public static let meshDispatch: ControlClientRight = "mesh.dispatch"
    public static let runnerAdmin: ControlClientRight = "runner.admin"
    public static let credentialsStatus: ControlClientRight = "credentials.status"
    /// Off unless granted by name (owner decision 5); `operator` does not imply it.
    public static let credentialsRead: ControlClientRight = "credentials.read"
    /// `pairingOpen`, `pairingRespond`, `pairedDeviceRevoke` and the rest of the pairing verbs.
    public static let pairingAdmin: ControlClientRight = "pairing.admin"
    /// Every right but `credentials.read`, and the client verbs (`clients`, `clientApprove`,
    /// `clientRevoke`) for a client of the daemon's own uid.
    public static let `operator`: ControlClientRight = "operator"

    /// Every right this build knows, in the order lists render them.
    public static let known: [ControlClientRight] = [
        .sessionsOwn, .sessionsAll, .meshView, .meshDispatch, .runnerAdmin, .credentialsStatus,
        .credentialsRead, .pairingAdmin, .operator,
    ]
}

/// A client as the daemon's registry holds it: what `welcome.client` and `clients` carry.
public struct ControlClientInfo: Codable, Sendable, Equatable {
    /// Stable across connections and daemon restarts; what `clientApprove` and `clientRevoke` name.
    public var clientID: String
    /// The resolved declared name (`legacy.<sanitized>` for a non-conforming one).
    public var name: String
    public var state: ControlClientState
    /// The rights in force: a pending client's are `sessions.own` whatever it was granted before.
    public var rights: [ControlClientRight]
    /// The uid the registry keys the client on, with its name.
    public var uid: UInt32
    /// The primary group at the last connection.
    public var gid: UInt32
    /// The process at the last connection, where the platform reports it.
    public var pid: Int32?
    /// The executable at the last connection (Linux `/proc/<pid>/exe`): telemetry, not an
    /// authenticator.
    public var executable: String?
    /// The `clientVersion` the last `hello` declared.
    public var clientVersion: String?
    /// The Apple Team ID the client's code signature must carry (Darwin only).
    public var teamID: String?
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    /// Connections open now; absent in `welcome`.
    public var connections: Int?

    public init(
        clientID: String, name: String, state: ControlClientState, rights: [ControlClientRight],
        uid: UInt32, gid: UInt32, pid: Int32? = nil, executable: String? = nil,
        clientVersion: String? = nil, teamID: String? = nil, firstSeenAt: Date, lastSeenAt: Date,
        connections: Int? = nil
    ) {
        self.clientID = clientID
        self.name = name
        self.state = state
        self.rights = rights
        self.uid = uid
        self.gid = gid
        self.pid = pid
        self.executable = executable
        self.clientVersion = clientVersion
        self.teamID = teamID
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
        self.connections = connections
    }
}

/// The `clients` reply: every client the registry holds, oldest first.
public struct ControlClients: Codable, Sendable, Equatable {
    public var clients: [ControlClientInfo]
    public init(clients: [ControlClientInfo]) { self.clients = clients }
}

/// Approve a pending (or revoked) client, or change an approved one's rights.
public struct ControlClientApprove: Codable, Sendable, Equatable {
    /// The client's id, or its name when exactly one client holds it.
    public var clientID: String
    /// The rights to grant; absent grants the default (`sessions.own`, `mesh.dispatch`).
    /// `mesh.view` and `credentials.read` are granted only when listed.
    public var rights: [ControlClientRight]?
    /// Pin the client's Apple Team ID: a connection under its name whose code signature does not
    /// carry it is refused (Darwin; a Linux daemon refuses the pin).
    public var teamID: String?

    public init(clientID: String, rights: [ControlClientRight]? = nil, teamID: String? = nil) {
        self.clientID = clientID
        self.rights = rights
        self.teamID = teamID
    }
}

public struct ControlClientApproved: Codable, Sendable, Equatable {
    public var client: ControlClientInfo
    public init(client: ControlClientInfo) { self.client = client }
}

/// Revoke a client: its connections close, its leases are released, and its `hello` answers
/// `clientNotApproved` until it is approved again. Its sessions keep running.
public struct ControlClientRevoke: Codable, Sendable, Equatable {
    /// The client's id, or its name when exactly one client holds it.
    public var clientID: String
    public init(clientID: String) { self.clientID = clientID }
}

public struct ControlClientRevoked: Codable, Sendable, Equatable {
    public var revoked: Bool
    /// The connections the revocation closed.
    public var closedConnections: Int
    /// The tool-endpoint leases it released.
    public var releasedLeases: Int

    public init(revoked: Bool, closedConnections: Int, releasedLeases: Int) {
        self.revoked = revoked
        self.closedConnections = closedConnections
        self.releasedLeases = releasedLeases
    }
}

/// Which sessions (and approvals) a list or read covers.
public struct ControlListScope: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// The caller's own: what it started or leased.
    public static let own: ControlListScope = "own"
    /// Every one on the daemon; needs an approved client holding `sessions.all` (or `operator`).
    public static let all: ControlListScope = "all"
}

/// The optional body of `sessions` and `approvals` (T1). Absent (the v1 form) means the caller's
/// own for a named client and every one for a legacy client; `approvals` also covers every one
/// for a client holding `sessions.all` or `operator`, the clients approvals are routed to.
public struct ControlListQuery: Codable, Sendable, Equatable {
    public var scope: ControlListScope?
    public init(scope: ControlListScope? = nil) { self.scope = scope }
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
    /// The kind the device declared (node tenancy T2). Absent from a daemon that predates it;
    /// the approver sees it before saying yes.
    public var kind: PeerKind?
    /// The grants the device asked for. Absent when it asked for none.
    public var requestedGrants: [DeviceGrant]?

    public init(
        requestID: String, deviceID: String, label: String, staticPublicKey: String?,
        requestedAt: Date, deadline: Date, kind: PeerKind? = nil,
        requestedGrants: [DeviceGrant]? = nil
    ) {
        self.requestID = requestID
        self.deviceID = deviceID
        self.label = label
        self.staticPublicKey = staticPublicKey
        self.requestedAt = requestedAt
        self.deadline = deadline
        self.kind = kind
        self.requestedGrants = requestedGrants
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
    /// The grants to ask the host for (node tenancy T2). Absent or empty: an ordinary join. A
    /// non-empty list pairs as a guest and refuses a host that cannot hold guests.
    public var requestedGrants: [DeviceGrant]?
    public init(code: String, requestedGrants: [DeviceGrant]? = nil) {
        self.code = code
        self.requestedGrants = requestedGrants
    }
}

public struct ControlMeshPeer: Codable, Sendable, Equatable {
    public var deviceID: String
    public var label: String
    public var kind: PeerKind
    public var connected: Bool
    public var grantedScope: DeviceScope?
    /// `guest` for a guest; absent for a member and from a daemon that predates it.
    public var trust: DeviceTrust?

    public init(
        deviceID: String, label: String, kind: PeerKind, connected: Bool,
        grantedScope: DeviceScope?, trust: DeviceTrust? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.connected = connected
        self.grantedScope = grantedScope
        self.trust = trust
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
    /// `guest` for a guest; absent for a member and from a daemon that predates it.
    public var trust: DeviceTrust?
    /// The rights the guest's signed grant carries; absent for a member.
    public var grants: [DeviceGrant]?

    public init(
        deviceID: String, label: String, kind: PeerKind, scope: DeviceScope, pairedAt: Date,
        lastSeenAt: Date?, trust: DeviceTrust? = nil, grants: [DeviceGrant]? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.scope = scope
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.trust = trust
        self.grants = grants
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
    /// `all` reads a session another client owns (an approved client holding `sessions.all`);
    /// absent reads the caller's own (every session for a legacy client). T1.
    public var scope: ControlListScope?

    public init(
        sessionID: SessionID, after: UInt64? = nil, waitSeconds: Double? = nil, limit: Int? = nil,
        scope: ControlListScope? = nil
    ) {
        self.sessionID = sessionID
        self.after = after
        self.waitSeconds = waitSeconds
        self.limit = limit
        self.scope = scope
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

// MARK: - Mesh view (node tenancy T4)

// What this daemon's node sees of the hosts it dials (client right `mesh.view`). Every optional is
// omitted when nil. The daemon's node view narrows and bounds every answer; a reply carries at most
// 1 MiB of entries, a quarter of the control frame.

/// Where the node's view stood when an answer was read. `epoch` is random per daemon run, so a
/// cursor kept across a restart is answered at once with the current state instead of parking.
public struct ControlMeshCursor: Codable, Sendable, Equatable {
    public var epoch: UInt64
    public var generation: UInt64
    public var sequence: UInt64

    public init(epoch: UInt64, generation: UInt64, sequence: UInt64) {
        self.epoch = epoch
        self.generation = generation
        self.sequence = sequence
    }
}

/// The body of `meshPeers`, `meshSessions` and `meshPresence` when they carry one.
public struct ControlMeshQuery: Codable, Sendable, Equatable {
    /// Device IDs of the hosts to read; absent reads every host the node dials.
    public var hosts: [String]?
    /// `meshSessions`: only the projects whose repo identity or host-local ID is this.
    public var project: String?
    /// `meshSessions`: the cursor of the answer the client already has; with `waitSeconds` the read
    /// parks until the view moved past it.
    public var after: ControlMeshCursor?
    /// How long to park when `after` is current, in seconds (the daemon caps it at 60); absent
    /// answers at once.
    public var waitSeconds: Double?
    /// `meshSessions`: sessions per page (the daemon caps it at 1,000; absent is 200).
    public var limit: Int?
    /// The most bytes of entries one answer carries (capped at 1 MiB; absent is 256 KiB).
    public var maxBytes: Int?
    /// `meshSessions`: the previous answer's `nextPage`.
    public var page: String?

    public init(
        hosts: [String]? = nil, project: String? = nil, after: ControlMeshCursor? = nil,
        waitSeconds: Double? = nil, limit: Int? = nil, maxBytes: Int? = nil, page: String? = nil
    ) {
        self.hosts = hosts
        self.project = project
        self.after = after
        self.waitSeconds = waitSeconds
        self.limit = limit
        self.maxBytes = maxBytes
        self.page = page
    }
}

public struct ControlMeshHost: Codable, Sendable, Equatable {
    public var deviceID: String
    public var label: String
    public var kind: PeerKind
    public var connected: Bool
    /// The transport the connection runs over, where known (a short name such as `tcp`).
    public var transport: String?
    /// The scope the host granted this node.
    public var grantedScope: DeviceScope?
    /// Why the last dial failed, while it is failing.
    public var dialFailure: String?
    /// False until the host's session list arrived on the current connection.
    public var sessionListReceived: Bool
    /// The host serves transcript fetches; false answers `meshTranscript` as unsupported.
    public var servesTranscripts: Bool

    public init(
        deviceID: String, label: String, kind: PeerKind, connected: Bool, transport: String? = nil,
        grantedScope: DeviceScope? = nil, dialFailure: String? = nil, sessionListReceived: Bool,
        servesTranscripts: Bool
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.connected = connected
        self.transport = transport
        self.grantedScope = grantedScope
        self.dialFailure = dialFailure
        self.sessionListReceived = sessionListReceived
        self.servesTranscripts = servesTranscripts
    }
}

public struct ControlMeshPeers: Codable, Sendable, Equatable {
    public var cursor: ControlMeshCursor
    public var hosts: [ControlMeshHost]
    /// Set when the answer was cut at `maxBytes`; narrow by `hosts` to read the rest.
    public var truncated: Bool?

    public init(cursor: ControlMeshCursor, hosts: [ControlMeshHost], truncated: Bool? = nil) {
        self.cursor = cursor
        self.hosts = hosts
        self.truncated = truncated
    }
}

public struct ControlMeshHostSessions: Codable, Sendable, Equatable {
    public var deviceID: String
    /// The host's projects this node may see; empty until the host's dashboard arrived.
    public var projects: [WireProject]
    /// `WireSessionSummary` is `HydrangeaProtocol.SessionSummary`; the alias lives in modules this
    /// target does not import, so the underlying type is named.
    public var sessions: [SessionSummary]

    public init(deviceID: String, projects: [WireProject], sessions: [SessionSummary]) {
        self.deviceID = deviceID
        self.projects = projects
        self.sessions = sessions
    }
}

public struct ControlMeshSessions: Codable, Sendable, Equatable {
    public var cursor: ControlMeshCursor
    public var hosts: [ControlMeshHostSessions]
    /// Set when the answer stopped at `limit` or `maxBytes`; pass it as the next request's `page`.
    public var nextPage: String?
    public var truncated: Bool?

    public init(
        cursor: ControlMeshCursor, hosts: [ControlMeshHostSessions], nextPage: String? = nil,
        truncated: Bool? = nil
    ) {
        self.cursor = cursor
        self.hosts = hosts
        self.nextPage = nextPage
        self.truncated = truncated
    }
}

public struct ControlMeshTranscriptRequest: Codable, Sendable, Equatable {
    /// The device ID of the host the session lives on.
    public var host: String
    public var sessionID: SessionID
    /// The `seq` to read on from (the previous answer's `next`); absent reads the tail.
    public var after: UInt64?
    /// The most events one answer carries (the daemon caps it at 512; absent takes the cap).
    public var limit: Int?
    public var maxBytes: Int?
    /// How long to wait for an event past `after` when there is none, in seconds (capped at 60).
    public var waitSeconds: Double?

    public init(
        host: String, sessionID: SessionID, after: UInt64? = nil, limit: Int? = nil,
        maxBytes: Int? = nil, waitSeconds: Double? = nil
    ) {
        self.host = host
        self.sessionID = sessionID
        self.after = after
        self.limit = limit
        self.maxBytes = maxBytes
        self.waitSeconds = waitSeconds
    }
}

public struct ControlMeshTranscript: Codable, Sendable, Equatable {
    public var host: String
    public var sessionID: SessionID
    /// Oldest first, each with its `seq`.
    public var events: [AgentEvent]
    /// The `seq` to pass as the next request's `after`.
    public var next: UInt64
    /// Events between `after` and the first one returned could not be read (the host no longer
    /// holds them).
    public var missed: Bool?
    /// Why the live view of the session ended: `disconnected`, `refused` or `reverted` (an open
    /// string); absent while the session is followed live.
    public var ended: String?

    public init(
        host: String, sessionID: SessionID, events: [AgentEvent], next: UInt64, missed: Bool? = nil,
        ended: String? = nil
    ) {
        self.host = host
        self.sessionID = sessionID
        self.events = events
        self.next = next
        self.missed = missed
        self.ended = ended
    }
}

public struct ControlMeshPresenceCard: Codable, Sendable, Equatable {
    public var hostID: String
    public var presence: RunnerPresence

    public init(hostID: String, presence: RunnerPresence) {
        self.hostID = hostID
        self.presence = presence
    }
}

public struct ControlMeshPresence: Codable, Sendable, Equatable {
    public var cards: [ControlMeshPresenceCard]
    public var truncated: Bool?

    public init(cards: [ControlMeshPresenceCard], truncated: Bool? = nil) {
        self.cards = cards
        self.truncated = truncated
    }
}

public struct ControlMeshDiffRequest: Codable, Sendable, Equatable {
    public var host: String
    public var sessionID: SessionID
    /// The patch is cut at this many bytes (capped at 1 MiB; absent is 256 KiB).
    public var maxBytes: Int?

    public init(host: String, sessionID: SessionID, maxBytes: Int? = nil) {
        self.host = host
        self.sessionID = sessionID
        self.maxBytes = maxBytes
    }
}

public struct ControlMeshDiff: Codable, Sendable, Equatable {
    public var host: String
    public var diff: WireSessionDiff

    public init(host: String, diff: WireSessionDiff) {
        self.host = host
        self.diff = diff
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
    /// The client is pending (or revoked), or lacks the right the request needs: a session,
    /// lease or approval of another client, the pairing verbs, the client verbs (T1).
    public static let clientNotApproved: ControlErrorCode = "clientNotApproved"
    /// A cap is reached: clients, connections per client, open long-polls per connection or in
    /// all (T1). Retry later.
    public static let busy: ControlErrorCode = "busy"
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
