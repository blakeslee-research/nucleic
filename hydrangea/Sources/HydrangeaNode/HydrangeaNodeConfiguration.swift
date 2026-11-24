import Foundation
import HydrangeaProtocol
import HydrangeaTransfer
import HydrangeaWorkspaces

/// The inbound trust decision applied before a newly presented Mac joins the mesh.
public enum InboundPairingPolicy: String, Codable, Sendable, Equatable, CaseIterable {
    case requireApproval
    case autoApprove
}

/// The serializable subset of `PushRelayConfig` accepted by the public node facade.
public struct PushRelayConfiguration: Codable, Sendable, Equatable {
    public var baseURL: URL
    public var apnsEnvironment: String

    public init(baseURL: URL, apnsEnvironment: String = "production") {
        self.baseURL = baseURL
        self.apnsEnvironment = apnsEnvironment
    }
}

/// Inbound transports that can own a listener. Direct paths upgrade relay traffic at runtime
/// and therefore remain a separate policy bit rather than a listener case.
public enum ListenerTransport: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case lan
    case tailnet
    case relay
}

/// Where the LAN listener binds and which addresses the node publishes for it (pairing payload,
/// `PeerAddresses`, rendezvous). Every field is optional; an unset field keeps the default. Meant
/// for a headless host whose interfaces do not say how peers reach it (a daemon behind a forward,
/// a container, a loopback-only test).
public struct LANListenerConfiguration: Codable, Sendable, Equatable {
    /// The one address to bind. Nil binds every interface. Honoured where the LAN listener is
    /// NIO (no Network.framework); a Network.framework listener always binds every interface.
    public var bindHost: String?
    /// The port to bind, strictly: a busy port fails the LAN transport instead of moving to
    /// another. Zero asks for an ephemeral port. Nil keeps the channel-stable port ladder.
    public var port: UInt16?
    /// The hosts published for this listener, in preference order, instead of the interface
    /// scan. Nil or empty keeps the scan.
    public var advertisedHosts: [String]?
    /// The Bonjour instance name to advertise (additive, node tenancy T0). Nil lets the system
    /// name the service after the computer, as before. Honoured where the LAN listener is
    /// Network.framework; NIO advertises nothing. Discovery matches peers by the TXT record's key
    /// fingerprint, never by this name.
    public var serviceName: String?

    public init(
        bindHost: String? = nil, port: UInt16? = nil, advertisedHosts: [String]? = nil,
        serviceName: String? = nil
    ) {
        self.bindHost = bindHost
        self.port = port
        self.advertisedHosts = advertisedHosts
        self.serviceName = serviceName
    }
}

/// The complete desired inbound transport value. Callers replace this atomically through
/// `HydrangeaNode.restartTransports(_:)`; the node never reads ambient settings.
public struct TransportSelection: Codable, Sendable, Equatable {
    public var enabled: Set<ListenerTransport>
    public var directPathEnabled: Bool
    public var relayBaseURL: URL?
    public var pushRelay: PushRelayConfiguration?
    /// Additive (2026-10-16): nil keeps the LAN listener's defaults and is never encoded.
    public var lanListener: LANListenerConfiguration?

    public init(
        enabled: Set<ListenerTransport>,
        directPathEnabled: Bool,
        relayBaseURL: URL? = nil,
        pushRelay: PushRelayConfiguration? = nil,
        lanListener: LANListenerConfiguration? = nil
    ) {
        self.enabled = enabled
        self.directPathEnabled = directPathEnabled
        self.relayBaseURL = relayBaseURL
        self.pushRelay = pushRelay
        self.lanListener = lanListener
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, directPathEnabled, relayBaseURL, pushRelay, lanListener
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = Set(try container.decode([ListenerTransport].self, forKey: .enabled))
        self.directPathEnabled = try container.decode(Bool.self, forKey: .directPathEnabled)
        self.relayBaseURL = try container.decodeIfPresent(URL.self, forKey: .relayBaseURL)
        self.pushRelay = try container.decodeIfPresent(
            PushRelayConfiguration.self, forKey: .pushRelay)
        self.lanListener = try container.decodeIfPresent(
            LANListenerConfiguration.self, forKey: .lanListener)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ListenerTransport.allCases.filter(enabled.contains), forKey: .enabled)
        try container.encode(directPathEnabled, forKey: .directPathEnabled)
        try container.encodeIfPresent(relayBaseURL, forKey: .relayBaseURL)
        try container.encodeIfPresent(pushRelay, forKey: .pushRelay)
        try container.encodeIfPresent(lanListener, forKey: .lanListener)
    }
}

