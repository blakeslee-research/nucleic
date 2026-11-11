import Foundation
import HydrangeaMesh
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeadControl

/// The daemon's local control socket, API `hydrangead-control` version 1 (D1 slice 2; the protocol
/// is the `HydrangeadControl` module, its corpus hydrangea/fixtures/hydrangead-control/v1).
///
/// - **Auth.** Every connection's peer is read from the kernel (``HydrangeadPeerCredentialSource``)
///   and admitted by the ``HydrangeadControlAuthorizer``: the daemon's own user, or a member of an
///   allowed group. A refused peer gets `error unauthorized` (id 0) and a closed connection before
///   anything it sent is read. The socket file is 0600 (0660 to the first allowed group) inside the
///   0700 (0710) runtime directory, so the filesystem agrees with the check.
/// - **Handshake.** The first frame must be `hello` naming this API and a version in common;
///   anything else is answered (`helloRequired`, `unsupportedVersion`) and the connection closed.
///   `welcome` carries the version, the host, the verbs served and the peer as authenticated.
/// - **Requests** after the handshake run concurrently, each answered with its own `id`, so a
///   `pairingJoin` waiting on another host's approval blocks nothing else on the connection.
/// - **Clients** (node tenancy §3.2, T1). `hello` resolves the connection to a client of the
///   ``HydrangeadClientRegistry`` (kernel peer plus declared name); `welcome.client` says which,
///   in what state, with what rights. Every request is answered under that client's rights, read
///   fresh, so an approval or revocation applies to open connections at once:
///   - sessions, leases and approvals are the owning client's; another client's answer
///     `clientNotApproved` unless the caller holds `sessions.all` (lists and event reads also ask
///     for `scope: all`, except from a legacy client, whose default it is);
///   - approvals are listed to the owning client and, by default, to every `sessions.all` or
///     `operator` client: that is where they are routed;
///   - the pairing verbs need `pairing.admin`; `clients`, `clientApprove` and `clientRevoke` need
///     an approved `operator` client of the daemon's own uid;
///   - a pending client keeps today's v1 verbs on what it started or leased, and nothing beyond;
///   - parked `sessionEvents` reads are capped per connection and on the socket (`busy`).
public final class HydrangeadControlEndpoint: @unchecked Sendable {
    private weak var daemon: HydrangeadDaemon?
    private let lock = NSLock()
    private var listener: HydrangeadControlListener?
    private var registry: HydrangeadClientRegistry?

    init(daemon: HydrangeadDaemon) {
        self.daemon = daemon
    }

    /// The client registry, once started.
    var clients: HydrangeadClientRegistry? { lock.withLock { registry } }

    func start(
        path: String, authorizer: HydrangeadControlAuthorizer,
        credentials: any HydrangeadPeerCredentialSource, group: UInt32?,
        clients: HydrangeadClientRegistry
    ) throws {
        // A named client gone past its grace: its leases go as a released lease does.
        clients.graceExpired = { [weak self] tokens in
            Task { [weak self] in
                guard let daemon = self?.daemon else { return }
                for token in tokens { _ = await daemon.releaseClientLease(token: token) }
            }
        }
        lock.withLock { self.registry = clients }
        let listener = HydrangeadControlListener(
            path: path, credentials: credentials, admit: { authorizer.grant($0) },
            refused: { peer in
                let who = peer.map { "uid \($0.uid) gid \($0.gid) pid \($0.pid.map(String.init) ?? "?")" }
                    ?? "an unidentified peer"
                FileHandle.standardError.write(Data("hydrangead: control: refused \(who)\n".utf8))
            },
            closed: { connection in clients.disconnected(connection) },
            handler: { [weak self] connection, payload in
                self?.receive(payload, on: connection)
            })
        try listener.start(mode: group == nil ? 0o600 : 0o660, group: group)
        lock.withLock { self.listener = listener }
    }

