import Foundation

/// Operator-selected policy for routed DNS-SD. Additional modes can be added without changing the
/// persisted domain-list vocabulary; automatic derivation is deliberately not implemented.
public enum DiscoveryDomainMode: String, Sendable, CaseIterable {
    case off
    case manual
}

/// Portable parsing used by both the app setting facade and the standalone Hydrangea runtime.
public enum DiscoveryDomainConfiguration {
    public static let domainsDefaultsKey = "nucleic.sync.discoveryDomains"
    public static let domainsEnvironmentKey = "NUCLEIC_SYNC_DISCOVERY_DOMAINS"
    public static let modeDefaultsKey = "nucleic.sync.discoveryDomainMode"
    public static let modeEnvironmentKey = "NUCLEIC_SYNC_DISCOVERY_DOMAIN_MODE"

    public static func resolveMode(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> DiscoveryDomainMode {
        let raw = environment[modeEnvironmentKey] ?? defaults.string(forKey: modeDefaultsKey)
        return raw.flatMap { DiscoveryDomainMode(rawValue: $0.lowercased()) } ?? .off
    }

    public static func resolveDomains(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> [String] {
        guard resolveMode(environment: environment, defaults: defaults) == .manual else { return [] }
        let raw = environment[domainsEnvironmentKey] ?? defaults.string(forKey: domainsDefaultsKey)
        return parseDomains(raw ?? "")
    }

    public static func parseDomains(_ raw: String) -> [String] {
        var seen: Set<String> = []
        return raw.split(separator: ",", omittingEmptySubsequences: false).compactMap {
            guard let domain = normalize(String($0)), seen.insert(domain).inserted else { return nil }
            return domain
        }
    }

    public static func serializeDomains(_ domains: [String]) -> String {
        domains.compactMap(normalize).reduce(into: [String]()) { result, domain in
            if !result.contains(domain) { result.append(domain) }
        }.joined(separator: ",")
    }

    /// Canonical DNS-SD browse domain: lowercase, no surrounding whitespace, and one root dot.
    /// Empty/oversized names, empty labels, and `local.` are rejected rather than silently routed
    /// through the wide-area path.
    public static func normalize(_ raw: String) -> String? {
        var domain = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while domain.hasSuffix(".") { domain.removeLast() }
        guard !domain.isEmpty, domain != "local" else { return nil }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty }) else { return nil }
        domain.append(".")
        guard domain.utf8.count <= 253 else { return nil }
        return domain
    }
}

/// State shown for each configured routed DNS-SD domain.
public enum DiscoveryDomainHealth: Sendable, Equatable {
    case looking
    case dnsError(String)
    case noRecords
    case servicesFound(Int)
}

/// Process-local publication bridge from the node-owned discovery runtime to app observable state.
public actor DiscoveryDomainHealthCenter {
    public static let shared = DiscoveryDomainHealthCenter()

    private var current: [String: DiscoveryDomainHealth] = [:]
    private var continuations: [UUID: AsyncStream<[String: DiscoveryDomainHealth]>.Continuation] = [:]

    public func updates() -> AsyncStream<[String: DiscoveryDomainHealth]> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuations[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    public func publish(_ health: [String: DiscoveryDomainHealth]) {
        guard health != current else { return }
        current = health
        for continuation in continuations.values { continuation.yield(health) }
    }

    private func removeContinuation(_ id: UUID) {
        continuations[id] = nil
    }
}

#if canImport(Network)
/// One routed DNS-SD browser per configured domain. Domain order is source priority, and each
/// browser retains all fingerprint-matching service instances for multihomed peers.
public final class WideAreaDiscovery: PeerDiscovery, @unchecked Sendable {
    private let lock = NSLock()
    private let domains: [String]
    private let sourceDeadline: Duration
    private let onHealthChange: (@Sendable ([String: DiscoveryDomainHealth]) -> Void)?
    private var browsers: [(domain: String, browser: LANBrowser)] = []
    private var health: [String: DiscoveryDomainHealth]
    private var running = false

    public init(
        domains: [String],
        sourceDeadline: Duration = .seconds(1.5),
        firstAnswerWatchdog: TimeInterval = 1.5,
        onHealthChange: (@Sendable ([String: DiscoveryDomainHealth]) -> Void)? = nil
    ) {
        self.domains = DiscoveryDomainConfiguration.parseDomains(domains.joined(separator: ","))
        self.sourceDeadline = sourceDeadline
        self.onHealthChange = onHealthChange
        self.health = Dictionary(uniqueKeysWithValues: self.domains.map { ($0, .looking) })
        self.browsers = self.domains.map { domain in
            (domain, LANBrowser(
                domain: domain,
                firstAnswerWatchdog: firstAnswerWatchdog,
                healthUpdateHandler: { [weak self] state in
                    self?.setHealth(state, for: domain)
                }))
        }
    }

    public func start() {
        let snapshot = lock.withLock { () -> [String: DiscoveryDomainHealth]? in
            guard !running else { return nil }
            running = true
            health = Dictionary(uniqueKeysWithValues: domains.map { ($0, .looking) })
            return health
        }
        guard let snapshot else { return }
        publish(snapshot)
        for (_, browser) in browsers { browser.start() }
    }

    public func stop() {
        let wasRunning = lock.withLock { () -> Bool in
            guard running else { return false }
            running = false
            health = [:]
            return true
        }
        guard wasRunning else { return }
        for (_, browser) in browsers { browser.stop() }
        publish([:])
    }

    public func restart() {
        let shouldRestart = lock.withLock { running }
        guard shouldRestart else { return }
        for (_, browser) in browsers { browser.stop() }
        let snapshot = lock.withLock { () -> [String: DiscoveryDomainHealth] in
            health = Dictionary(uniqueKeysWithValues: domains.map { ($0, .looking) })
            return health
        }
        publish(snapshot)
        for (_, browser) in browsers { browser.start() }
    }

    public func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        let sources: [any PeerDiscovery] = browsers.map(\.browser)
        return await PeerDiscoveryAggregator(
            sources: sources,
            sourceDeadline: sourceDeadline
        ).endpoints(forFingerprint: fingerprint)
    }

    public func healthSnapshot() -> [String: DiscoveryDomainHealth] {
        lock.withLock { health }
    }

    private func setHealth(_ state: DiscoveryDomainHealth, for domain: String) {
        let snapshot = lock.withLock { () -> [String: DiscoveryDomainHealth]? in
            guard running, health[domain] != state else { return nil }
            health[domain] = state
            return health
        }
        if let snapshot { publish(snapshot) }
    }

    private func publish(_ snapshot: [String: DiscoveryDomainHealth]) {
        onHealthChange?(snapshot)
        Task { await DiscoveryDomainHealthCenter.shared.publish(snapshot) }
    }
}
#endif
