import Foundation
import HydrangeaPluginClaude
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

@testable import NucleicCore

/// Companion item E1, Part B's wiring (HYDRANGEA_CREDENTIAL_VAULT_PLAN §4.1.5, §4.1.6): the T5
/// predicate, the path-policy setting, the model-proxy host's container leases, and, on Darwin, the
/// plugin's `ClaudeModelProxy` with the app's host over a real `ApprovalServerRegistry` on a temp
/// socket. Nothing here reaches a network: the two requests sent through the real socket are
/// answered by the path guard itself. Every credential is a sentinel built at run time and no
/// assertion prints one.
@Suite("Claude container login (E1), the app's wiring", .isolatedContainerSettings)
struct ClaudeContainerLoginE1Tests {
    private static func sentinel(_ label: String) -> String { "SENT-\(label)-\(UUID().uuidString)" }

    // MARK: The path-policy setting (table EP)

    @Test("EP: the path policy reads observe as .observe and anything else, absent included, as .enforce")
    func pathPolicyReadsObserveOnly() {
        let key = ContainerServiceSettings.claudeTokenProxyPathPolicyKey
        let defaults = ContainerServiceSettings.defaults
        #expect(key == "nucleic.claude.tokenProxy.pathPolicy")

        #expect(ContainerServiceSettings.claudeTokenProxyPathPolicy == .enforce)  // absent

        defaults.set("observe", forKey: key)
        #expect(ContainerServiceSettings.claudeTokenProxyPathPolicy == .observe)

        for other in ["enforce", "", "OBSERVE", "Observe", " observe", "log-only", "nonsense"] {
            defaults.set(other, forKey: key)
            #expect(ContainerServiceSettings.claudeTokenProxyPathPolicy == .enforce, "\(other)")
        }
        defaults.set(true, forKey: key)  // not a string
        #expect(ContainerServiceSettings.claudeTokenProxyPathPolicy == .enforce)

        defaults.removeObject(forKey: key)
        #expect(ContainerServiceSettings.claudeTokenProxyPathPolicy == .enforce)
    }

    // MARK: Tenancy T5's predicate

    @Test("T5: claudeContainerLoginProxied is true with the lever absent on a host with the container listener, false with the lever off, false without a listener")
    func theLoginProxiedPredicate() {
        let key = ContainerServiceSettings.claudeTokenProxyEnabledKey
        let defaults = ContainerServiceSettings.defaults
        let hosts = ApprovalServerRegistry.hostsContainerTokenProxy

        #if canImport(Network)
        #expect(hosts)
        #else
        #expect(!hosts)
        #endif

        #if !os(Windows)
        // Absent reads as on (the default) everywhere but Windows.
        defaults.removeObject(forKey: key)
        #expect(ContainerServiceSettings.claudeContainerLoginProxied == hosts)
        #endif

        defaults.set(false, forKey: key)
        #expect(!ContainerServiceSettings.claudeContainerLoginProxied)

        defaults.set(true, forKey: key)
        #expect(ContainerServiceSettings.claudeContainerLoginProxied == hosts)
    }

    // MARK: The model-proxy host's container leases

    @Test("ES4: the app's model-proxy host has container leases exactly where the registry can listen")
    func containerLeasesFollowTheRegistrysAbilityToListen() async {
        let registry = ApprovalServerRegistry()
        let withRegistry = ClaudeModelProxyHost.nucleic(
            oauthTokenProvider: nil, approvalServerRegistry: registry, host: nil)
        #expect((withRegistry.containerLeases != nil) == ApprovalServerRegistry.hostsContainerTokenProxy)

        let withoutRegistry = ClaudeModelProxyHost.nucleic(
            oauthTokenProvider: nil, approvalServerRegistry: nil, host: nil)
        #expect(withoutRegistry.containerLeases == nil)
    }

    // MARK: ES6's retry condition

    @Test("ES6: only a failed start is retried; an invalidated acquisition (a teardown ran meanwhile), a conflict and a lease are final")
    func onlyAFailedStartIsRetried() {
        #expect(ApprovalServerRegistry.retriesAcquisition(after: .failed("bind failed")))
        #expect(ApprovalServerRegistry.retriesAcquisition(after: .failed("")))
        #expect(!ApprovalServerRegistry.retriesAcquisition(after: .invalidated))
        #expect(!ApprovalServerRegistry.retriesAcquisition(after: .aliasConflict("other path")))
        #expect(!ApprovalServerRegistry.retriesAcquisition(after: .leased(generation: 1)))
    }

    #if canImport(Network)
    // MARK: The registry's guard wiring over a real socket (Darwin)

