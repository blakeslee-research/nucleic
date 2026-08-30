import Foundation
import HydrangeaProtocol

/// Host-side renewal loop for the identity-signed rendezvous record.
public actor HydrangeaRendezvousPublisher {
    public typealias Publish = @Sendable (
        HydrangeaRendezvousEnvelope
    ) async throws -> RelayAccess.RendezvousPublishResult
    public typealias Delete = @Sendable () async throws -> Void
    public typealias EndpointProvider = @Sendable () async -> [HydrangeaRendezvousEndpoint]
    public typealias Diagnostic = @Sendable (String) -> Void

    public struct State: Sendable, Equatable {
        public let generationID: UInt64
        public let sequence: UInt64
        public let isRunning: Bool
    }

    private let identity: DeviceIdentity
    private let generationID: UInt64
    private let renewalInterval: Duration
    private let nowMilliseconds: @Sendable () -> UInt64
    private let sleep: @Sendable (Duration) async throws -> Void
    private let jitter: @Sendable () -> Duration
    private let endpointProvider: EndpointProvider
    private let publish: Publish
    private let delete: Delete
    private let diagnostic: Diagnostic
    private var sequence: UInt64 = 0
    private var renewalTask: Task<Void, Never>?

    public init(
        identity: DeviceIdentity,
        generationID: UInt64 = UInt64.random(in: 0...(1 << 53) - 1),
        renewalInterval: Duration = .seconds(60),
        nowMilliseconds: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        jitter: @escaping @Sendable () -> Duration = {
            .milliseconds(Int64.random(in: -5_000...5_000))
        },
        endpointProvider: @escaping EndpointProvider,
        publish: @escaping Publish,
        delete: @escaping Delete,
        diagnostic: @escaping Diagnostic = { _ in }
    ) {
        self.identity = identity
        self.generationID = generationID
        self.renewalInterval = renewalInterval
        self.nowMilliseconds = nowMilliseconds
        self.sleep = sleep
        self.jitter = jitter
        self.endpointProvider = endpointProvider
        self.publish = publish
        self.delete = delete
        self.diagnostic = diagnostic
    }

    /// Start once, publish immediately, then renew at roughly one-half of the record TTL.
    public func start() async {
        guard renewalTask == nil else { return }
        await publishNow()
        renewalTask = Task { [weak self] in await self?.renewUntilCancelled() }
    }

    /// Endpoint/path changes call this directly. All errors stay in diagnostics.
    public func publishNow() async {
        let endpoints = await endpointProvider()
        guard !endpoints.isEmpty else {
            await deleteCurrent(reason: "no direct candidates")
            return
        }
        guard sequence < UInt64.max else {
            diagnostic("rendezvous publish skipped: sequence exhausted")
            return
        }
        sequence += 1
        do {
            let first = try envelope(endpoints: endpoints, sequence: sequence)
            switch try await publish(first) {
            case .published:
                return
            case .staleSequence:
                guard sequence < UInt64.max else {
                    diagnostic("rendezvous publish conflict: sequence exhausted")
                    return
                }
                sequence += 1
                let retry = try envelope(endpoints: endpoints, sequence: sequence)
                guard try await publish(retry) == .published else {
                    diagnostic("rendezvous publish conflict after one retry")
                    return
                }
            }
        } catch {
            diagnostic("rendezvous publish failed: \(error.localizedDescription)")
        }
    }

    public func stopAndDelete() async {
        let task = renewalTask
        renewalTask = nil
        task?.cancel()
        await task?.value
        await deleteCurrent(reason: "publisher stopped")
    }

    public func state() -> State {
        State(generationID: generationID, sequence: sequence, isRunning: renewalTask != nil)
    }

    private func renewUntilCancelled() async {
        while !Task.isCancelled {
            do { try await sleep(renewalInterval + jitter()) }
            catch { return }
            guard !Task.isCancelled else { return }
            await publishNow()
        }
    }

    private func envelope(
        endpoints: [HydrangeaRendezvousEndpoint], sequence: UInt64
    ) throws -> HydrangeaRendezvousEnvelope {
        let issued = nowMilliseconds()
        let expires = issued > UInt64.max - HydrangeaRendezvousRecord.maximumLifetimeMilliseconds
            ? UInt64.max
            : issued + HydrangeaRendezvousRecord.maximumLifetimeMilliseconds
        let record = HydrangeaRendezvousRecord(
            hostID: identity.hostID,
            signingPublicKey: identity.signingPublicKey,
            generationID: generationID,
            sequence: sequence,
            issuedAtMilliseconds: issued,
            expiresAtMilliseconds: expires,
            endpoints: endpoints)
        return try HydrangeaRendezvousEnvelope(signing: record, with: identity)
    }

    private func deleteCurrent(reason: String) async {
        do { try await delete() }
        catch { diagnostic("rendezvous delete failed (\(reason)): \(error.localizedDescription)") }
    }
}