public extension HydrangeaNode {
    /// The participation profile for this node. Profile deliberately governs dispatch only;
    /// every other optional delegate keeps its existing fail-closed behavior.
    enum Profile: String, Codable, Sendable, CaseIterable {
        case full
        case phone
        case headless
    }

    /// Value-shaped node configuration. Ambient escrow/provider wiring stays behind internal
    /// seams; only the durability data root crosses the public facade.
    struct Configuration: Codable, Sendable, Equatable {
        public var hostName: String
        public var selfKind: PeerKind
        public var releaseChannel: ReleaseChannel?
        public var transports: TransportSelection
        public var inboundPairingPolicy: InboundPairingPolicy
        public var durabilityStoreRoot: URL
        public var profile: Profile
        /// Automatic failover is opt-in per project; the default is omitted when encoded.
        public var resuscitationPolicy: HydrangeaResuscitationPolicy
        /// Drills (docs/AGENT_EVACUATION.md R19, I6). Nil, the default, leaves the node with no
        /// drill seam at all; Nucleic sets it only in `dev`-channel builds.
        public var drills: DrillOptions?
        /// The host's own location group, when it knows one (platform plan E-a): `nucleicd` passes
        /// its pool's region. A user-set group wins over it. Never derived from a network name or
        /// a location (AGENT_EVACUATION R17).
        public var failureDomainHint: String?
        /// The host does not go away on its own: the app sets it for a desktop Mac (no lid, no
        /// battery). A `.cloud` host is always on without it (AGENT_EVACUATION R8 `alwaysOn`).
        public var alwaysOnHint: Bool
        /// Low-latency detection tier thresholds (platform plan B4). Proposed defaults pending
        /// the F4 LAN measurements; omitted when encoded while they equal the defaults.
        public var subSecondDetection: HydrangeaSubSecondParameters
        /// Automatic evacuation (docs/AGENT_EVACUATION.md R4, R10, R16): `auto` (off by default
        /// until dogfooded) and the trigger thresholds. Omitted when encoded while it equals the
        /// default.
        public var evacuation: HydrangeaEvacuationPolicy
        /// The "Standby Mac" (B5 §5.4): the device that stands by for the sessions this host can
        /// see. Nil, the default, designates none and is omitted when encoded. Since B6 it pins the
        /// owner's per-session election (`standbyElection`) whenever it qualifies, and stands in
        /// for a session the election has not run for.
        public var standbyDeviceID: String? = nil
        /// The owner's per-session warm standby election (B6). On by default; omitted when encoded
        /// while it equals the default.
        public var standbyElection = HydrangeaStandbyElectionPolicy()
        /// The trace (C3, hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7–3.8): ingest, production
        /// and the legacy import. Off by default, and omitted when encoded while off. Replicating
        /// other hosts' trace chains does not depend on it.
        public var traceEnabled: Bool = false
        /// What a takeover does about the step the dead owner was in (B7): re-run it unless the
        /// trace shows network reach or a write outside the worktree. On by default; omitted when
        /// encoded while it equals the default.
        public var redoPolicy = HydrangeaRedoPolicy()
        /// The workspace classes this node lends to the mesh (C5 §3.3, hydrangea/docs/
        /// HYDRANGEA_LEASES_C5_PLAN.md). Empty, the default, serves no leases; `host` is never
        /// served. Serving also needs `Delegates.workspaceLeases`. Omitted when encoded while empty.
        public var leaseServing: Set<WorkspaceClass> = []
        /// A directory the node keeps its persistence below, in place of the per-user Application
        /// Support, user defaults and secret medium (D1 slice 7). Nil, the default, keeps those
        /// and is omitted when encoded; a headless host passes its state directory so two nodes
        /// under one user, or a node under an account with no home, do not share or lack paths.
        public var persistenceRoot: URL? = nil

