import Foundation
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
public final class HydrangeadControlEndpoint: @unchecked Sendable {
    private weak var daemon: HydrangeadDaemon?
    private let lock = NSLock()
    private var listener: HydrangeadControlListener?

    init(daemon: HydrangeadDaemon) {
        self.daemon = daemon
    }

    func start(
        path: String, authorizer: HydrangeadControlAuthorizer,
        credentials: any HydrangeadPeerCredentialSource, group: UInt32?
    ) throws {
        let listener = HydrangeadControlListener(
            path: path, credentials: credentials, admit: { authorizer.grant($0) },
            refused: { peer in
                let who = peer.map { "uid \($0.uid) gid \($0.gid) pid \($0.pid.map(String.init) ?? "?")" }
                    ?? "an unidentified peer"
                FileHandle.standardError.write(Data("hydrangead: control: refused \(who)\n".utf8))
            },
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
            let reply = await self.answer(frame.request, peer: connection.controlPeer)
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
        guard let daemon else {
            connection.sendAndClose(
                ControlReplyFrame(
                    id: frame.id,
                    reply: .error(ControlError(code: .failed, message: "the daemon is stopping"))))
            return nil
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
                        peer: connection.controlPeer))))
        return version
    }

    // MARK: Verbs

    func answer(_ request: ControlRequest, peer: ControlPeer) async -> ControlReply {
        guard let daemon else {
            return .error(ControlError(code: .failed, message: "the daemon is stopping"))
        }
        do {
            return try await route(request, daemon: daemon, peer: peer)
        } catch let error as ControlError {
            return .error(error)
        } catch {
            return .error(ControlError(code: .failed, message: String(describing: error)))
        }
    }

    private func route(_ request: ControlRequest, daemon: HydrangeadDaemon, peer: ControlPeer)
        async throws -> ControlReply
    {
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
            let lease = try await daemon.leaseForClient(session: open.sessionID, backend: open.backend)
            return .lease(
                ControlLease(
                    lease: ToolEndpointLeaseCoding.encode(lease),
                    socketPath: daemon.configuration.toolSocketPath))
        case .leaseRelease(let release):
            return .leaseReleased(
                ControlLeaseReleased(released: await daemon.releaseClientLease(token: release.token)))
        case .approvals:
            return .approvals(ControlApprovals(approvals: await daemon.brokers.outstanding()))
        case .approvalResolve(let resolve):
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
            let window = try await daemon.requireNode().openPairingWindowForControl()
            return .pairingWindow(window)
        case .pairingClose(let close):
            guard let id = UUID(uuidString: close.windowID) else {
                throw ControlError(code: .invalidRequest, message: "not a window id: \(close.windowID)")
            }
            try await daemon.requireNode().closePairingWindow(id: id)
            return .done
        case .pairingRequests:
            return .pairingRequests(
                ControlPairingRequests(requests: await daemon.pairing.all().map(ControlPairingRequest.init)))
        case .pairingRespond(let respond):
            guard let id = UUID(uuidString: respond.requestID) else {
                throw ControlError(
                    code: .invalidRequest, message: "not a request id: \(respond.requestID)")
            }
            let node = try daemon.requireNode()
            let settled = await daemon.pairing.remove(id)
            await node.respondToInboundPairing(
                HydrangeaInboundPairingResponse(requestID: id, approved: respond.approve))
            return .pairingResponded(ControlPairingResponded(settled: settled))
        case .pairingJoin(let join):
            let peer = try await daemon.requireNode().joinMeshForControl(code: join.code)
            return .pairingJoined(ControlPairingJoined(peer: peer))
        case .pairedDevices:
            let devices = try await daemon.requireNode().pairedDevices()
            return .pairedDevices(ControlPairedDevices(devices: devices.map(ControlPairedDevice.init)))
        case .pairedDeviceRevoke(let revoke):
            let revoked = try await daemon.requireNode().revokePairedDevice(id: revoke.deviceID)
            return .pairedDeviceRevoked(ControlDeviceRevoked(revoked: revoked))
        case .sessions:
            return .sessions(ControlSessions(sessions: await daemon.sessionController.list()))
        case .sessionStart(let start):
            let id = try await daemon.sessionController.start(start)
            return .sessionStarted(ControlSessionStarted(sessionID: id))
        case .sessionInput(let input):
            try await daemon.sessionController.send(input.sessionID, input.input)
            return .inputAccepted
        case .sessionStop(let stop):
            return .sessionStopped(
                ControlSessionStopped(stopped: await daemon.sessionController.stop(stop.sessionID)))
        case .sessionEvents(let read):
            return .sessionEvents(try await daemon.sessionController.events(read))
        case .unknown(let tag):
            throw ControlError(code: .unknownVerb, message: "this daemon does not serve \(tag)")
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

    func joinMeshForControl(code: String) async throws -> ControlMeshPeer {
        do {
            let peer = try await joinMesh(with: code)
            return ControlMeshPeer(
                deviceID: peer.deviceID, label: peer.label, kind: peer.kind,
                connected: peer.connected, grantedScope: peer.grantedScope)
        } catch HydrangeaRemoteRequestError.meshOffline {
            throw ControlError(code: .nodeUnavailable, message: "the node's mesh client is offline")
        } catch {
            throw ControlError(code: .pairingFailed, message: String(describing: error))
        }
    }
}

extension ControlPairingRequest {
    init(_ request: HydrangeaInboundPairingRequest) {
        self.init(
            requestID: request.requestID.uuidString, deviceID: request.deviceID,
            label: request.label,
            staticPublicKey: request.staticPublicKey.map { $0.map { String(format: "%02x", $0) }.joined() },
            requestedAt: request.requestedAt, deadline: request.deadline)
    }
}

extension ControlPairedDevice {
    init(_ device: HydrangeaPairedDevice) {
        self.init(
            deviceID: device.deviceID, label: device.label, kind: device.kind, scope: device.scope,
            pairedAt: device.pairedAt, lastSeenAt: device.lastSeenAt)
    }
}
