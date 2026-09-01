import Foundation
import HydrangeaProtocol
import HydrangeaMesh

/// A serializable view of the currently armed one-time pairing secret.
public struct HydrangeaPairingWindow: Codable, Sendable, Equatable {
    public let id: UUID
    public let qrString: String
    public let openedAt: Date

    public init(id: UUID, qrString: String, openedAt: Date) {
        self.id = id
        self.qrString = qrString
        self.openedAt = openedAt
    }
}

/// A Mac pairing decision presented to the host app. `requestID`, not `deviceID`, is the local
/// correlation key so a stale answer cannot approve a later request from the same device.
public struct HydrangeaInboundPairingRequest: Codable, Sendable, Equatable {
    public let requestID: UUID
    public let deviceID: String
    public let label: String
    /// The static key authenticated by the in-flight Noise handshake. `deviceID` is still a
    /// plaintext preamble claim on a first pairing, so approval UIs must derive the fingerprint
    /// they display from this key rather than trusting that claim.
    public let staticPublicKey: Data?
    public let requestedAt: Date
    public let deadline: Date

    public init(
        requestID: UUID,
        deviceID: String,
        label: String,
        staticPublicKey: Data? = nil,
        requestedAt: Date,
        deadline: Date
    ) {
        self.requestID = requestID
        self.deviceID = deviceID
        self.label = label
        self.staticPublicKey = staticPublicKey
        self.requestedAt = requestedAt
        self.deadline = deadline
    }
}

/// The host app's answer to one inbound pairing request.
public struct HydrangeaInboundPairingResponse: Codable, Sendable, Equatable {
    public let requestID: UUID
    public let approved: Bool

    public init(requestID: UUID, approved: Bool) {
        self.requestID = requestID
        self.approved = approved
    }
}

/// Why an inbound confirmation ceased to be actionable.
public enum HydrangeaInboundPairingCloseReason: String, Codable, Sendable, Equatable, CaseIterable {
    case approved
    case declined
    case timedOut
    case pairingWindowClosed
    case serverRestarted
    case serverStopped
    case superseded
}

/// The public, serializable paired-device projection. It deliberately mirrors the durable fields
/// of the mesh-internal `PairedDevice` without exposing that store model as SDK vocabulary.
public struct HydrangeaPairedDevice: Codable, Sendable, Equatable {
    public let deviceID: String
    public let label: String
    public let staticPublicKey: Data
    public let scope: DeviceScope
    public let pushToken: String?
    public let pairedAt: Date
    public let lastSeenAt: Date?
    public let kind: PeerKind
    public let capabilities: PeerCapabilities
    public let addresses: PeerAddresses?
    public let relayMembershipToken: String?
    public let relayURL: String?
    /// What this peer's handshakes have said about its Hydrangea wire readiness (SDK design
    /// §7.1.1, §7.4 steps 2/5) — the projection of `PairedDevice.wireObservation`, and the raw
    /// per-device evidence `HydrangeaFleetGateSummary` aggregates.
    public let wireObservation: PeerWireObservation?

    public init(
        deviceID: String,
        label: String,
        staticPublicKey: Data,
        scope: DeviceScope,
        pushToken: String? = nil,
        pairedAt: Date,
        lastSeenAt: Date? = nil,
        kind: PeerKind,
        capabilities: PeerCapabilities,
        addresses: PeerAddresses? = nil,
        relayMembershipToken: String? = nil,
        relayURL: String? = nil,
        // Deliberately **no default**. The sibling overlay in `HydrangeaServerBridgeAdapter`
        // showed how a forgotten fleet-gate field compiles clean and silently reports `false`;
        // requiring it here turns that hazard into a build error at every construction site.
        wireObservation: PeerWireObservation?
    ) {
        self.deviceID = deviceID
        self.label = label
        self.staticPublicKey = staticPublicKey
        self.scope = scope
        self.pushToken = pushToken
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.kind = kind
        self.capabilities = capabilities
        self.addresses = addresses
        self.relayMembershipToken = relayMembershipToken
        self.relayURL = relayURL
        self.wireObservation = wireObservation
    }
}

struct HydrangeaPairingHints: Sendable {
    struct Failure: Sendable, Equatable {
        enum Reason: Sendable, Equatable {
            case absentLAN
            case absentTailnet
            case relayMintFailed
            case incompleteRelay
        }

        let transport: ListenerTransport
        let reason: Reason
        let message: String
    }

    let attemptedTransports: Set<ListenerTransport>
    let lanHost: String?
    let lanPort: UInt16?
    let lanCandidates: [WireLANEndpoint]?
    let transport: SyncTransportHint?
    let tailnetHost: String?
    let tailnetPort: UInt16?
    let relay: WireRelayMembership?
    let failures: [Failure]

    var hasUsableCandidate: Bool {
        let lanComplete = lanHost?.isEmpty == false && lanPort.map { $0 > 0 } == true
        let tailnetComplete = tailnetHost?.isEmpty == false && tailnetPort.map { $0 > 0 } == true
        let relayComplete = relay?.roomID.isEmpty == false && relay?.token.isEmpty == false
        return lanComplete || tailnetComplete || relayComplete
    }
}