    private final class LogRecorder: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) { lock.withLock { stored.append(message) } }
        func mentions(_ text: String) -> Bool { lines.contains { $0.contains(text) } }
    }

    @Test("ES7 and EP: a proxied spawn holds no credential, and through the real socket HEAD /api/hello gets 200 and GET /v1/models 403, with no network",
          .timeLimit(.minutes(1)))
    func aProxiedSpawnAndTheGuardOverARealSocket() async throws {
        let token = Self.sentinel("access")
        let socketPath = "/tmp/nuc-e1-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: socketPath) }
        let registry = ApprovalServerRegistry()
        let log = LogRecorder()
        var host = ClaudeModelProxyHost.nucleic(
            oauthTokenProvider: { token }, approvalServerRegistry: registry, host: nil)
        host.log = log
        host.tokenProxyEnabled = { true }
        let proxy = ClaudeModelProxy(host: host)
        let spec = ContainerSpec(
            name: "e1-container", image: "image", mounts: [], workdir: "/w", env: [:],
            idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/writable",
            relayedSockets: [.proxy(hostPath: socketPath)])

        let spawn: [String: String]
        do {
            spawn = try await proxy.containerSpawnEnvironment(
                ["CLAUDE_CODE_OAUTH_TOKEN": token, "PATH": "/usr/bin"], session: SessionID.generate(),
                model: "claude-sonnet-5-5", container: "e1-container", spec: spec)
        } catch {
            await proxy.shutdown()
            throw error
        }

        // ES7: the spawn environment holds no sentinel, only the public stand-in.
        let holdsTheToken = spawn.values.contains { $0.contains(token) }
        #expect(!holdsTheToken)
        #expect(spawn["CLAUDE_CODE_OAUTH_TOKEN"] == "proxied-login-stand-in")
        #expect(spawn["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1")
        #expect(spawn["ANTHROPIC_BASE_URL"] == host.containerBaseURL)
        #expect(spawn["PATH"] == "/usr/bin")

        // The registry's wiring: its listener is guarded without any seam to a fake upstream.
        let hello = try await Self.unixRequest(socketPath: socketPath, line: "HEAD /api/hello")
        let models = try await Self.unixRequest(socketPath: socketPath, line: "GET /v1/models")
        await proxy.shutdown()

        #expect(hello == 200)
        #expect(models == 403)
        #expect(!log.mentions(token))
    }

    // MARK: ES6: one retry before a transient acquire failure is reported

    @Test("ES6: a start that fails once is retried once after the short delay and then leased; a start that fails twice is reported as not listening, after the delay",
          .timeLimit(.minutes(1)))
    func aTransientAcquireFailureIsRetriedOnce() async throws {
        let fm = FileManager.default
        let delay: UInt64 = 400_000_000
        let seconds = Double(delay) / 1_000_000_000

        // The socket's parent is a regular file, so the bind fails; a task turns it into a
        // directory shortly after, well inside the retry delay.
        func parent() -> String { "/tmp/nuc-e1r-\(UUID().uuidString.prefix(8))" }

        let recovering = parent()
        try Data("in the way".utf8).write(to: URL(fileURLWithPath: recovering))
        defer { try? fm.removeItem(atPath: recovering) }
        let registry = ApprovalServerRegistry(acquireRetryDelayNanos: delay)
        let repair = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            // `FileManager` is not Sendable: the task takes the shared instance itself.
            try? FileManager.default.removeItem(atPath: recovering)
            try? FileManager.default.createDirectory(
                atPath: recovering, withIntermediateDirectories: true)
        }
        let grant = await registry.acquireTokenProxyKeyed(
            for: "e1-retry", socketPath: recovering + "/proxy.sock", tokenProvider: { "tok" })
        await repair.value
        #expect(grant.listening)
        await registry.releaseTokenProxy(for: "e1-retry")

        // Never repaired: both attempts fail, the grant says so, and the second came after the delay.
        let blocked = parent()
        try Data("in the way".utf8).write(to: URL(fileURLWithPath: blocked))
        defer { try? fm.removeItem(atPath: blocked) }
        let started = Date()
        let refused = await registry.acquireTokenProxyKeyed(
            for: "e1-blocked", socketPath: blocked + "/proxy.sock", tokenProvider: { "tok" })
        let elapsed = Date().timeIntervalSince(started)
        #expect(!refused.listening)
        #expect(elapsed >= seconds * 0.9)
        // Bounded: one retry, not a loop.
        #expect(elapsed < seconds * 10)
    }

    /// One HTTP/1.1 request with no body over an `AF_UNIX` socket, `Connection: close`; the status.
    private static func unixRequest(socketPath: String, line: String) async throws -> Int {
        let request = Data("\(line) HTTP/1.1\r\nHost: proxy\r\nConnection: close\r\n\r\n".utf8)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { return continuation.resume(throwing: POSIXError(.EIO)) }
                defer { close(fd) }
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let pathBytes = Array(socketPath.utf8)
                let capacity = MemoryLayout.size(ofValue: addr.sun_path)
                withUnsafeMutablePointer(to: &addr.sun_path) { raw in
                    raw.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                        for (i, b) in pathBytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                        dst[pathBytes.count] = 0
                    }
                }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard rc == 0 else {
                    return continuation.resume(
                        throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                }
                request.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let n = write(fd, base + offset, raw.count - offset)
                        if n > 0 { offset += n } else { break }
                    }
                }
                var received = Data()
                var buffer = [UInt8](repeating: 0, count: 1 << 16)
                while true {
                    let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 1 << 16) }
                    if n > 0 { received.append(contentsOf: buffer[0..<n]) } else { break }
                }
                let statusLine = String(decoding: received.prefix(64), as: UTF8.self)
                    .components(separatedBy: "\r\n").first ?? ""
                let status = statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) }
                continuation.resume(returning: status ?? -1)
            }
        }
    }
    #endif
}