    func stop() {
        lock.withLock { listener }?.stop()
    }

    // MARK: Frames

    /// On the connection's reader thread: the handshake inline (so it orders before every request),
    /// then each request as its own task.
    private func receive(_ payload: Data, on connection: HydrangeadControlConnection) {
        let frame: ControlRequestFrame
        do {
            frame = try ControlCodec.decodeRequest(payload)
        } catch {
            let reply = ControlReplyFrame(
                id: ControlCodec.peekID(payload) ?? 0,
                reply: .error(ControlError(code: .malformed, message: "the frame does not decode: \(error)")))
            if connection.version == nil { connection.sendAndClose(reply) } else { connection.send(reply) }
            return
        }
        guard connection.version != nil else {
            connection.version = handshake(frame, on: connection)
            return
        }
        if case .hello = frame.request {
            connection.send(
                ControlReplyFrame(
                    id: frame.id,
                    reply: .error(ControlError(code: .invalidRequest, message: "already said hello"))))
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let reply = await self.answer(frame.request, on: connection)
            connection.send(ControlReplyFrame(id: frame.id, reply: reply))
        }
    }

    /// Answer `hello`; the negotiated version, or nil after closing the connection.
    private func handshake(_ frame: ControlRequestFrame, on connection: HydrangeadControlConnection)
        -> Int?
    {
        guard case .hello(let hello) = frame.request else {
            connection.sendAndClose(
                ControlReplyFrame(
                    id: frame.id,
                    reply: .error(ControlError(code: .helloRequired, message: "send hello first"))))
            return nil
        }
        let common = Set(hello.versions).intersection(HydrangeadControlAPI.supportedVersions)
        guard hello.api == HydrangeadControlAPI.name, let version = common.max() else {
            connection.sendAndClose(
                ControlReplyFrame(
                    id: frame.id,
                    reply: .error(
                        ControlError(
                            code: .unsupportedVersion,
                            message: "this daemon speaks \(HydrangeadControlAPI.name) "
                                + "\(HydrangeadControlAPI.supportedVersions.map(String.init).joined(separator: ", "))"))))
            return nil
        }
        guard let daemon, let clients else {
            connection.sendAndClose(
                ControlReplyFrame(
                    id: frame.id,
                    reply: .error(ControlError(code: .failed, message: "the daemon is stopping"))))
            return nil
        }
        // The client the connection is (T1): refused when revoked, pinned to a Team ID its
        // signature lacks, or past a cap.
        let client: ControlClientInfo
        do {
            client = try clients.admit(
                peer: connection.peer, declared: hello.client, clientVersion: hello.clientVersion,
                executable: HydrangeadPeerExecutable.path(pid: connection.peer.pid),
                connection: connection)
        } catch {
            let refusal = error as? ControlError
                ?? ControlError(code: .failed, message: String(describing: error))
            FileHandle.standardError.write(
                Data(
                    ("hydrangead: control: refused client \(hello.client) uid \(connection.peer.uid): "
                        + "\(refusal.code.rawValue): \(refusal.message)\n").utf8))
            connection.sendAndClose(ControlReplyFrame(id: frame.id, reply: .error(refusal)))
            return nil
        }
        connection.clientID = client.clientID
        if client.state == .pending {
            FileHandle.standardError.write(
                Data(
                    ("hydrangead: control: pending client \(client.name) (\(client.clientID)) uid "
                        + "\(client.uid) pid \(client.pid.map(String.init) ?? "?")"
                        + (client.executable.map { " exe \($0)" } ?? "")
                        + "; approve with `hydrangead clients approve \(client.clientID)`\n").utf8))
        }
        connection.send(
            ControlReplyFrame(
                id: frame.id,
                reply: .welcome(
                    ControlWelcome(
                        version: version, daemon: HydrangeadDaemon.version,
                        hostID: daemon.hostIdentifier ?? "",
                        hostName: daemon.configuration.hostName,
                        verbs: Array(ControlRequest.tags.dropFirst()),
                        peer: connection.controlPeer, client: client))))
        return version
    }