final class HydrangeaPendingInboundPairing: @unchecked Sendable {
    let generationID: UInt64
    let request: HydrangeaInboundPairingRequest
    let continuation: CheckedContinuation<Bool, Never>
    var timeoutTask: Task<Void, Never>?

    init(
        generationID: UInt64,
        request: HydrangeaInboundPairingRequest,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        self.generationID = generationID
        self.request = request
        self.continuation = continuation
    }
}

public enum HydrangeaPairingWindowError: Error, LocalizedError, Sendable, Equatable {
    case noUsableCandidates

    public var errorDescription: String? {
        switch self {
        case .noUsableCandidates:
            "No reachable connection method is available. Check LAN, Tailnet, or Relay and retry."
        }
    }
}

enum HydrangeaNodeOperationError: Error, Sendable {
    case serverUnavailable
    case superseded
}

extension HydrangeaNode {
    func openServerPairingWindow(
        expectedGenerationID: UInt64? = nil
    ) async throws -> HydrangeaPairingWindow {
        guard let committed = currentCommittedServer(
            expectedGenerationID: expectedGenerationID)
        else {
            throw HydrangeaNodeOperationError.serverUnavailable
        }
        let hints = await committed.transports.pairingHints(
            identityHostID: committed.identity.hostID)
        guard currentCommittedServer(
            expectedGenerationID: committed.generationID) != nil
        else {
            throw HydrangeaNodeOperationError.superseded
        }
        guard hints.hasUsableCandidate else {
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing window unavailable; "
                    + hints.failures.map { failure in
                        "\(failure.transport.rawValue): \(failure.message)"
                    }.joined(separator: "; "),
                at: serverDependencies.clock.now())
            throw HydrangeaPairingWindowError.noUsableCandidates
        }
        // A replacement is transactional at the viability boundary: until fresh hints can
        // produce a usable code, retain the projected window and its still-active host secret.
        if pairingWindowSnapshot != nil {
            await closePairingState(reason: .superseded, cancelHostSecret: true)
        }
        guard currentCommittedServer(
            expectedGenerationID: committed.generationID) != nil
        else {
            throw HydrangeaNodeOperationError.superseded
        }
        if !hints.failures.isEmpty {
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing window degraded; "
                    + hints.failures.map { failure in
                        "\(failure.transport.rawValue): \(failure.message)"
                    }.joined(separator: "; "),
                at: serverDependencies.clock.now())
        }
        let payload = await committed.host.beginPairing(
            lanHost: hints.lanHost,
            lanPort: hints.lanPort,
            lanCandidates: hints.lanCandidates,
            transport: hints.transport,
            tailnetHost: hints.tailnetHost,
            tailnetPort: hints.tailnetPort,
            relay: hints.relay)
        let qrString: String
        do {
            qrString = try payload.qrString()
        } catch {
            await committed.host.cancelPairing()
            throw error
        }
        guard currentCommittedServer(
            expectedGenerationID: committed.generationID) != nil
        else {
            await committed.host.cancelPairing()
            throw HydrangeaNodeOperationError.superseded
        }

        let window = HydrangeaPairingWindow(
            id: UUID(),
            qrString: qrString,
            openedAt: serverDependencies.clock.now())
        pairingWindowSnapshot = window
        pairingWindowGenerationID = committed.generationID
        eventsContinuation.yield(.pairingWindowChanged(window))
        await publishCurrentServerDiagnostics()
        return window
    }

    func requestInboundPairing(
        generationID: UInt64,
        deviceID: String,
        label: String,
        staticPublicKey: Data
    ) async -> MacPairingApprovalOutcome {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return .declined
        }
        if configuration.inboundPairingPolicy == .autoApprove { return .approved }
        guard pendingInboundPairing == nil else { return .busy }
        guard pairingWindowSnapshot != nil,
              pairingWindowGenerationID == generationID
        else { return .declined }

        let requestedAt = serverDependencies.clock.now()
        let request = HydrangeaInboundPairingRequest(
            requestID: UUID(),
            deviceID: deviceID,
            label: label,
            staticPublicKey: staticPublicKey,
            requestedAt: requestedAt,
            deadline: requestedAt.addingTimeInterval(120))
        let clock = serverDependencies.clock
        let approved: Bool = await withCheckedContinuation { continuation in
            let pending = HydrangeaPendingInboundPairing(
                generationID: generationID,
                request: request,
                continuation: continuation)
            pendingInboundPairing = pending
            eventsContinuation.yield(.inboundPairingRequested(request))
            pending.timeoutTask = Task { [weak self, weak pending] in
                do { try await clock.sleep(.seconds(120)) }
                catch { return }
                guard let self, let pending else { return }
                await self.timeoutInboundPairing(
                    requestID: pending.request.requestID,
                    generationID: pending.generationID)
            }
            // Control scope: an observation-only host is never handed the trust decision.
            if let control = delegates.hostControl {
                Task { [control] in
                    await control.inboundPairingConfirmationRequested(request)
                }
            }
        }
        return approved ? .approved : .declined
    }

    func timeoutInboundPairing(requestID: UUID, generationID: UInt64) async {
        guard pendingInboundPairing?.request.requestID == requestID,
              pendingInboundPairing?.generationID == generationID
        else { return }
        await resolveInboundPairing(approved: false, reason: .timedOut)
    }

    func respondToInboundPairing(
        generationID: UInt64,
        deviceID: String,
        requestID: UUID?,
        approved: Bool
    ) async {
        guard let requestID,
              pendingInboundPairing?.generationID == generationID,
              pendingInboundPairing?.request.requestID == requestID,
              pendingInboundPairing?.request.deviceID == deviceID
        else { return }
        await resolveInboundPairing(
            approved: approved,
            reason: approved ? .approved : .declined)
    }

    func resolveInboundPairing(
        approved: Bool,
        reason: HydrangeaInboundPairingCloseReason
    ) async {
        guard let pending = pendingInboundPairing else { return }
        pendingInboundPairing = nil
        pending.timeoutTask?.cancel()
        pending.continuation.resume(returning: approved)
        eventsContinuation.yield(.inboundPairingClosed(
            requestID: pending.request.requestID,
            reason: reason))
        await delegates.hostControl?.inboundPairingConfirmationClosed(
            requestID: pending.request.requestID,
            reason: reason)
    }

    func closePairingState(
        reason: HydrangeaInboundPairingCloseReason,
        cancelHostSecret: Bool
    ) async {
        let host = committedServer?.host
        let pending = pendingInboundPairing
        pendingInboundPairing = nil
        pending?.timeoutTask?.cancel()
        let hadWindow = pairingWindowSnapshot != nil
        pairingWindowSnapshot = nil
        pairingWindowGenerationID = nil

        if cancelHostSecret { await host?.cancelPairing() }
        if let pending {
            pending.continuation.resume(returning: false)
            eventsContinuation.yield(.inboundPairingClosed(
                requestID: pending.request.requestID,
                reason: reason))
            await delegates.hostControl?.inboundPairingConfirmationClosed(
                requestID: pending.request.requestID,
                reason: reason)
        }
        if hadWindow {
            eventsContinuation.yield(.pairingWindowChanged(nil))
            await publishCurrentServerDiagnostics()
        }
    }

    func refreshPairedDevices(expectedGenerationID: UInt64? = nil) async {
        guard let committed = currentCommittedServer(
            expectedGenerationID: expectedGenerationID)
        else { return }
        let devices = (await committed.host.pairedDevices())
            .map(HydrangeaPairedDevice.init)
            .sorted { $0.pairedAt < $1.pairedAt }
        guard currentCommittedServer(
            expectedGenerationID: committed.generationID) != nil
        else { return }
        let changed = devices != pairedDeviceSnapshot
        pairedDeviceSnapshot = devices
        await publishCurrentServerDiagnostics()
        if changed { eventsContinuation.yield(.pairedDevicesChanged(devices)) }
        await serverDependencies.migrationHook.nodePairedDevicesChanged(devices)
    }

    func localAddresses(generationID: UInt64) async -> PeerAddresses? {
        guard let committedServer = currentCommittedServer(
            expectedGenerationID: generationID)
        else { return nil }
        return await committedServer.transports.localAddresses(
            identityHostID: committedServer.identity.hostID)
    }

    func peerSummaries(generationID: UInt64) async -> [PeerSummary] {
        guard let committedServer = currentCommittedServer(
            expectedGenerationID: generationID)
        else { return [] }
        async let inbound = committedServer.host.connectedDeviceIDs()
        let onlineInbound = await inbound
        let outboundOnline = Set(
            peerSnapshot?.peers.filter(\.connected).map(\.deviceID) ?? [])
        return (await committedServer.store.all())
            .sorted { $0.pairedAt < $1.pairedAt }
            .map { device in
                PeerSummary(
                    deviceID: device.deviceID,
                    label: device.label,
                    kind: device.kind,
                    capabilities: device.capabilities,
                    online: onlineInbound.contains(device.deviceID)
                        || outboundOnline.contains(device.deviceID),
                    lastSeenAt: device.lastSeenAt)
            }
    }
}

private extension HydrangeaPairedDevice {
    init(_ device: PairedDevice) {
        self.init(
            deviceID: device.deviceID,
            label: device.label,
            staticPublicKey: device.staticPublicKey,
            scope: device.scope,
            pushToken: device.pushToken,
            pairedAt: device.pairedAt,
            lastSeenAt: device.lastSeenAt,
            kind: device.kind,
            capabilities: device.capabilities,
            addresses: device.addresses,
            relayMembershipToken: device.relayMembershipToken,
            relayURL: device.relayURL,
            wireObservation: device.wireObservation)
    }
}
