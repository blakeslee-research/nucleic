import Foundation
import Testing

@testable import HydrangeaPluginClaude
@testable import NucleicCore

/// The proxy's in-memory byte-stream doubles, kept app-side under their old names when the proxy's
/// suite moved into the Claude plugin's tests: the app's attribution tests
/// (`BrokerCredentialAttributionTests`) drive the proxy through them.
enum ClaudeTokenProxyTests {
    // NSLock is unavailable from async contexts, so each double's locked step is a synchronous helper.
    final class ScriptedReader: ByteReader, @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data]
        init(_ chunks: [Data]) { self.chunks = chunks }
        func read() async -> Data? { next() }
        private func next() -> Data? {
            lock.lock(); defer { lock.unlock() }
            return chunks.isEmpty ? nil : chunks.removeFirst()
        }
    }

    final class CollectingWriter: ByteWriter, @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        func write(_ d: Data) async { append(d) }
        func close() async {}
        private func append(_ d: Data) { lock.lock(); buffer.append(d); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: buffer, as: UTF8.self) }
    }
}

/// The app's shared container token-proxy listener (split from the proxy's own suite when the proxy
/// moved into the Claude plugin, A2 P8): the registry owns its lease lifetime.
struct ClaudeTokenProxyRegistryTests {
    #if canImport(Network)
    @Test func sharedContainerProxyLivesUntilFinalLeaseReleases() async throws {
        // AF_UNIX paths are capped at ~104 bytes on Darwin. Production uses the deliberately short
        // Nucleic/run path; keep this fixture short too instead of nesting under macOS's long
        // per-user temporary-directory prefix.
        let path = "/tmp/nuc-proxy-\(UUID().uuidString.prefix(8)).sock"
        let registry = ApprovalServerRegistry()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let first = await registry.acquireTokenProxy(
            for: "shared", socketPath: path, tokenProvider: { "token" })
        let second = await registry.acquireTokenProxy(
            for: "shared", socketPath: path, tokenProvider: { "token" })
        #expect(first && second)
        #expect(FileManager.default.fileExists(atPath: path))

        await registry.releaseTokenProxy(for: "shared")
        #expect(FileManager.default.fileExists(atPath: path))
        await registry.releaseTokenProxy(for: "shared")
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    // A1 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md: a lease is not liveness, a repair keeps the
    // lease count, and teardown leaves nothing a late bind could resurrect.

    @Test func removedSocketIsNotActiveAndTheHoldersRetryRepairsWithoutInflatingLeases() async throws {
        let path = "/tmp/nuc-proxy-\(UUID().uuidString.prefix(8)).sock"
        let registry = ApprovalServerRegistry()
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".lock")
        }
        #expect(await registry.acquireTokenProxy(for: "box", socketPath: path, tokenProvider: { "token" }))
        #expect(await registry.tokenProxyIsActive(for: "box"))
        let before = try #require(await registry.tokenProxySnapshot(for: "box"))

        // The relay can no longer reach the listener, though its lease is still held.
        try FileManager.default.removeItem(atPath: path)
        #expect(!(await registry.tokenProxyIsActive(for: "box")))
        #expect(await registry.tokenProxySnapshot(for: "box")?.leases == 1)

        // What the backend does next: acquire again. The listener is rebuilt in place.
        #expect(await registry.acquireTokenProxy(for: "box", socketPath: path, tokenProvider: { "token" }))
        let after = try #require(await registry.tokenProxySnapshot(for: "box"))
        #expect(after.leases == 1)
        #expect(after.unacknowledgedLeases == 0)
        #expect(after.generation > before.generation)
        #expect(await registry.tokenProxyIsActive(for: "box"))