        public init(
            hostName: String,
            selfKind: PeerKind,
            releaseChannel: ReleaseChannel? = nil,
            transports: TransportSelection,
            inboundPairingPolicy: InboundPairingPolicy,
            durabilityStoreRoot: URL,
            profile: Profile = .full,
            resuscitationPolicy: HydrangeaResuscitationPolicy = .init(),
            drills: DrillOptions? = nil,
            failureDomainHint: String? = nil,
            alwaysOnHint: Bool = false,
            subSecondDetection: HydrangeaSubSecondParameters = .init(),
            evacuation: HydrangeaEvacuationPolicy = .init()
        ) {
            self.hostName = hostName
            self.selfKind = selfKind
            self.releaseChannel = releaseChannel
            self.transports = transports
            self.inboundPairingPolicy = inboundPairingPolicy
            self.durabilityStoreRoot = durabilityStoreRoot
            self.profile = profile
            self.resuscitationPolicy = resuscitationPolicy
            self.drills = drills
            self.failureDomainHint = failureDomainHint
            self.alwaysOnHint = alwaysOnHint
            self.subSecondDetection = subSecondDetection
            self.evacuation = evacuation
        }

        private enum CodingKeys: String, CodingKey {
            case hostName, selfKind, releaseChannel, transports, inboundPairingPolicy
            case durabilityStoreRoot, profile, drills
            case resuscitationPolicy
            case failureDomainHint, alwaysOnHint
            case subSecondDetection
            case evacuation
            case standbyDeviceID
            case standbyElection
            case traceEnabled
            case redoPolicy
            case leaseServing
            case persistenceRoot
        }

        /// Writes each field as the synthesized encoder did, then the two evacuation hints only
        /// when set, so a configuration without them encodes exactly as it did before B1.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(hostName, forKey: .hostName)
            try container.encode(selfKind, forKey: .selfKind)
            try container.encodeIfPresent(releaseChannel, forKey: .releaseChannel)
            try container.encode(transports, forKey: .transports)
            try container.encode(inboundPairingPolicy, forKey: .inboundPairingPolicy)
            try container.encode(durabilityStoreRoot, forKey: .durabilityStoreRoot)
            try container.encode(profile, forKey: .profile)
            if resuscitationPolicy != .init() {
                try container.encode(resuscitationPolicy, forKey: .resuscitationPolicy)
            }
            try container.encodeIfPresent(drills, forKey: .drills)
            try container.encodeIfPresent(failureDomainHint, forKey: .failureDomainHint)
            if alwaysOnHint { try container.encode(true, forKey: .alwaysOnHint) }
            if subSecondDetection != .init() {
                try container.encode(subSecondDetection, forKey: .subSecondDetection)
            }
            if evacuation != .init() { try container.encode(evacuation, forKey: .evacuation) }
            try container.encodeIfPresent(standbyDeviceID, forKey: .standbyDeviceID)
            if standbyElection != .init() {
                try container.encode(standbyElection, forKey: .standbyElection)
            }
            if traceEnabled { try container.encode(true, forKey: .traceEnabled) }
            if redoPolicy != .init() { try container.encode(redoPolicy, forKey: .redoPolicy) }
            if !leaseServing.isEmpty {
                try container.encode(leaseServing.map(\.rawValue).sorted(), forKey: .leaseServing)
            }
            try container.encodeIfPresent(persistenceRoot, forKey: .persistenceRoot)
        }