    // MARK: Verbs

    func answer(_ request: ControlRequest, on connection: HydrangeadControlConnection) async
        -> ControlReply
    {
        guard let daemon, let clients else {
            return .error(ControlError(code: .failed, message: "the daemon is stopping"))
        }
        if case .unknown(let tag) = request {
            return .error(ControlError(code: .unknownVerb, message: "this daemon does not serve \(tag)"))
        }
        guard let id = connection.clientID, let client = clients.context(of: id) else {
            return .error(
                ControlError(code: .clientNotApproved, message: "the connection has no client"))
        }
        do {
            return try await route(
                request, daemon: daemon, clients: clients, client: client, connection: connection)
        } catch let error as ControlError {
            return .error(error)
        } catch {
            return .error(ControlError(code: .failed, message: String(describing: error)))
        }
    }

    private func route(
        _ request: ControlRequest, daemon: HydrangeadDaemon, clients: HydrangeadClientRegistry,
        client: HydrangeadClientContext, connection: HydrangeadControlConnection
    ) async throws -> ControlReply {
        let peer = connection.controlPeer
        switch request {
        case .hello:
            throw ControlError(code: .invalidRequest, message: "already said hello")
        case .ping:
            return .pong
        case .status:
            return .status(await daemon.controlStatus())
        case .check:
            return .check(ControlCheckReport(text: await daemon.check().rendered()))
        case .leaseOpen(let open):
            guard !open.sessionID.rawValue.isEmpty else {
                throw ControlError(code: .invalidRequest, message: "the session id is empty")
            }
            guard (open.placement ?? "host") == "host" else {
                throw ControlError(
                    code: .invalidRequest,
                    message: "only host placements are served on this rung")
            }
            // A lease on another client's session (or a mesh peer's) is beyond the caller's own.
            let owner = clients.owner(of: open.sessionID)
            if owner != client.id, !client.seesAll {
                let known = await daemon.sessions.record(open.sessionID) != nil
                if owner != nil || known { throw Self.notYours("session \(open.sessionID.rawValue)", client) }
            }
            let lease = try await daemon.leaseForClient(session: open.sessionID, backend: open.backend)
            clients.recordLease(token: lease.token, session: open.sessionID, by: client.id)
            if owner == nil { clients.claim(open.sessionID, by: client.id) }
            return .lease(
                ControlLease(
                    lease: ToolEndpointLeaseCoding.encode(lease),
                    socketPath: daemon.configuration.toolSocketPath))
        case .leaseRelease(let release):
            let owner = clients.leaseOwner(release.token)
            if owner != client.id, !client.seesAll {
                // A lease no client recorded is one this caller cannot have opened.
                guard owner != nil else { return .leaseReleased(ControlLeaseReleased(released: false)) }
                throw Self.notYours("that lease", client)
            }
            let released = await daemon.releaseClientLease(token: release.token)
            clients.leaseReleased(release.token)
            return .leaseReleased(ControlLeaseReleased(released: released))
        case .approvals:
            return .approvals(
                ControlApprovals(
                    approvals: try await approvals(scope: nil, daemon: daemon, clients: clients, client: client)))
        case .approvalsQuery(let query):
            return .approvals(
                ControlApprovals(
                    approvals: try await approvals(
                        scope: query.scope, daemon: daemon, clients: clients, client: client)))
        case .approvalResolve(let resolve):
            // An approval is its session's: the owning client's, or a `sessions.all` client's.
            if !client.seesAll,
                let request = await daemon.brokers.outstanding().first(where: { $0.id == resolve.approvalID }),
                clients.owner(of: request.sessionID) != client.id
            {
                throw Self.notYours("approval \(resolve.approvalID.rawValue)", client)
            }
            let outcome = await daemon.brokers.resolve(
                resolve.approvalID, resolve.decision,
                by: resolve.responder ?? "hydrangead-control uid \(peer.uid)")
            switch outcome {
            case .resolved: return .approvalResolved(ControlApprovalResolved(outcome: .resolved))
            case .alreadyResolved:
                return .approvalResolved(ControlApprovalResolved(outcome: .alreadyResolved))
            case .unknownID: return .approvalResolved(ControlApprovalResolved(outcome: .unknownID))
            }
        case .pairingOpen:
            try Self.require(.pairingAdmin, client, for: "pairingOpen")
            let window = try await daemon.requireNode().openPairingWindowForControl()
            return .pairingWindow(window)
        case .pairingClose(let close):
            try Self.require(.pairingAdmin, client, for: "pairingClose")
            guard let id = UUID(uuidString: close.windowID) else {
                throw ControlError(code: .invalidRequest, message: "not a window id: \(close.windowID)")
            }
            try await daemon.requireNode().closePairingWindow(id: id)
            return .done
        case .pairingRequests:
            try Self.require(.pairingAdmin, client, for: "pairingRequests")
            return .pairingRequests(
                ControlPairingRequests(requests: await daemon.pairing.all().map(ControlPairingRequest.init)))
        case .pairingRespond(let respond):
            try Self.require(.pairingAdmin, client, for: "pairingRespond")
            guard let id = UUID(uuidString: respond.requestID) else {
                throw ControlError(
                    code: .invalidRequest, message: "not a request id: \(respond.requestID)")
            }
            let node = try daemon.requireNode()
            let settled = await daemon.pairing.remove(id)
            // The daemon never issues a guest grant (it holds no member identity that signs one,
            // node tenancy T2): an approval pins the device as a member, a refusal declines it.
            // The control request shows the device's kind and any grants it asked for, so an
            // operator knows what a member pin gives it beyond them.
            await node.respondToInboundPairing(
                HydrangeaInboundPairingResponse(requestID: id, approved: respond.approve))
            return .pairingResponded(ControlPairingResponded(settled: settled))
        case .pairingJoin(let join):
            try Self.require(.pairingAdmin, client, for: "pairingJoin")
            let peer = try await daemon.requireNode().joinMeshForControl(
                code: join.code, requestedGrants: join.requestedGrants)
            return .pairingJoined(ControlPairingJoined(peer: peer))
        case .pairedDevices:
            try Self.require(.pairingAdmin, client, for: "pairedDevices")
            let devices = try await daemon.requireNode().pairedDevices()
            return .pairedDevices(ControlPairedDevices(devices: devices.map(ControlPairedDevice.init)))
        case .pairedDeviceRevoke(let revoke):
            try Self.require(.pairingAdmin, client, for: "pairedDeviceRevoke")
            let revoked = try await daemon.requireNode().revokePairedDevice(id: revoke.deviceID)
            return .pairedDeviceRevoked(ControlDeviceRevoked(revoked: revoked))
        case .sessions:
            return .sessions(
                ControlSessions(
                    sessions: try await sessions(scope: nil, daemon: daemon, clients: clients, client: client)))
        case .sessionsQuery(let query):
            return .sessions(
                ControlSessions(
                    sessions: try await sessions(
                        scope: query.scope, daemon: daemon, clients: clients, client: client)))
        case .sessionStart(let start):
            // A start under an id another client owns would replace that session's record.
            if let id = start.sessionID, let owner = clients.owner(of: id), owner != client.id,
                !client.seesAll
            {
                throw Self.notYours("session \(id.rawValue)", client)
            }
            do {
                let id = try await daemon.sessionController.start(start)
                clients.claim(id, by: client.id)
                return .sessionStarted(ControlSessionStarted(sessionID: id))
            } catch let error as ControlError {
                // An absent backend still records the session (unavailable): it is the starter's.
                if error.code == .notInstalled, let id = error.sessionID { clients.claim(id, by: client.id) }
                throw error
            }
        case .sessionInput(let input):
            try await requireSession(input.sessionID, daemon: daemon, clients: clients, client: client)
            try await daemon.sessionController.send(input.sessionID, input.input)
            return .inputAccepted
        case .sessionStop(let stop):
            try await requireSession(stop.sessionID, daemon: daemon, clients: clients, client: client)
            return .sessionStopped(
                ControlSessionStopped(stopped: await daemon.sessionController.stop(stop.sessionID)))
        case .sessionEvents(let read):
            try await requireSession(
                read.sessionID, daemon: daemon, clients: clients, client: client, isRead: true,
                scope: read.scope)
            // Each reader parks on its own cursor and is woken once per append; only the number of
            // parked reads is bounded (per connection and on the socket).
            let parks = (read.waitSeconds ?? 0) > 0
            if parks { try clients.beginLongPoll(on: connection) }
            defer { if parks { clients.endLongPoll(on: connection) } }
            return .sessionEvents(try await daemon.sessionController.events(read))
        case .clients:
            try Self.requireOperator(client, for: "clients")
            return .clients(ControlClients(clients: clients.list()))
        case .clientApprove(let approve):
            try Self.requireOperator(client, for: "clientApprove")
            let approved = try clients.approve(
                approve.clientID, rights: approve.rights, teamID: approve.teamID, by: client.id)
            FileHandle.standardError.write(
                Data(
                    ("hydrangead: control: client \(approved.name) (\(approved.clientID)) approved by "
                        + "\(client.name) with \(approved.rights.map(\.rawValue).joined(separator: ","))\n").utf8))
            return .clientApproved(ControlClientApproved(client: approved))
        case .clientRevoke(let revoke):
            try Self.requireOperator(client, for: "clientRevoke")
            let revocation = try clients.revoke(revoke.clientID, by: client.id)
            for open in revocation.connections { open.close() }
            var released = 0
            for token in revocation.leases {
                if await daemon.releaseClientLease(token: token) { released += 1 }
            }
            FileHandle.standardError.write(
                Data(
                    ("hydrangead: control: client \(revocation.client.name) "
                        + "(\(revocation.client.clientID)) revoked by \(client.name): "
                        + "\(revocation.connections.count) connections closed, \(released) leases released\n")
                        .utf8))
            return .clientRevoked(
                ControlClientRevoked(
                    revoked: revocation.changed, closedConnections: revocation.connections.count,
                    releasedLeases: released))
        case .unknown(let tag):
            throw ControlError(code: .unknownVerb, message: "this daemon does not serve \(tag)")
        }
    }

