import Foundation
import HydrangeaProtocol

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

/// The complete desired inbound transport value. Callers replace this atomically through
/// `HydrangeaNode.restartTransports(_:)`; the node never reads ambient settings.
public struct TransportSelection: Codable, Sendable, Equatable {
    public var enabled: Set<ListenerTransport>
    public var directPathEnabled: Bool
    public var relayBaseURL: URL?
    public var pushRelay: PushRelayConfiguration?

    public init(
        enabled: Set<ListenerTransport>,
        directPathEnabled: Bool,
        relayBaseURL: URL? = nil,
        pushRelay: PushRelayConfiguration? = nil
    ) {
        self.enabled = enabled
        self.directPathEnabled = directPathEnabled
        self.relayBaseURL = relayBaseURL
        self.pushRelay = pushRelay
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, directPathEnabled, relayBaseURL, pushRelay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = Set(try container.decode([ListenerTransport].self, forKey: .enabled))
        self.directPathEnabled = try container.decode(Bool.self, forKey: .directPathEnabled)
        self.relayBaseURL = try container.decodeIfPresent(URL.self, forKey: .relayBaseURL)
        self.pushRelay = try container.decodeIfPresent(
            PushRelayConfiguration.self, forKey: .pushRelay)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ListenerTransport.allCases.filter(enabled.contains), forKey: .enabled)
        try container.encode(directPathEnabled, forKey: .directPathEnabled)
        try container.encodeIfPresent(relayBaseURL, forKey: .relayBaseURL)
        try container.encodeIfPresent(pushRelay, forKey: .pushRelay)
    }
}

public extension HydrangeaNode {
    /// Value-shaped node configuration. Ambient escrow/provider wiring stays behind internal
    /// seams; only the durability data root crosses the public facade.
    struct Configuration: Codable, Sendable, Equatable {
        public var hostName: String
        public var selfKind: PeerKind
        public var releaseChannel: ReleaseChannel?
        public var transports: TransportSelection
        public var inboundPairingPolicy: InboundPairingPolicy
        public var durabilityStoreRoot: URL

        public init(
            hostName: String,
            selfKind: PeerKind,
            releaseChannel: ReleaseChannel? = nil,
            transports: TransportSelection,
            inboundPairingPolicy: InboundPairingPolicy,
            durabilityStoreRoot: URL
        ) {
            self.hostName = hostName
            self.selfKind = selfKind
            self.releaseChannel = releaseChannel
            self.transports = transports
            self.inboundPairingPolicy = inboundPairingPolicy
            self.durabilityStoreRoot = durabilityStoreRoot
        }
    }

    /// Public delegate bundle. Protocol existentials are intentionally live `Sendable` services,
    /// while every argument and result crossing them is a Codable DTO.
    struct Delegates: Sendable {
        public var host: any HydrangeaHostDelegate
        public var durability: any HydrangeaDurabilityDataSource
        /// Nil offers and lands no credential material. Node-owned tombstones are still retained
        /// and gossiped so a later delegate cannot resurrect a deleted revision.
        public var credentials: (any HydrangeaCredentialDelegate)?
        /// Nil answers delegated intelligence immediately with an ID-preserving error result.
        public var intelligence: (any HydrangeaIntelligenceExecutor)?

        public init(
            host: any HydrangeaHostDelegate,
            durability: any HydrangeaDurabilityDataSource,
            credentials: (any HydrangeaCredentialDelegate)? = nil,
            intelligence: (any HydrangeaIntelligenceExecutor)? = nil
        ) {
            self.host = host
            self.durability = durability
            self.credentials = credentials
            self.intelligence = intelligence
        }
    }
}
