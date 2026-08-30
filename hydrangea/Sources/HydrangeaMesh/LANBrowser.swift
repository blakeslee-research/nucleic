import Foundation
import HydrangeaProtocol

/// Portable projection of one DNS-SD result for strict TXT matching tests and browser folding.
public struct LANDiscoveryServiceRecord: Sendable, Equatable {
    public let serviceName: String
    public let domain: String
    public let txt: [String: String]?

    public init(serviceName: String, domain: String, txt: [String: String]?) {
        self.serviceName = serviceName
        self.domain = domain
        self.txt = txt
    }
}

/// Pure trust-boundary match rule shared by mDNS and routed DNS-SD.
public enum LANDiscoveryTXTMatcher {
    /// A service matches only when `fp` is present, canonical lowercase hex, and byte-for-byte equal
    /// to the expected fingerprint. The user-controlled instance label is never an identity hint.
    public static func endpoints(
        forFingerprint fingerprint: String,
        in records: [LANDiscoveryServiceRecord]
    ) -> [PeerEndpoint] {
        guard isLowercaseHex(fingerprint) else { return [] }
        return records.compactMap { record in
            guard record.txt?["fp"] == fingerprint else { return nil }
            return .bonjour(serviceName: record.serviceName, domain: record.domain)
        }
    }

    public static func isLowercaseHex(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

#if canImport(Network)
import Network

/// Browses `_nucleic._tcp` either on attached links (`domain == nil`) or through one configured
/// routed DNS-SD domain. Every service instance carrying the same strict fingerprint is retained,
/// so a multihomed or multi-instance peer yields multiple direct candidates.
public final class LANBrowser: PeerDiscovery, PeerLANBrowsing, @unchecked Sendable {
    private let lock = NSLock()
    private let domain: String?
    private let firstAnswerWatchdog: TimeInterval
    private let healthUpdateHandler: (@Sendable (DiscoveryDomainHealth) -> Void)?
    private var services: [String: [(name: String, domain: String)]] = [:]
    private var browser: NWBrowser?
    private var watchdog: DispatchWorkItem?
    private let queue = DispatchQueue(label: "nucleic.sync.browser")

    public init(
        domain: String? = nil,
        firstAnswerWatchdog: TimeInterval = 1.5,
        healthUpdateHandler: (@Sendable (DiscoveryDomainHealth) -> Void)? = nil
    ) {
        self.domain = domain
        self.firstAnswerWatchdog = firstAnswerWatchdog
        self.healthUpdateHandler = healthUpdateHandler
    }

    /// Begin browsing (idempotent — a second call while already running is a no-op).
    public func start() {
        let params = NWParameters()
        params.includePeerToPeer = domain == nil
        let newBrowser = NWBrowser(
            for: .bonjourWithTXTRecord(type: LANListener.serviceType, domain: domain), using: params)

        lock.lock()
        guard browser == nil else { lock.unlock(); return }
        services = [:]
        browser = newBrowser
        let watchdog = DispatchWorkItem { [weak self, weak newBrowser] in
            guard let self, let newBrowser else { return }
            self.firstAnswerTimedOut(browser: newBrowser)
        }
        self.watchdog = watchdog
        lock.unlock()

        healthUpdateHandler?(.looking)
        newBrowser.browseResultsChangedHandler = { [weak self, weak newBrowser] results, _ in
            guard let newBrowser else { return }
            self?.apply(results, browser: newBrowser)
        }
        newBrowser.stateUpdateHandler = { [weak self, weak newBrowser] state in
            guard let newBrowser else { return }
            self?.apply(state, browser: newBrowser)
        }
        queue.asyncAfter(deadline: .now() + firstAnswerWatchdog, execute: watchdog)
        newBrowser.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let browser = self.browser
        self.browser = nil
        services = [:]
        watchdog?.cancel()
        watchdog = nil
        lock.unlock()
        browser?.cancel()
    }

    public func restart() {
        stop()
        start()
    }

    /// All current DNS-SD endpoints carrying the peer's exact lowercase fingerprint.
    public func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        guard LANDiscoveryTXTMatcher.isLowercaseHex(fingerprint) else { return [] }
        return lock.withLock { services[fingerprint] ?? [] }.map {
            .bonjour(serviceName: $0.name, domain: $0.domain)
        }
    }

    /// Compatibility implementation for the original single-result browsing seam.
    public func endpoint(forFingerprint fingerprint: String) async -> PeerEndpoint? {
        await endpoints(forFingerprint: fingerprint).first
    }

    private func apply(_ results: Set<NWBrowser.Result>, browser: NWBrowser) {
        var map: [String: [(name: String, domain: String)]] = [:]
        for result in results {
            guard case .bonjour(let txt) = result.metadata,
                  let fingerprint = txt["fp"],
                  LANDiscoveryTXTMatcher.isLowercaseHex(fingerprint),
                  case .service(let name, _, let domain, _) = result.endpoint
            else { continue }
            map[fingerprint, default: []].append((name, domain))
        }
        for fingerprint in map.keys {
            map[fingerprint]?.sort {
                if $0.domain != $1.domain { return $0.domain < $1.domain }
                return $0.name < $1.name
            }
        }
        let health = lock.withLock { () -> DiscoveryDomainHealth? in
            guard self.browser === browser else { return nil }
            services = map
            watchdog?.cancel()
            watchdog = nil
            let count = map.values.reduce(0) { $0 + $1.count }
            return count == 0 ? .noRecords : .servicesFound(count)
        }
        if let health { healthUpdateHandler?(health) }
    }

    private func apply(_ state: NWBrowser.State, browser: NWBrowser) {
        let failure: String?
        switch state {
        case .failed(let error), .waiting(let error): failure = String(describing: error)
        default: failure = nil
        }
        guard let failure else { return }
        let current = lock.withLock { () -> Bool in
            guard self.browser === browser else { return false }
            watchdog?.cancel()
            watchdog = nil
            return true
        }
        if current { healthUpdateHandler?(.dnsError(failure)) }
    }

    private func firstAnswerTimedOut(browser: NWBrowser) {
        let current = lock.withLock { () -> Bool in
            guard self.browser === browser, watchdog?.isCancelled == false else { return false }
            watchdog = nil
            return true
        }
        if current { healthUpdateHandler?(.noRecords) }
    }
}
#endif
