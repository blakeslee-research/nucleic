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
