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
    /// The kind the asking device declares: a claim to show as one, never a right. `.mac` for every
    /// request that predates guests, and left out of the encoding when it is `.mac`.
    public let kind: PeerKind
    /// The rights the device asked for in its pairing `Hello` (tenancy plan §4); empty when it
    /// asked for none. The accepting user may grant fewer. Left out of the encoding when empty.
    public let requestedGrants: [DeviceGrant]

    public init(
        requestID: UUID,
        deviceID: String,
        label: String,
        staticPublicKey: Data? = nil,
        requestedAt: Date,
        deadline: Date,
        kind: PeerKind = .mac,
        requestedGrants: [DeviceGrant] = []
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

    private enum CodingKeys: String, CodingKey {
        case requestID, deviceID, label, staticPublicKey, requestedAt, deadline
        case kind, requestedGrants
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            requestID: try c.decode(UUID.self, forKey: .requestID),
            deviceID: try c.decode(String.self, forKey: .deviceID),
            label: try c.decode(String.self, forKey: .label),
            staticPublicKey: try c.decodeIfPresent(Data.self, forKey: .staticPublicKey),
            requestedAt: try c.decode(Date.self, forKey: .requestedAt),
            deadline: try c.decode(Date.self, forKey: .deadline),
            kind: try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? .mac,
            requestedGrants: try c.decodeIfPresent(
                [DeviceGrant].self, forKey: .requestedGrants) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requestID, forKey: .requestID)
        try c.encode(deviceID, forKey: .deviceID)
        try c.encode(label, forKey: .label)
        try c.encodeIfPresent(staticPublicKey, forKey: .staticPublicKey)
        try c.encode(requestedAt, forKey: .requestedAt)
        try c.encode(deadline, forKey: .deadline)
        if kind != .mac { try c.encode(kind, forKey: .kind) }
        if !requestedGrants.isEmpty { try c.encode(requestedGrants, forKey: .requestedGrants) }
    }
}

/// The host app's answer to one inbound pairing request.
public struct HydrangeaInboundPairingResponse: Codable, Sendable, Equatable {
    public let requestID: UUID
    public let approved: Bool
    /// `.guest` pins the device as a guest holding `guestTerms`; nil (or `.member`) pins it as one
    /// of the owner's own, exactly as an approval always did. Ignored when `approved` is false.
    public let trust: DeviceTrust?
    /// The rights to sign into the guest's grant. Meaningful only with `trust == .guest`; a guest
    /// approved with no terms gets an empty grant (the lowest floor, no rights).
    public let guestTerms: GuestGrantTerms?

    public init(requestID: UUID, approved: Bool) {
        self.requestID = requestID
        self.approved = approved
        self.trust = nil
        self.guestTerms = nil
    }

    /// An answer that also chooses member or guest for the asking device.
    public init(
        requestID: UUID,
        approved: Bool,
        trust: DeviceTrust?,
        guestTerms: GuestGrantTerms? = nil
    ) {
        self.requestID = requestID
        self.approved = approved
        self.trust = trust
        self.guestTerms = guestTerms
    }
}

/// Why `HydrangeaNode.updateGuestGrant` refused.
public enum HydrangeaGuestGrantError: Error, Sendable, Equatable {
    /// The node's server is not running.
    case serverUnavailable
    /// Only a member Mac signs grants; this node's kind is not `mac`.
    case notAMemberMac
    /// The device is not paired here as a guest.
    case notAPairedGuest
    /// The grant could not be signed (it exceeds a cap).
    case signingFailed(String)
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
    /// `.guest` for a guest pin; nil for a member (left out of the encoding, so a mesh without
    /// guests encodes exactly as before).
    public let trust: DeviceTrust?
    /// A guest's signed grant; nil for a member and for a guest awaiting confirmation.
    public let grant: GuestGrant?