/// Fetches, verifies, and caches rendezvous results. Cache state is scoped by membership and pin;
/// changing either cannot reuse an answer authorized under the previous trust context.
public actor HydrangeaRendezvousClient {
    public typealias Fetch = @Sendable (
        _ hostID: String,
        _ membershipToken: String,
        _ relayURL: String?
    ) async throws -> HydrangeaRendezvousEnvelope?

    private struct CacheKey: Hashable {
        let hostID: String
        let membershipToken: String
        let relayURL: String?
        let signingPublicKey: Data
    }

    private struct PositiveCache {
        let endpoints: [PeerEndpoint]
        let expiresAtMilliseconds: UInt64
    }

    private struct GenerationKey: Hashable {
        let hostID: String
        let generationID: UInt64
    }

    private let fetch: Fetch
    private let nowMilliseconds: @Sendable () -> UInt64
    private let negativeTTLMilliseconds: UInt64
    private var positive: [CacheKey: PositiveCache] = [:]
    private var negativeUntil: [CacheKey: UInt64] = [:]
    private var lastAcceptedSequence: [GenerationKey: UInt64] = [:]

    public init(
        negativeTTLMilliseconds: UInt64 = 15_000,
        nowMilliseconds: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        },
        fetch: @escaping Fetch = { hostID, membershipToken, relayURL in
            try await RelayAccess.fetchRendezvous(
                hostID: hostID,
                membershipToken: membershipToken,
                baseURL: RelayAPI.baseURL(relayURL))
        }
    ) {
        self.negativeTTLMilliseconds = negativeTTLMilliseconds
        self.nowMilliseconds = nowMilliseconds
        self.fetch = fetch
    }

    public func endpoints(
        hostID: String,
        membershipToken: String,
        relayURL: String?,
        pinnedSigningPublicKey: Data
    ) async -> [PeerEndpoint] {
        let key = CacheKey(
            hostID: hostID,
            membershipToken: membershipToken,
            relayURL: relayURL,
            signingPublicKey: pinnedSigningPublicKey)
        let now = nowMilliseconds()
        if let cached = positive[key], cached.expiresAtMilliseconds > now {
            return cached.endpoints
        }
        positive[key] = nil
        if let until = negativeUntil[key], until > now { return [] }
        negativeUntil[key] = nil

        do {
            guard let envelope = try await fetch(hostID, membershipToken, relayURL) else {
                cacheNegative(key, now: now)
                return []
            }
            let generation = GenerationKey(hostID: hostID, generationID: envelope.generationID)
            let record = try envelope.verifiedRecord(
                pinnedSigningPublicKey: pinnedSigningPublicKey,
                expectedHostID: hostID,
                nowMilliseconds: now,
                lastAcceptedSequence: lastAcceptedSequence[generation])
            let endpoints = record.endpoints.compactMap { endpoint -> PeerEndpoint? in
                switch endpoint.kind {
                case "lan": return .lan(host: endpoint.host, port: endpoint.port)
                case "tailnet": return .tailnet(host: endpoint.host, port: endpoint.port)
                default: return nil
                }
            }
            guard !endpoints.isEmpty else {
                cacheNegative(key, now: now)
                return []
            }
            lastAcceptedSequence[generation] = record.sequence
            positive[key] = PositiveCache(
                endpoints: endpoints,
                expiresAtMilliseconds: record.expiresAtMilliseconds)
            return endpoints
        } catch {
            cacheNegative(key, now: now)
            return []
        }
    }

    public func clearCache() {
        positive.removeAll()
        negativeUntil.removeAll()
    }

    private func cacheNegative(_ key: CacheKey, now: UInt64) {
        negativeUntil[key] = now > UInt64.max - negativeTTLMilliseconds
            ? UInt64.max
            : now + negativeTTLMilliseconds
    }
}

/// Context-aware `PeerDiscovery` source installed beside Bonjour and routed DNS-SD.
public actor HydrangeaRendezvousDiscovery: PeerDiscovery {
    public struct Context: Sendable, Equatable {
        public let hostID: String
        public let membershipToken: String
        public let relayURL: String?
        public let signingPublicKey: Data

        public init(
            hostID: String,
            membershipToken: String,
            relayURL: String?,
            signingPublicKey: Data
        ) {
            self.hostID = hostID
            self.membershipToken = membershipToken
            self.relayURL = relayURL
            self.signingPublicKey = signingPublicKey
        }
    }

    private let client: HydrangeaRendezvousClient
    private var contexts: [String: Context] = [:]

    public init(client: HydrangeaRendezvousClient = HydrangeaRendezvousClient()) {
        self.client = client
    }

    public func setContext(_ context: Context?, forFingerprint fingerprint: String) {
        contexts[fingerprint] = context
    }

    public func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        guard let context = contexts[fingerprint] else { return [] }
        return await client.endpoints(
            hostID: context.hostID,
            membershipToken: context.membershipToken,
            relayURL: context.relayURL,
            pinnedSigningPublicKey: context.signingPublicKey)
    }
}