        /// Configurations persisted before profiles existed describe the only then-supported
        /// participant: a full node.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.hostName = try container.decode(String.self, forKey: .hostName)
            self.selfKind = try container.decode(PeerKind.self, forKey: .selfKind)
            self.releaseChannel = try container.decodeIfPresent(
                ReleaseChannel.self, forKey: .releaseChannel)
            self.transports = try container.decode(
                TransportSelection.self, forKey: .transports)
            self.inboundPairingPolicy = try container.decode(
                InboundPairingPolicy.self, forKey: .inboundPairingPolicy)
            self.durabilityStoreRoot = try container.decode(
                URL.self, forKey: .durabilityStoreRoot)
            self.profile = try container.decodeIfPresent(Profile.self, forKey: .profile) ?? .full
            self.drills = try container.decodeIfPresent(DrillOptions.self, forKey: .drills)
            self.resuscitationPolicy = try container.decodeIfPresent(
                HydrangeaResuscitationPolicy.self, forKey: .resuscitationPolicy) ?? .init()
            self.failureDomainHint = try container.decodeIfPresent(
                String.self, forKey: .failureDomainHint)
            self.alwaysOnHint =
                try container.decodeIfPresent(Bool.self, forKey: .alwaysOnHint) ?? false
            self.subSecondDetection = try container.decodeIfPresent(
                HydrangeaSubSecondParameters.self, forKey: .subSecondDetection) ?? .init()
            self.evacuation = try container.decodeIfPresent(
                HydrangeaEvacuationPolicy.self, forKey: .evacuation) ?? .init()
            self.standbyDeviceID = try container.decodeIfPresent(
                String.self, forKey: .standbyDeviceID)
            self.standbyElection = try container.decodeIfPresent(
                HydrangeaStandbyElectionPolicy.self, forKey: .standbyElection) ?? .init()
            self.traceEnabled =
                try container.decodeIfPresent(Bool.self, forKey: .traceEnabled) ?? false
            self.redoPolicy = try container.decodeIfPresent(
                HydrangeaRedoPolicy.self, forKey: .redoPolicy) ?? .init()
            // A class this build does not know is dropped, not a decode failure.
            self.leaseServing = Set(
                try container.decodeIfPresent([String].self, forKey: .leaseServing)?
                    .compactMap(WorkspaceClass.init(rawValue:)) ?? [])
            self.persistenceRoot = try container.decodeIfPresent(URL.self, forKey: .persistenceRoot)
        }
    }

    /// Public delegate bundle. Protocol existentials are intentionally live `Sendable` services,
    /// while every argument and result crossing them is a Codable DTO.
    ///
    /// The two host scopes (§3.6 owner decision, 2026-08-14) are carried independently: a full
    /// `HydrangeaHostDelegate` witness populates both through `init(host:…)`, while an adopter that
    /// can render but not drive — the §5.11 phone profile — supplies observation alone through
    /// `init(hostObservation:hostControl:…)` and leaves `hostControl` nil.
    struct Delegates: Sendable {
        /// Always required: without it the node cannot describe the host to a peer at all.
        public var hostObservation: any HydrangeaHostObservationDelegate
        /// Nil declines every control requirement. Reads still answer; acts and decisions fail
        /// closed rather than being satisfied by a silent default.
        public var hostControl: (any HydrangeaHostControlDelegate)?
        /// Nil refuses opaque application requests and emits no application events.
        public var appMessages: (any HydrangeaAppMessageDelegate)?
        /// Nil serves no live views and advertises no live-view capability.
        public var liveViews: (any HydrangeaLiveViewDelegate)?
        public var durability: any HydrangeaDurabilityDataSource
        /// Nil offers and lands no credential material. Node-owned tombstones are still retained
        /// and gossiped so a later delegate cannot resurrect a deleted revision.
        public var credentials: (any HydrangeaCredentialDelegate)?
        /// Nil answers delegated intelligence immediately with an ID-preserving error result.
        public var intelligence: (any HydrangeaIntelligenceExecutor)?
        /// Nil advertises no transfer capability and makes source/inbound operations unavailable.
        public var transferPayloads: (any HydrangeaTransferPayloadDelegate)?
        /// Required at every construction site even though the capability is optional. A full
        /// profile must supply it; phone and headless profiles deliberately pass nil.
        public var dispatch: (any HydrangeaDispatchDelegate)?
        /// The host's condition (AGENT_EVACUATION R2, R3), built by the host and handed in: the
        /// node never polls the OS itself. Nil overlays nothing on presence, so the card is exactly
        /// what the dispatch delegate composed. With drills on, the node wraps it (or
        /// `HydrangeaHostCondition.unknown`) in the simulated source (R19.2).
        public var hostConditions: (any HydrangeaHostConditionSource)? = nil
        /// Supplies evacuation candidates and hears each run's result (R1, R5). Nil: no
        /// evacuation, and every plan is empty.
        public var evacuation: (any HydrangeaEvacuationDelegate)? = nil
        /// Pauses a session's running turn at its next durable step and continues it again, for a
        /// step-boundary handoff (platform plan B2). Nil: the node asks `transferPayloads` (a host
        /// often implements both on one object), and with neither a step handoff moves only
        /// quiescent sessions. See `effectiveStepHandoff`.
        public var stepHandoff: (any HydrangeaStepHandoffDelegate)? = nil
        /// Live project convergence (B5): the checkouts the host holds, its file watcher, and its
        /// standby candidates. Nil: the node follows and watches nothing, and publishes no
        /// standby coverage.
        public var convergence: (any HydrangeaConvergenceHostDelegate)? = nil
        /// The host's legacy shell-event rows, for the trace's one-time import (C3 §3.8). Nil: no
        /// import (a host with no legacy table, `hydrangead`).
        public var traceLegacySource: (any HydrangeaTraceLegacyShellSource)? = nil
        /// Serves cross-host workspace leases over the host's local providers (C5 §4; P6's
        /// `WorkspaceLeaseServer`). Nil, or an empty `Configuration.leaseServing`: the node
        /// grants nothing and advertises no `canServeWorkspaceLeases`.
        public var workspaceLeases: (any WorkspaceLeaseServing)? = nil
        /// The credential vault's host half (credential vault plan §6.1, V2-D11): the entry store,
        /// this device's sealing key, the box opener, the audit sink and the recently-deleted rule.
        /// Nil: the vault stays off, the node advertises no `canHoldVaultEntries`, and every
        /// `vault-entry/` kind that arrives is dropped, never handed to `credentials`.
        public var vault: (any HydrangeaVaultHostDelegate)? = nil
        /// Asks the relay whether a device holds its own room, for a lease borrower whose grantor
        /// has gone silent (C5 P5). A node with a resuscitation monitor asks that instead (it is
        /// the same probe); this source is for a node without one, so a borrower with no
        /// automatic failover still gets a presence answer rather than waiting out the grace.
        /// The app passes `AppStore.confirmOwnerGone`. Nil: the relay cannot be asked.
        public var leasePresenceProbe: (@Sendable (_ deviceID: String) async
            -> HydrangeaRelayPresenceProbeResult)? = nil

        /// Full-scope construction: one witness of the composed `HydrangeaHostDelegate` populates
        /// observation and control alike. This is the pre-split signature, unchanged.
        public init(
            host: any HydrangeaHostDelegate,
            durability: any HydrangeaDurabilityDataSource,
            dispatch: (any HydrangeaDispatchDelegate)?,
            appMessages: (any HydrangeaAppMessageDelegate)? = nil,
            credentials: (any HydrangeaCredentialDelegate)? = nil,
            intelligence: (any HydrangeaIntelligenceExecutor)? = nil,
            transferPayloads: (any HydrangeaTransferPayloadDelegate)? = nil,
            liveViews: (any HydrangeaLiveViewDelegate)? = nil
        ) {
            self.hostObservation = host
            self.hostControl = host
            self.appMessages = appMessages
            self.durability = durability
            self.dispatch = dispatch
            self.credentials = credentials
            self.intelligence = intelligence
            self.transferPayloads = transferPayloads
            self.liveViews = liveViews
        }

        /// Scope-separated construction. Passing one object as both arguments is exactly
        /// equivalent to `init(host:…)`; passing nil control yields an observation-only host.
        public init(
            hostObservation: any HydrangeaHostObservationDelegate,
            hostControl: (any HydrangeaHostControlDelegate)? = nil,
            durability: any HydrangeaDurabilityDataSource,
            dispatch: (any HydrangeaDispatchDelegate)?,
            appMessages: (any HydrangeaAppMessageDelegate)? = nil,
            credentials: (any HydrangeaCredentialDelegate)? = nil,
            intelligence: (any HydrangeaIntelligenceExecutor)? = nil,
            transferPayloads: (any HydrangeaTransferPayloadDelegate)? = nil,
            liveViews: (any HydrangeaLiveViewDelegate)? = nil
        ) {
            self.hostObservation = hostObservation
            self.hostControl = hostControl
            self.appMessages = appMessages
            self.durability = durability
            self.dispatch = dispatch
            self.credentials = credentials
            self.intelligence = intelligence
            self.transferPayloads = transferPayloads
            self.liveViews = liveViews
        }
    }
}