    // MARK: Client scope (T1)

    /// Whether a list or read covers every client's sessions: an explicit `all` needs
    /// `sessions.all`; absent is the caller's own, except for a legacy client holding it (today's
    /// behaviour) and, for approvals, any client holding it (approvals are routed there).
    private static func coversAll(
        _ scope: ControlListScope?, _ client: HydrangeadClientContext, defaultAll: Bool
    ) throws -> Bool {
        guard let scope else { return client.seesAll && (client.legacy || defaultAll) }
        if scope == .own { return false }
        guard scope == .all else {
            throw ControlError(code: .invalidRequest, message: "no such scope: \(scope.rawValue)")
        }
        guard client.seesAll else {
            throw ControlError(
                code: .clientNotApproved,
                message: "scope all needs an approved client holding sessions.all; "
                    + "client \(client.name) is \(client.state.rawValue)")
        }
        return true
    }

    private func sessions(
        scope: ControlListScope?, daemon: HydrangeadDaemon, clients: HydrangeadClientRegistry,
        client: HydrangeadClientContext
    ) async throws -> [ControlSession] {
        let all = await daemon.sessionController.list()
        if try Self.coversAll(scope, client, defaultAll: false) { return all }
        let mine = clients.sessions(of: client.id)
        return all.filter { mine.contains($0.sessionID) }
    }

