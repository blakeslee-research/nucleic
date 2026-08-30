import Foundation

/// Finds current routes to a peer identified by its Noise static-key fingerprint.
///
/// Discovery results are untrusted routing hints. Callers must complete Noise against the
/// expected static key before a result can create or mutate a paired-device record.
public protocol PeerDiscovery: Sendable {
    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint]
}

/// Lifts the original single-result Bonjour seam into plural discovery without forcing existing
/// `PeerLANBrowsing` conformers (including downstream test doubles) to change at once.
public struct LANBrowsingDiscovery: PeerDiscovery {
    private let browser: any PeerLANBrowsing

    public init(_ browser: any PeerLANBrowsing) {
        self.browser = browser
    }

    public func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        guard let endpoint = await browser.endpoint(forFingerprint: fingerprint) else { return [] }
        return [endpoint]
    }
}

/// Ordered, bounded fan-in for independent discovery mechanisms.
///
/// Sources run concurrently, then their answers are admitted round-robin in source-priority order.
/// This reserves an opportunity for every non-empty source before an early source can consume the
/// bound. An unresponsive source cannot hold up the others past `sourceDeadline`; duplicate
/// endpoints keep their first occurrence, and `maxCandidates` bounds untrusted discovery input.
public struct PeerDiscoveryAggregator: PeerDiscovery {
    public let sources: [any PeerDiscovery]
    public let sourceDeadline: Duration
    public let maxCandidates: Int

    public init(
        sources: [any PeerDiscovery],
        sourceDeadline: Duration = .seconds(1.5),
        maxCandidates: Int = 4
    ) {
        self.sources = sources
        self.sourceDeadline = sourceDeadline
        self.maxCandidates = max(0, maxCandidates)
    }

    public func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        guard maxCandidates > 0, !sources.isEmpty else { return [] }
        let deadline = sourceDeadline
        let indexed = await withTaskGroup(of: (Int, [PeerEndpoint]).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    (index, await Self.query(
                        source, fingerprint: fingerprint, deadline: deadline))
                }
            }
            var answers: [(Int, [PeerEndpoint])] = []
            for await answer in group { answers.append(answer) }
            return answers.sorted { $0.0 < $1.0 }
        }

        var result: [PeerEndpoint] = []
        result.reserveCapacity(maxCandidates)
        var cursors = Array(repeating: 0, count: indexed.count)
        while result.count < maxCandidates {
            var admittedCandidate = false
            for sourceIndex in indexed.indices {
                let endpoints = indexed[sourceIndex].1
                while cursors[sourceIndex] < endpoints.count {
                    let endpoint = endpoints[cursors[sourceIndex]]
                    cursors[sourceIndex] += 1
                    guard !result.contains(endpoint) else { continue }
                    result.append(endpoint)
                    admittedCandidate = true
                    break
                }
                if result.count == maxCandidates { return result }
            }
            guard admittedCandidate else { break }
        }
        return result
    }

    /// An unstructured race is intentional. A structured task group waits for a child that ignores
    /// cancellation before leaving scope, which would make the advertised deadline ineffective.
    private static func query(
        _ source: any PeerDiscovery,
        fingerprint: String,
        deadline: Duration
    ) async -> [PeerEndpoint] {
        let gate = PeerDiscoveryDeadlineGate()
        let sourceTask = Task {
            let endpoints = await source.endpoints(forFingerprint: fingerprint)
            gate.resolve(endpoints)
        }
        let deadlineTask = Task {
            do { try await Task.sleep(for: deadline) }
            catch { return }
            gate.resolve([])
        }
        gate.install([sourceTask, deadlineTask])
        return await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            gate.resolve([])
        }
    }
}

private final class PeerDiscoveryDeadlineGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[PeerEndpoint], Never>?
    private var result: [PeerEndpoint]?
    private var tasks: [Task<Void, Never>] = []

    func install(_ tasks: [Task<Void, Never>]) {
        let cancel = lock.withLock { () -> Bool in
            self.tasks = tasks
            return result != nil
        }
        if cancel { tasks.forEach { $0.cancel() } }
    }

    func wait() async -> [PeerEndpoint] {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> [PeerEndpoint]? in
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func resolve(_ endpoints: [PeerEndpoint]) {
        let resolution = lock.withLock {
            () -> (CheckedContinuation<[PeerEndpoint], Never>?, [Task<Void, Never>])? in
            guard result == nil else { return nil }
            result = endpoints
            let continuation = self.continuation
            self.continuation = nil
            let tasks = self.tasks
            self.tasks = []
            return (continuation, tasks)
        }
        guard let resolution else { return }
        resolution.0?.resume(returning: endpoints)
        resolution.1.forEach { $0.cancel() }
    }
}
