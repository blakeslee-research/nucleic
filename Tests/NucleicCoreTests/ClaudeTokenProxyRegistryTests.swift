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