    private func approvals(
        scope: ControlListScope?, daemon: HydrangeadDaemon, clients: HydrangeadClientRegistry,
        client: HydrangeadClientContext
    ) async throws -> [ApprovalRequest] {
        let all = await daemon.brokers.outstanding()
        if try Self.coversAll(scope, client, defaultAll: true) { return all }
        let mine = clients.sessions(of: client.id)
        return all.filter { mine.contains($0.sessionID) }
    }

    /// The caller may act on `session`: it owns it, or holds `sessions.all` (and, for an event
    /// read of another client's session, asked for `scope: all` or is a legacy client). A session
    /// nobody owns and the daemon does not know passes, so the verb answers `unknownSession`.
    private func requireSession(
        _ session: SessionID, daemon: HydrangeadDaemon, clients: HydrangeadClientRegistry,
        client: HydrangeadClientContext, isRead: Bool = false, scope: ControlListScope? = nil
    ) async throws {
        let owner = clients.owner(of: session)
        if owner == client.id { return }
        let known = await daemon.sessions.record(session) != nil
        guard owner != nil || known else { return }
        guard client.seesAll else { throw Self.notYours("session \(session.rawValue)", client) }
        guard isRead else { return }
        let asked = try Self.coversAll(scope, client, defaultAll: false)
        if !asked {
            throw ControlError(
                code: .clientNotApproved,
                message: "session \(session.rawValue) is another client's: read it with scope all",
                sessionID: session)
        }
    }