        await registry.releaseTokenProxy(for: "box")
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(await registry.tokenProxySnapshot(for: "box") == nil)
    }

    @Test func teardownRacingAnAcquisitionNeverLeavesAListener() async throws {
        for _ in 0..<10 {
            let path = "/tmp/nuc-proxy-\(UUID().uuidString.prefix(8)).sock"
            let registry = ApprovalServerRegistry()
            async let acquired = registry.acquireTokenProxy(
                for: "box", socketPath: path, tokenProvider: { "token" })
            async let torn: Void = registry.teardown(containerName: "box")
            _ = await (acquired, torn)
            // Either the acquisition lost the race (invalidated) or it finished first and the
            // teardown removed it; never a listener the registry no longer tracks.
            if await registry.tokenProxySnapshot(for: "box") != nil {
                await registry.teardown(containerName: "box")
            }
            #expect(await registry.tokenProxySnapshot(for: "box") == nil)
            #expect(!FileManager.default.fileExists(atPath: path))
            #expect(!FileManager.default.fileExists(atPath: path + ".lock"))
        }
    }

    @Test func conflictingAliasesAreRefused() async throws {
        let path = "/tmp/nuc-proxy-\(UUID().uuidString.prefix(8)).sock"
        let other = "/tmp/nuc-proxy-\(UUID().uuidString.prefix(8)).sock"
        let registry = ApprovalServerRegistry()
        defer {
            for file in [path, other] {
                try? FileManager.default.removeItem(atPath: file)
                try? FileManager.default.removeItem(atPath: file + ".lock")
            }
        }
        #expect(await registry.acquireTokenProxy(for: "a", socketPath: path, tokenProvider: { "token" }))
        // /tmp is a symlink to /private/tmp on Darwin: the same physical path, the same listener.
        #expect(await registry.acquireTokenProxy(
            for: "a", socketPath: "/private" + path, tokenProvider: { "token" }))
        #expect(await registry.tokenProxySnapshot(for: "a")?.leases == 2)
        #expect(!(await registry.acquireTokenProxy(for: "b", socketPath: path, tokenProvider: { "token" })))
        #expect(!(await registry.acquireTokenProxy(for: "a", socketPath: other, tokenProvider: { "token" })))
        #expect(!FileManager.default.fileExists(atPath: other))
        await registry.stopAll()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(await registry.tokenProxySnapshot(for: "a") == nil)
    }
    #endif

    /// The app's translation lanes honor its own override keys (the plugin's suites use test keys).
    @Test func translationTargetsReadNucleicOverrideKeys() throws {
        let openAI = try #require(TranslationTarget.forSKU("gpt-6.1-sol", environment: { name in
            name == "NUCLEIC_TRANSLATION_OPENAI_UPSTREAM" ? "http://127.0.0.1:8123" : nil
        }))
        #expect(openAI.baseURL.absoluteString == "http://127.0.0.1:8123")
        let xAI = try #require(TranslationTarget.forSKU("grok-build", environment: { name in
            name == "NUCLEIC_TRANSLATION_XAI_UPSTREAM" ? "http://127.0.0.1:8124" : nil
        }))
        #expect(xAI.baseURL.absoluteString == "http://127.0.0.1:8124")
    }
}

#if canImport(Network)
/// Per-session lease keys on the shared container listener (owner decision 2026-11-11): each
/// session that leases the proxy gets its own key, and the registry issues, returns and revokes it
/// with the lease. Every test acquires and releases through `NucleicContainerModelProxyLeases`, the
/// adapter the backend leases through, so the key travels the production path; the proxy's key table
/// is only read to assert on the result.
struct ClaudeTokenProxyLeaseKeyWiringTests {
    private let first = SessionID(rawValue: "lease-key-first-\(UUID().uuidString.prefix(8))")
    private let second = SessionID(rawValue: "lease-key-second-\(UUID().uuidString.prefix(8))")

    /// Short, like the other socket tests: macOS caps a unix socket path at 104 bytes.
    private static func socketPath() -> String {
        "/tmp/nuc-proxy-\(UUID().uuidString.prefix(8)).sock"
    }

