import Foundation
import HydrangeaProtocol

/// Credential kinds that were successfully landed into app-owned material.
public struct HydrangeaCredentialLandingResult: Codable, Sendable, Equatable {
    public let landedKinds: [CredentialKind]

    public init(landedKinds: [CredentialKind]) {
        self.landedKinds = Self.canonicalKinds(landedKinds)
    }

    private enum CodingKeys: String, CodingKey { case landedKinds }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.landedKinds = Self.canonicalKinds(
            try container.decode([CredentialKind].self, forKey: .landedKinds))
    }

    private static func canonicalKinds(_ kinds: [CredentialKind]) -> [CredentialKind] {
        Array(Set(kinds)).sorted { $0.rawValue < $1.rawValue }
    }
}

/// The intrinsic freshness of one app-owned credential revision.
public struct HydrangeaCredentialRevisionStamp: Codable, Sendable, Equatable {
    public let kind: CredentialKind
    public let updatedAt: Date

    public init(kind: CredentialKind, updatedAt: Date) {
        self.kind = kind
        self.updatedAt = updatedAt
    }
}

/// Material deletions requested after the node has merged and freshness-adjusted tombstones.
public struct HydrangeaCredentialDeletionBatch: Codable, Sendable, Equatable {
    public let tombstones: [CredentialTombstone]

    public init(tombstones: [CredentialTombstone]) {
        self.tombstones = Self.canonicalTombstones(tombstones)
    }

    private enum CodingKeys: String, CodingKey { case tombstones }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.tombstones = Self.canonicalTombstones(
            try container.decode([CredentialTombstone].self, forKey: .tombstones))
    }

    private static func canonicalTombstones(
        _ tombstones: [CredentialTombstone]
    ) -> [CredentialTombstone] {
        tombstones.sorted {
            if $0.kind.rawValue != $1.kind.rawValue {
                return $0.kind.rawValue < $1.kind.rawValue
            }
            if $0.originDeviceID != $1.originDeviceID {
                return $0.originDeviceID < $1.originDeviceID
            }
            return $0.deletedAt < $1.deletedAt
        }
    }
}

/// App-owned credential storage used by both the node's outbound client and inbound host.
/// With no credential delegate, the node offers and lands no credential material while still
/// retaining and gossiping its node-owned tombstones.
public protocol HydrangeaCredentialDelegate: Sendable {
    func runnerPoolCredential() async -> WireRunnerPoolCredential?
    func mergeRunnerPoolCredential(_ credential: WireRunnerPoolCredential) async

    func credentialManifest(
        tombstones: [CredentialTombstone]
    ) async -> CredentialManifest?

    func sealCredentials(
        for need: WireCredentialNeed,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope?

    func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult

    /// Lets the node absorb local vault freshness into a deletion before recording it.
    func credentialRevisionStamps(
        for kinds: [CredentialKind]
    ) async -> [HydrangeaCredentialRevisionStamp]

    /// Deletes app-owned Keychain/files. It does not merge or gossip tombstones.
    func deleteCredentialMaterial(
        _ batch: HydrangeaCredentialDeletionBatch
    ) async

    func credentialNeed(
        tombstones: [CredentialTombstone]
    ) async -> WireCredentialNeed?

    func landCredentialProvision(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult

    func providerAuthStatuses() async -> [WireProviderAuthStatus]
    func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent>
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async
    func cancelAgentLogin(requestID: String) async
}

/// Executes one wire-clean intelligence request against the app's local model provider.
/// With no executor, the node returns an immediate error result carrying the request's ID.
public protocol HydrangeaIntelligenceExecutor: Sendable {
    func execute(
        _ request: WireIntelligenceRequest
    ) async -> WireIntelligenceResult
}