    /// Whether this pin is a guest: its rights are its grant, whatever kind it declares.
    public var isGuest: Bool { DeviceTrust.resolved(trust).isGuest }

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
        wireObservation: PeerWireObservation?,
        trust: DeviceTrust? = nil,
        grant: GuestGrant? = nil
    ) {
        self.trust = trust
        self.grant = grant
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

/// How one inbound pairing request ended: the user's answer, before a grant is signed.
enum HydrangeaInboundPairingResolution: Sendable, Equatable {
    case declined
    case member
    case guest(GuestGrantTerms)
}

final class HydrangeaPendingInboundPairing: @unchecked Sendable {
    let generationID: UInt64
    let request: HydrangeaInboundPairingRequest
    let continuation: CheckedContinuation<HydrangeaInboundPairingResolution, Never>
    var timeoutTask: Task<Void, Never>?

    init(
        generationID: UInt64,
        request: HydrangeaInboundPairingRequest,
        continuation: CheckedContinuation<HydrangeaInboundPairingResolution, Never>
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

    /// The Mac promotion path (`SyncHostBridge.approveMacPairing`): a member decision only. A
    /// guest answer cannot be honored here (there is no grant to carry), so it fails closed.
    ///
    /// `ConnectionHandler.helloWelcome` asks here only when a device it already pins reconnects
    /// declaring a kind that owns sessions or is `headless` (tenancy plan T3-15: any change of a pin's
    /// kind to `mac` asks a person). An auto-approving node therefore never answers it: that would
    /// make a compromised runner, or any paired device, a Mac with nobody asked. It declines, as if
    /// the person had said no. A first pairing, whatever kind the joiner declares, does not come
    /// here: it goes through `requestInboundPairing`, where auto-approve with a live code stays automatic.
    func requestInboundMacApproval(
        generationID: UInt64,
        deviceID: String,
        label: String,
        staticPublicKey: Data
    ) async -> MacPairingApprovalOutcome {
        if configuration.inboundPairingPolicy == .autoApprove,
           let server = currentCommittedServer(expectedGenerationID: generationID),
           let pin = await server.store.device(deviceID)
        {
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing: promotion of \(deviceID.prefix(8)) declined: pinned as "
                    + "\(pin.kind.rawValue), reconnects declaring another kind; auto-approve does "
                    + "not promote a device to a Mac; a person must approve it on a Mac, or the "
                    + "device must be re-paired",
                at: serverDependencies.clock.now())
            return .declined
        }
        switch await requestInboundPairing(
            generationID: generationID,
            deviceID: deviceID,
            label: label,
            staticPublicKey: staticPublicKey)
        {
        case .member: return .approved
        case .busy: return .busy
        case .declined, .guest: return .declined
        }
    }

    /// One inbound first pairing that needs the user's decision (a Mac, or a `headless` device).
    /// On a guest answer this node signs a `GuestGrant` at revision 1 with its own identity, and
    /// only when its own kind is `mac`: grants are signed by member Macs only, so any other node
    /// declines a guest answer rather than issue one.
    func requestInboundPairing(
        generationID: UInt64,
        deviceID: String,
        label: String,
        staticPublicKey: Data,
        kind: PeerKind = .mac,
        requestedGrants: [DeviceGrant] = []
    ) async -> InboundPairingDecision {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return .declined
        }
        // An auto-approving node pins as a member, which a device that asked for guest rights
        // never asked for: those requests still go to the user.
        if configuration.inboundPairingPolicy == .autoApprove, requestedGrants.isEmpty {
            return .member
        }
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
            deadline: requestedAt.addingTimeInterval(120),
            kind: kind,
            requestedGrants: requestedGrants)
        let clock = serverDependencies.clock
        let resolution: HydrangeaInboundPairingResolution = await withCheckedContinuation { continuation in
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
        switch resolution {
        case .declined:
            return .declined
        case .member:
            return .member
        case .guest(let terms):
            return signGuestPairing(
                generationID: generationID, deviceID: deviceID, terms: terms)
        }
    }

    /// Signs the revision-1 grant for a device the user approved as a guest, with this node's
    /// identity. Declines (and logs) when this node is not a member Mac or the signing fails.
    private func signGuestPairing(
        generationID: UInt64,
        deviceID: String,
        terms: GuestGrantTerms
    ) -> InboundPairingDecision {
        guard let server = currentCommittedServer(expectedGenerationID: generationID) else {
            return .declined
        }
        let now = serverDependencies.clock.now()
        guard server.configuration.selfKind == .mac else {
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing: guest grant for \(deviceID.prefix(8)) refused: "
                    + "this node is not a member mac",
                at: now)
            return .declined
        }
        do {
            let grant = try GuestGrant.issue(
                to: deviceID,
                terms: terms,
                revision: 1,
                grantedAtMilliseconds: Self.milliseconds(now),
                by: server.identity)
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing: \(deviceID.prefix(8)) approved as guest r1 "
                    + "(\(grant.grants.map(\.rawValue).joined(separator: ",")))",
                at: now)
            return .guest(grant)
        } catch {
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing: guest grant for \(deviceID.prefix(8)) not signed: \(error)",
                at: now)
            return .declined
        }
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
              let pending = pendingInboundPairing,
              pending.generationID == generationID,
              pending.request.requestID == requestID,
              pending.request.deviceID == deviceID
        else { return }
        // T3-2 (kept by T3-7): a phone answers only a joiner that declares `mac` and requests no
        // grants. `WireMacPairRequest` carries no kind, so a phone would show any other joiner as a
        // Mac; such an answer is ignored and the request stays pending for the Mac's sheet (G7).
        let request = pending.request
        guard request.kind == .mac, request.requestedGrants.isEmpty else {
            let grants = request.requestedGrants.isEmpty ? "" : " and requests grants"
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing: phone answer for \(deviceID.prefix(8)) ignored: "
                    + "joiner declares \(request.kind.rawValue)\(grants)",
                at: serverDependencies.clock.now())
            return
        }
        diagnosticsLog.append(
            subsystem: .server,
            message: approved
                ? "pairing: \(deviceID.prefix(8)) answered as member "
                    + "(declared \(request.kind.rawValue))"
                : "pairing: \(deviceID.prefix(8)) answered: declined",
            at: serverDependencies.clock.now())
        await resolveInboundPairing(
            approved: approved,
            reason: approved ? .approved : .declined)
    }

    func resolveInboundPairing(
        approved: Bool,
        reason: HydrangeaInboundPairingCloseReason
    ) async {
        await resolveInboundPairing(
            resolution: approved ? .member : .declined,
            reason: reason)
    }

    func resolveInboundPairing(
        resolution: HydrangeaInboundPairingResolution,
        reason: HydrangeaInboundPairingCloseReason
    ) async {
        guard let pending = pendingInboundPairing else { return }
        pendingInboundPairing = nil
        pending.timeoutTask?.cancel()
        pending.continuation.resume(returning: resolution)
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
            pending.continuation.resume(returning: .declined)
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
        // T3 (tenancy plan §7.1.2 table F): every store change (a revoke, a grant edit, both
        // roster merges, a leave) reaches this funnel, so it is where live connections are
        // reauthorized. Only when the set of (device, trust, grant revision) moved: the snapshot
        // also carries `lastSeenAt`, which every hello and address update moves.
        let authority: ([HydrangeaPairedDevice]) -> Set<String> = { pins in
            Set(pins.map { pin in
                "\(pin.deviceID)|\(pin.isGuest ? "guest" : "member")|r\(pin.grant?.revision ?? 0)"
            })
        }
        let authorityChanged = authority(devices) != authority(pairedDeviceSnapshot)
        pairedDeviceSnapshot = devices
        if authorityChanged { await committed.host.reauthorizeGuests() }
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
        // Bridged direct (plan §3.2): which peers this node reaches over its own non-relay,
        // non-bridged session, i.e. could bridge a client to. Only while this node bridges.
        var bridgeable: [String: SyncTransportHint] = [:]
        if committedServer.configuration.transports.directPathEnabled, BridgePathSetting.enabled() {
            for peer in peerSnapshot?.peers ?? [] where peer.connected {
                guard let transport = peer.transport, transport != .relay else { continue }
                if transport == .direct, peer.directOutcome?.result == .bridged { continue }
                bridgeable[peer.deviceID] = transport
            }
        }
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
                    lastSeenAt: device.lastSeenAt,
                    bridgeTransport: bridgeable[device.deviceID])
            }
    }
}

extension HydrangeaInboundPairingResponse {
    /// The decision this answer carries. A decline wins over everything else; `.guest` with no
    /// terms is an empty grant, and an unknown trust value counts as a guest (it fails closed).
    var resolution: HydrangeaInboundPairingResolution {
        guard approved else { return .declined }
        guard DeviceTrust.resolved(trust).isGuest else { return .member }
        return .guest(guestTerms ?? GuestGrantTerms(grants: []))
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
            wireObservation: device.wireObservation,
            trust: device.isGuest ? (device.trust ?? .guest) : nil,
            grant: device.isGuest ? device.grant : nil)
    }
}
