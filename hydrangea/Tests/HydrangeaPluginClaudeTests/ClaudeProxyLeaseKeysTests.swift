import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import HydrangeaRuntime

@testable import HydrangeaPluginClaude

// The model proxy's per-lease keys: unique, prefixed, reference-counted per lessee, resolved in
// constant time against every entry, and never shown by the table's own description.

struct ClaudeProxyLeaseKeysTests {
    @Test func issuedKeysAreUniqueAndCarryPrefix() {
        let keys = ClaudeProxyLeaseKeys()
        var seen: Set<String> = []
        for index in 0..<64 {
            let key = keys.issue(lessee: "lessee-\(index)")
            #expect(key.hasPrefix("hpl1_"))
            #expect(key.hasPrefix(ClaudeProxyLeaseKeys.keyPrefix))
            // 32 bytes in base64url without padding: 43 characters after the prefix.
            let body = key.dropFirst(ClaudeProxyLeaseKeys.keyPrefix.count)
            #expect(body.count == 43)
            #expect(!body.contains("="))
            #expect(!body.contains("+"))
            #expect(!body.contains("/"))
            seen.insert(key)
        }
        #expect(seen.count == 64)
        #expect(keys.count == 64)
    }

    @Test func refcountedIssueAndRevoke() throws {
        let keys = ClaudeProxyLeaseKeys()
        let first = keys.issue(lessee: "anthropic|session-a")
        let second = keys.issue(lessee: "anthropic|session-a")
        #expect(first == second, "a held lessee gets its existing key")
        #expect(keys.key(for: "anthropic|session-a") == first)
        #expect(keys.count == 1)

        keys.revoke(lessee: "anthropic|session-a")
        #expect(keys.key(for: "anthropic|session-a") == first, "one holder remains")
        #expect(keys.resolve(presented: first) != nil)

        keys.revoke(lessee: "anthropic|session-a")
        #expect(keys.key(for: "anthropic|session-a") == nil)
        #expect(keys.resolve(presented: first) == nil)
        #expect(keys.count == 0)

        // A lessee issued again after it reached zero gets a new key.
        let third = keys.issue(lessee: "anthropic|session-a")
        #expect(third != first)

        // Revoking an unknown lessee is a no-op.
        keys.revoke(lessee: "never-issued")
        #expect(keys.count == 1)

        keys.revokeAll()
        #expect(keys.count == 0)
        #expect(keys.resolve(presented: third) == nil)
    }

    @Test func resolveVisitsEveryEntry() throws {
        let keys = ClaudeProxyLeaseKeys()
        let issued = (0..<5).map { keys.issue(lessee: "lessee-\($0)") }
        for presented in [issued[0], issued[2], issued[4], "hpl1_not-a-key", ""] {
            var compared = 0
            _ = keys.resolve(presented: presented, onCompare: { compared += 1 })
            #expect(compared == 5, "every entry is compared, whichever matched")
        }
        let leaseIDs = issued.compactMap { keys.resolve(presented: $0) }
        #expect(leaseIDs.count == 5)
        #expect(Set(leaseIDs).count == 5)
        for (index, leaseID) in leaseIDs.enumerated() {
            #expect(leaseID != issued[index], "the lease id is not the secret")
            #expect(!leaseID.contains(ClaudeProxyLeaseKeys.keyPrefix))
            #expect(UUID(uuidString: leaseID) != nil)
        }
        #expect(keys.lessee(presented: issued[3]) == "lessee-3")
        #expect(keys.resolve(presented: "hpl1_not-a-key") == nil)
        #expect(keys.resolve(presented: issued[1] + "x") == nil)
    }

    @Test func revokedKeyNoLongerResolves() {
        let keys = ClaudeProxyLeaseKeys()
        let kept = keys.issue(lessee: "kept")
        let revoked = keys.issue(lessee: "revoked")
        let keptLease = keys.resolve(presented: kept)
        #expect(keptLease != nil)
        #expect(keys.resolve(presented: revoked) != nil)

        keys.revoke(lessee: "revoked")
        #expect(keys.resolve(presented: revoked) == nil)
        #expect(keys.lessee(presented: revoked) == nil)
        #expect(keys.resolve(presented: kept) == keptLease, "the other lease is untouched")
    }

    @Test func everIssuedSurvivesRevocation() {
        let keys = ClaudeProxyLeaseKeys()
        #expect(!keys.hasEverIssued)
        #expect(keys.resolve(presented: "hpl1_x") == nil)
        keys.revoke(lessee: "nobody")
        #expect(!keys.hasEverIssued, "nothing issued, nothing revoked")

        _ = keys.issue(lessee: "a")
        #expect(keys.hasEverIssued)
        keys.revoke(lessee: "a")
        #expect(keys.count == 0)
        #expect(keys.hasEverIssued, "revoking a key does not undo having issued one")
        keys.revokeAll()
        #expect(keys.hasEverIssued, "nor does revokeAll")
    }