    private static func notYours(_ what: String, _ client: HydrangeadClientContext) -> ControlError {
        ControlError(
            code: .clientNotApproved,
            message: "\(what) is not client \(client.name)'s"
                + (client.state == .pending
                    ? " (pending: approve it with `hydrangead clients approve \(client.id)`)" : ""))
    }

    private static func require(
        _ right: ControlClientRight, _ client: HydrangeadClientContext, for verb: String
    ) throws {
        guard client.has(right) else {
            throw ControlError(
                code: .clientNotApproved,
                message: "\(verb) needs the \(right.rawValue) right; client \(client.name) "
                    + "(\(client.id)) is \(client.state.rawValue)")
        }
    }

    private static func requireOperator(_ client: HydrangeadClientContext, for verb: String) throws {
        guard client.mayAdministerClients else {
            throw ControlError(
                code: .clientNotApproved,
                message: "\(verb) needs an approved operator client of the daemon's own user; "
                    + "client \(client.name) (\(client.id)) is \(client.state.rawValue)")
        }
    }
}

// MARK: - Node projections

extension HydrangeaNode {
    /// Open the pairing window, mapping the node's refusals onto the control error codes.
    func openPairingWindowForControl() async throws -> ControlPairingWindow {
        do {
            let window = try await openPairingWindow()
            return ControlPairingWindow(
                windowID: window.id.uuidString, code: window.qrString, openedAt: window.openedAt)
        } catch let error as HydrangeaPairingWindowError {
            throw ControlError(
                code: .nodeUnavailable,
                message: error.errorDescription ?? "no listener a pairing code could name")
        } catch {
            throw ControlError(
                code: .nodeUnavailable,
                message: "the node cannot open a pairing window: \(error)")
        }
    }

    /// The refusal text for a host whose `Welcome` lacks `canHoldGuests` (node tenancy T2).
    static let hostCannotHoldGuestsMessage =
        "host does not support guests (update it to a build with canHoldGuests)"