    private static func cleanUp(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".lock")
    }

    /// Typed as the protocol the backend calls through, not the concrete adapter: if the adapter's
    /// `acquireKeyed` signature ever drifts from the protocol's by a label, a call through the
    /// protocol silently gets its default (no key), and a test calling the concrete type would not
    /// notice.
    private func proxyLeases(_ registry: ApprovalServerRegistry) -> any ClaudeContainerModelProxyLeasing {
        NucleicContainerModelProxyLeases(registry: registry, credentialPort: nil)
    }

    private func lease(
        _ leases: any ClaudeContainerModelProxyLeasing, container: String = "box", path: String,
        session: SessionID?
    ) async -> ClaudeContainerModelProxyGrant {
        await leases.acquireKeyed(
            container: container, socketPath: path, target: nil, session: session,
            tokenProvider: { "token" })
    }

    @Test func twoSessionsInOneContainerGetDistinctKeys() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)

        let one = await lease(leases, path: path, session: first)
        let two = await lease(leases, path: path, session: second)
        #expect(one.listening && two.listening)
        let keyOne = try #require(one.leaseKey)
        let keyTwo = try #require(two.leaseKey)
        #expect(keyOne != keyTwo)
        #expect(keyOne.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix))
        #expect(keyTwo.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix))

        let proxy = try #require(await registry.tokenProxy(for: "box"))
        // `TokenProxyEntry.startListening` installed the leased observer before the first request.
        #expect(await proxy.hasLeasedCredentialObserver)
        #expect(proxy.leaseKeys.count == 2)
        let lesseeOne = try #require(proxy.leaseKeys.lessee(presented: keyOne))
        let lesseeTwo = try #require(proxy.leaseKeys.lessee(presented: keyTwo))
        #expect(lesseeOne != lesseeTwo)
        // The grant never prints the key.
        #expect(!String(describing: one).contains(keyOne))
        await registry.stopAll()
    }

    @Test func sessionlessLeasesShareOneKeyPerRoute() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)

        let a = await lease(leases, path: path, session: nil)
        let b = await lease(leases, path: path, session: nil)
        let named = await lease(leases, path: path, session: first)
        let shared = try #require(a.leaseKey)
        #expect(b.leaseKey == shared)
        #expect(named.leaseKey != shared)
        let proxy = try #require(await registry.tokenProxy(for: "box"))
        #expect(proxy.leaseKeys.count == 2)

        // Two holders: the first release keeps the key, the second revokes it.
        await leases.release(container: "box", target: nil, session: nil)
        #expect(proxy.leaseKeys.resolve(presented: shared) != nil)
        await leases.release(container: "box", target: nil, session: nil)
        #expect(proxy.leaseKeys.resolve(presented: shared) == nil)
        #expect(proxy.leaseKeys.count == 1)
        await registry.stopAll()
    }

    @Test func releaseRevokesKey() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)
        let keyOne = try #require(await lease(leases, path: path, session: first).leaseKey)
        let keyTwo = try #require(await lease(leases, path: path, session: second).leaseKey)
        let proxy = try #require(await registry.tokenProxy(for: "box"))
        #expect(proxy.leaseKeys.resolve(presented: keyOne) != nil)

        await leases.release(container: "box", target: nil, session: first)
        #expect(proxy.leaseKeys.resolve(presented: keyOne) == nil)
        #expect(proxy.leaseKeys.resolve(presented: keyTwo) != nil)
        #expect(proxy.leaseKeys.count == 1)
        #expect(await leases.isActive(container: "box", target: nil))

        await leases.release(container: "box", target: nil, session: second)
        #expect(proxy.leaseKeys.resolve(presented: keyTwo) == nil)
        #expect(proxy.leaseKeys.count == 0)
        #expect(await registry.tokenProxySnapshot(for: "box") == nil)
    }

    @Test func retryAcquireKeepsKey() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)
        let original = try #require(await lease(leases, path: path, session: first).leaseKey)
        let proxy = try #require(await registry.tokenProxy(for: "box"))

        // The relay can no longer reach the listener, though the lease is still held: the holder
        // is told no and acquires again (a lifecycle retry, where no new lease is recorded).
        try FileManager.default.removeItem(atPath: path)
        #expect(!(await leases.isActive(container: "box", target: nil)))
        let retried = await lease(leases, path: path, session: first)

        #expect(retried.listening)
        #expect(retried.leaseKey == original)
        #expect(await registry.tokenProxySnapshot(for: "box")?.leases == 1)
        #expect(await registry.tokenProxy(for: "box") === proxy)
        #expect(proxy.leaseKeys.count == 1)
        #expect(proxy.leaseKeys.resolve(presented: original) != nil)

        // One holder: a single release revokes the key (a second holder would have kept it).
        await leases.release(container: "box", target: nil, session: first)
        #expect(proxy.leaseKeys.resolve(presented: original) == nil)
        #expect(proxy.leaseKeys.count == 0)
    }

    @Test func listenerRepairDoesNotRevokeKeys() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)
        let keyOne = try #require(await lease(leases, path: path, session: first).leaseKey)
        let keyTwo = try #require(await lease(leases, path: path, session: second).leaseKey)
        let proxy = try #require(await registry.tokenProxy(for: "box"))
        let before = try #require(await registry.tokenProxySnapshot(for: "box"))
        #expect(await proxy.hasLeasedCredentialObserver)

        try FileManager.default.removeItem(atPath: path)
        #expect(!(await leases.isActive(container: "box", target: nil)))
        // One holder repairs the listener; the other has not re-acquired yet.
        let repaired = await lease(leases, path: path, session: first)
        let after = try #require(await registry.tokenProxySnapshot(for: "box"))

        #expect(after.generation > before.generation)
        #expect(repaired.leaseKey == keyOne)
        #expect(await registry.tokenProxy(for: "box") === proxy)
        // The repair restarted the same proxy, which still reports keyed serves to their session.
        #expect(await proxy.hasLeasedCredentialObserver)
        #expect(proxy.leaseKeys.count == 2)
        #expect(proxy.leaseKeys.resolve(presented: keyOne) != nil)
        #expect(proxy.leaseKeys.resolve(presented: keyTwo) != nil)
        await registry.stopAll()
    }

    @Test func teardownRevokesAllKeys() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)
        let keyOne = try #require(await lease(leases, path: path, session: first).leaseKey)
        let keyTwo = try #require(await lease(leases, path: path, session: second).leaseKey)
        let proxy = try #require(await registry.tokenProxy(for: "box"))
        #expect(proxy.leaseKeys.count == 2)

        await registry.teardown(containerName: "box")
        #expect(proxy.leaseKeys.resolve(presented: keyOne) == nil)
        #expect(proxy.leaseKeys.resolve(presented: keyTwo) == nil)
        #expect(proxy.leaseKeys.count == 0)
    }

    @Test func stopAllRevokesEveryContainersKeys() async throws {
        let pathA = Self.socketPath()
        let pathB = Self.socketPath()
        defer { Self.cleanUp(pathA); Self.cleanUp(pathB) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)
        let keyA = try #require(await lease(leases, container: "a", path: pathA, session: first).leaseKey)
        let keyB = try #require(await lease(leases, container: "b", path: pathB, session: second).leaseKey)
        let proxyA = try #require(await registry.tokenProxy(for: "a"))
        let proxyB = try #require(await registry.tokenProxy(for: "b"))

        await registry.stopAll()
        #expect(proxyA.leaseKeys.resolve(presented: keyA) == nil)
        #expect(proxyB.leaseKeys.resolve(presented: keyB) == nil)
        #expect(proxyA.leaseKeys.count == 0 && proxyB.leaseKeys.count == 0)
    }

    @Test func leaseKeyModeFollowsTheSetting() async throws {
        let suiteName = "lease-key-mode-\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        // Unset: legacy mode (a request without a key is still admitted).
        let legacyPath = Self.socketPath()
        defer { Self.cleanUp(legacyPath) }
        let legacyRegistry = ApprovalServerRegistry()
        await ContainerServiceSettings.withDefaults(suite) {
            #expect(!ContainerServiceSettings.claudeTokenProxyRequireLeaseKey)
            _ = await lease(proxyLeases(legacyRegistry), path: legacyPath, session: first)
        }
        #expect(await legacyRegistry.tokenProxy(for: "box")?.leaseKeyMode == .legacyAllowsAbsent)
        await legacyRegistry.stopAll()

        // Set: required mode.
        let requiredPath = Self.socketPath()
        defer { Self.cleanUp(requiredPath) }
        let requiredRegistry = ApprovalServerRegistry()
        suite.set(true, forKey: ContainerServiceSettings.claudeTokenProxyRequireLeaseKeyKey)
        await ContainerServiceSettings.withDefaults(suite) {
            #expect(ContainerServiceSettings.claudeTokenProxyRequireLeaseKey)
            _ = await lease(proxyLeases(requiredRegistry), path: requiredPath, session: first)
        }
        #expect(await requiredRegistry.tokenProxy(for: "box")?.leaseKeyMode == .required)
        await requiredRegistry.stopAll()
    }

    /// Collects what the leased observer reports through its injected `emit`. This test never
    /// installs the process-wide `BrokerCredentialTap`, which `BrokerCredentialAttributionTests`
    /// also installs: two suites installing it would race.
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SessionID] = []
        func add(_ session: SessionID) { lock.withLock { items.append(session) } }
        var sessions: [SessionID] { lock.withLock { items } }
    }

    /// A lease whose key was revoked while the lease stayed (the registry's retry path finds no key
    /// for a live lease) gets a key the table accepts, with balanced holders: one release revokes it.
    @Test func retryAcquireWithNoKeyForALiveLeaseIssuesOne() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)
        let original = try #require(await lease(leases, path: path, session: first).leaseKey)
        let proxy = try #require(await registry.tokenProxy(for: "box"))
        let lessee = try #require(proxy.leaseKeys.lessee(presented: original))

        // Something revoked the key, though the lease stays (see the retry path's comment).
        proxy.leaseKeys.revoke(lessee: lessee)
        #expect(proxy.leaseKeys.resolve(presented: original) == nil)
        #expect(proxy.leaseKeys.key(for: lessee) == nil)

        // The holder is told the listener is down and acquires again: a retry, no new lease.
        try FileManager.default.removeItem(atPath: path)
        #expect(!(await leases.isActive(container: "box", target: nil)))
        let retried = await lease(leases, path: path, session: first)

        #expect(retried.listening)
        #expect(await registry.tokenProxySnapshot(for: "box")?.leases == 1)
        let reissued = try #require(retried.leaseKey)
        #expect(reissued.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix))
        #expect(proxy.leaseKeys.resolve(presented: reissued) != nil, "the table accepts it")
        #expect(proxy.leaseKeys.count == 1)

        // Balanced: the one live lease is the one holder, so one release revokes the key.
        await leases.release(container: "box", target: nil, session: first)
        #expect(proxy.leaseKeys.resolve(presented: reissued) == nil)
        #expect(proxy.leaseKeys.count == 0)
    }

    @Test func aKeyedCredentialIsAttributedToItsOwnSessionOnly() async throws {
        let path = Self.socketPath()
        defer { Self.cleanUp(path) }
        let registry = ApprovalServerRegistry()
        let leases = proxyLeases(registry)
        let keyOne = try #require(await lease(leases, path: path, session: first).leaseKey)
        let keyTwo = try #require(await lease(leases, path: path, session: second).leaseKey)
        let sessionless = try #require(await lease(leases, path: path, session: nil).leaseKey)
        let proxy = try #require(await registry.tokenProxy(for: "box"))
        let lesseeOne = try #require(proxy.leaseKeys.lessee(presented: keyOne))
        let lesseeTwo = try #require(proxy.leaseKeys.lessee(presented: keyTwo))
        let lesseeSessionless = try #require(proxy.leaseKeys.lessee(presented: sessionless))
        let heard = Heard()
        let observe = try #require(
            await registry.leasedCredentialObserver(for: "box", emit: { session, _, _ in
                heard.add(session)
            }))
        let consumer = ClaudeTokenProxy.credentialConsumer

        // Each lessee's serve reaches its own session and nobody else.
        observe(consumer, lesseeOne)
        #expect(heard.sessions == [first])
        observe(consumer, lesseeTwo)
        #expect(heard.sessions == [first, second])
        // A sessionless lease's key and a lessee nobody holds report nothing.
        observe(consumer, lesseeSessionless)
        observe(consumer, "anthropic|session:never-leased")
        #expect(heard.sessions == [first, second])

        // A session that released no longer resolves to itself.
        await leases.release(container: "box", target: nil, session: first)
        observe(consumer, lesseeOne)
        #expect(heard.sessions == [first, second])
        await registry.stopAll()
    }
}
#endif