    @Test func descriptionNeverContainsTheKey() {
        let keys = ClaudeProxyLeaseKeys()
        let key = keys.issue(lessee: "anthropic|session-description")
        let body = String(key.dropFirst(ClaudeProxyLeaseKeys.keyPrefix.count))
        var dumped = ""
        dump(keys, to: &dumped)
        let renderings = [
            String(describing: keys), String(reflecting: keys), "\(keys)", dumped,
            String(describing: ClaudeContainerModelProxyGrant(listening: true, leaseKey: key)),
            String(reflecting: ClaudeContainerModelProxyGrant(listening: true, leaseKey: key)),
        ]
        for rendering in renderings {
            #expect(!rendering.contains(key))
            #expect(!rendering.contains(body))
            #expect(!rendering.contains("anthropic|session-description"))
        }
        #expect(String(describing: keys).contains("redacted"))
    }
}

// MARK: - Fixtures for the lease-key transport tests (ClaudeTokenProxyTransportTests)

/// Every line the proxy logs.
final class LeaseKeyRecordingLog: HydrangeaLogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    func log(_ level: HydrangeaLogLevel, _ message: String) {
        record(message)
    }
    func record(_ line: String) {
        lock.withLock { recorded.append(line) }
    }
    var lines: [String] { lock.withLock { recorded } }
}

/// What reached the upstream: one header list per call.
final class LeaseKeyUpstreamRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[(name: String, value: String)]] = []

    var count: Int { lock.withLock { calls.count } }
    var headers: [[(name: String, value: String)]] { lock.withLock { calls } }

    var upstream: ClaudeTokenProxy.Upstream {
        { [self] request in
            lock.withLock { calls.append(request.headers) }
            return ClaudeTokenProxy.UpstreamResponse(
                status: 200, headers: [], body: AsyncThrowingStream { $0.finish() })
        }
    }
}

/// A proxy with its own listener label (so its refusals do not mark the process-wide model-proxy
/// label) and an optional recording log.
func leaseKeyProxy(
    label: String, tokenProvider: @escaping ClaudeTokenProxy.TokenProvider = { "fresh" },
    upstream: @escaping ClaudeTokenProxy.Upstream, log: LeaseKeyRecordingLog? = nil
) -> ClaudeTokenProxy {
    var limits = ClaudeTokenProxy.LimitPolicy.phase1
    limits.listenerLabel = label
    return ClaudeTokenProxy(
        tokenProvider: tokenProvider, upstream: upstream, limitPolicy: limits,
        log: log ?? LeaseKeyRecordingLog())
}

/// A unique listener label for one test.
func leaseKeyTestLabel(_ name: String) -> String {
    "test-lease-\(name)-\(UUID().uuidString.prefix(8))"
}

/// The in-memory serve path's reader: the whole request in one read.
final class LeaseKeyOneShotReader: ByteReader, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    init(_ text: String) { chunks = [Data(text.utf8)] }
    func read() async -> Data? { lock.withLock { chunks.isEmpty ? nil : chunks.removeFirst() } }
}

/// The in-memory serve path's writer.
final class LeaseKeyRecordingWriter: ByteWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    func write(_ data: Data) async { lock.withLock { buffer.append(data) } }
    func close() async {}
    var text: String { lock.withLock { String(decoding: buffer, as: UTF8.self) } }
}

/// A short socket path of its own under /tmp, removed (with its lock file) by `cleanUp`.
func leaseKeySocketPath() -> String {
    "/tmp/nuc-lk-\(UUID().uuidString.prefix(8)).sock"
}

func leaseKeyRemoveSocket(_ path: String) {
    try? FileManager.default.removeItem(atPath: path)
    try? FileManager.default.removeItem(atPath: path + ".lock")
}

// MARK: - Unix-socket exchange for the lease-key transport tests

/// One raw HTTP request over the Unix socket at `path`, read until the peer closes (5 s receive
/// timeout). Empty when the connection fails.
func leaseKeyUnixExchange(path: String, request: String) -> String {
    #if canImport(Glibc)
    let streamType = Int32(SOCK_STREAM.rawValue)
    #else
    let streamType = SOCK_STREAM
    #endif
    let fd = socket(AF_UNIX, streamType, 0)
    guard fd >= 0 else { return "" }
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    withUnsafeMutablePointer(to: &address.sun_path) {
        $0.withMemoryRebound(to: CChar.self, capacity: capacity) { dest in
            for (index, byte) in path.utf8CString.enumerated() { dest[index] = byte }
        }
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return "" }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    let bytes = Array(request.utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count <= 0 { break }
        received.append(buffer, count: count)
    }
    return String(decoding: received, as: UTF8.self)
}