    /// Join with the grants to ask for (node tenancy T2). Grants make the join a guest pairing:
    /// a host that does not advertise `canHoldGuests` is refused, and nothing is stored here.
    func joinMeshForControl(
        code: String, requestedGrants: [DeviceGrant]? = nil
    ) async throws -> ControlMeshPeer {
        let plan = HydrangeadJoinPlan(requestedGrants: requestedGrants)
        do {
            let peer = try await joinMesh(
                with: code, requestedGrants: plan.requestedGrants,
                requireGuestHolder: plan.requireGuestHolder)
            return ControlMeshPeer(
                deviceID: peer.deviceID, label: peer.label, kind: peer.kind,
                connected: peer.connected, grantedScope: peer.grantedScope,
                trust: plan.requireGuestHolder ? .guest : nil)
        } catch {
            throw HydrangeadJoinPlan.controlError(for: error)
        }
    }
}

/// How a control `pairingJoin` maps onto the node's join (node tenancy T2): grants make it a
/// guest pairing, which also requires the host to advertise `canHoldGuests`.
struct HydrangeadJoinPlan: Equatable {
    /// The grants handed to the node; nil when the join asks for none (the ordinary join).
    let requestedGrants: [DeviceGrant]?
    /// Whether the node must refuse a host that cannot hold guests (`!grants.isEmpty`).
    let requireGuestHolder: Bool

    init(requestedGrants: [DeviceGrant]?) {
        let grants = requestedGrants ?? []
        self.requestedGrants = grants.isEmpty ? nil : grants
        self.requireGuestHolder = !grants.isEmpty
    }

    /// The control error a failed join answers with: the existing `pairingFailed` code, and for
    /// a host that cannot hold guests the message the operator can act on.
    static func controlError(for error: any Error) -> ControlError {
        if let control = error as? ControlError { return control }
        if case HydrangeaRemoteRequestError.meshOffline = error {
            return ControlError(code: .nodeUnavailable, message: "the node's mesh client is offline")
        }
        if let pair = error as? PeerPairError, pair == .hostCannotHoldGuests {
            return ControlError(
                code: .pairingFailed, message: HydrangeaNode.hostCannotHoldGuestsMessage)
        }
        return ControlError(code: .pairingFailed, message: String(describing: error))
    }
}

/// The `--request` list of `hydrangead pair`: comma-separated grant names, each one of
/// `DeviceGrant.known`. Anything else is refused with the names that are accepted, so a typo
/// never silently asks for nothing.
public enum HydrangeadGrantList {
    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    public static var knownNames: [String] { DeviceGrant.known.map(\.rawValue) }

    public static func parse(_ text: String) -> Result<[DeviceGrant], Invalid> {
        var grants: [DeviceGrant] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let name = part.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                return .failure(Invalid(message: "--request has an empty grant name in \"\(text)\""))
            }
            guard DeviceGrant.known.contains(where: { $0.rawValue == name }) else {
                return .failure(Invalid(
                    message: "unknown grant \"\(name)\" (known: \(knownNames.joined(separator: ", ")))"))
            }
            let grant = DeviceGrant(rawValue: name)
            if !grants.contains(grant) { grants.append(grant) }
        }
        return .success(grants)
    }
}

extension ControlPairingRequest {
    init(_ request: HydrangeaInboundPairingRequest) {
        self.init(
            requestID: request.requestID.uuidString, deviceID: request.deviceID,
            label: request.label,
            staticPublicKey: request.staticPublicKey.map { $0.map { String(format: "%02x", $0) }.joined() },
            requestedAt: request.requestedAt, deadline: request.deadline,
            kind: request.kind,
            requestedGrants: request.requestedGrants.isEmpty ? nil : request.requestedGrants)
    }
}

extension ControlPairedDevice {
    init(_ device: HydrangeaPairedDevice) {
        self.init(
            deviceID: device.deviceID, label: device.label, kind: device.kind, scope: device.scope,
            pairedAt: device.pairedAt, lastSeenAt: device.lastSeenAt,
            trust: device.isGuest ? (device.trust ?? .guest) : nil,
            grants: device.isGuest ? device.grant?.grants : nil)
    }
}
