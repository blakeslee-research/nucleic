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

    /// Seals from a need this device did **not** choose, with no way to tell who asked. Every
    /// field of `need` — the kinds and the public key they are sealed to — is peer-supplied, so
    /// this entry point must never hand out material whose audience is restricted to one kind of
    /// recipient. `sealCredentials(for:requestedBy:kind:tombstones:)` is the authenticated form.
    func sealCredentials(
        for need: WireCredentialNeed,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope?

    /// Seals for one **authenticated** requester: `deviceID` is the pin-verified peer whose
    /// connection carried the `credentialNeeded`, and `kind` is that peer's locally pinned kind —
    /// neither is taken from the need. Hydrangea project keys are restricted to exact `.cloud`
    /// (headless) runners sealing to the key this device learned for that peer, so the decision
    /// needs an identity the need cannot forge (slice-4 §3.3).
    ///
    /// The default implementation refuses the project-key kind outright and answers the rest from
    /// the identity-free seal above: a delegate that has not opted in can never be talked into
    /// sealing a project key, whatever a requester asks for.
    func sealCredentials(
        for need: WireCredentialNeed,
        requestedBy deviceID: String,
        kind: PeerKind,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope?

    func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult

    /// Lands a `credentialUpdate` that arrived on an **authenticated** connection: `deviceID` is
    /// the pin-verified sender and `kind` its locally pinned kind, neither read from the envelope.
    /// A runner needs both to land material at all — its aggregate is keyed by the *authenticated
    /// producer* — and the project-key kind additionally requires an exact `.mac` sender, because a
    /// Mac is the only producer in this protocol (slice-4 §3.2, §6.3).
    ///
    /// The default implementation ignores the identity and answers from the identity-free landing
    /// above, which lands no project keys at all: a delegate that has not opted in cannot be talked
    /// into merging a key bundle from an unauthenticated sender.
    func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        kind: PeerKind,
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

extension HydrangeaCredentialDelegate {
    /// Fail-closed default for the authenticated seal: answer from the identity-free path and
    /// strip the project-key kind. Keeps every existing conformer (and every test double) working
    /// while making "did not implement the authenticated form" mean "seals no project keys",
    /// rather than "seals them to whatever key asked".
    public func sealCredentials(
        for need: WireCredentialNeed,
        requestedBy deviceID: String,
        kind: PeerKind,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? {
        _ = (deviceID, kind)
        guard let envelope = await sealCredentials(for: need, tombstones: tombstones) else {
            return nil
        }
        let records = envelope.records.filter { $0.kind != .hydrangeaProjectKeyBundle }
        guard records.count != envelope.records.count else { return envelope }
        return records.isEmpty ? nil : SealedCredentialEnvelope(records: records)
    }

    /// Fail-closed default for the authenticated landing: drop the identity and land through the
    /// identity-free path, which has no project-key arm at all.
    public func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        kind: PeerKind,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        _ = (deviceID, kind)
        return await landCredentialUpdate(envelope, tombstones: tombstones)
    }
}

/// Executes one wire-clean intelligence request against the app's local model provider.
/// With no executor, the node returns an immediate error result carrying the request's ID.
public protocol HydrangeaIntelligenceExecutor: Sendable {
    func execute(
        _ request: WireIntelligenceRequest
    ) async -> WireIntelligenceResult
}
