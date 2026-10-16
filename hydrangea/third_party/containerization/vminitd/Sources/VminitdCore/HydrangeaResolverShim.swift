//===----------------------------------------------------------------------===//
// [Nucleic vendored patch #22] Guest resolver shim.
//
// A stub resolver on 127.0.0.53:53 (UDP, plus TCP for truncated answers). Session
// containers share vminitd's network namespace (their OCI namespaces are cgroup,
// ipc, mount, pid and uts), so vminitd binds it directly. `ConfigureDns` with
// `capture` set starts the shim, forwards to the nameservers the host passed and
// writes `nameserver 127.0.0.53` into the container's resolv.conf.
//
// For every reply the shim parses the question and the A, AAAA and CNAME answers and
// hands them to `emit` BEFORE the reply is written back to the client. vminitd wires
// `emit` to the GateEvents stream (HydrangeaGate.emitResolver), so a connect that uses
// an answer follows that answer on the same ordered stream.
//
// Depends only on Foundation + libc so it compiles standalone with swiftc for the QEMU
// suite (os/kernel/test/vminitd-gate/), like HydrangeaGate.swift.
//===----------------------------------------------------------------------===//

#if os(Linux)
import Foundation
#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

// Glibc imports SOCK_* as an enum, Musl as plain Int32.
#if canImport(Musl)
private let hgSockCloexec: Int32 = SOCK_CLOEXEC
private let hgSockDgram: Int32 = SOCK_DGRAM | SOCK_CLOEXEC
private let hgSockStream: Int32 = SOCK_STREAM | SOCK_CLOEXEC
#else
private let hgSockCloexec = Int32(SOCK_CLOEXEC.rawValue)
private let hgSockDgram = Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue)
private let hgSockStream = Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue)
#endif

public enum HydrangeaDNSWire {
    /// What the shim learned from one reply.
    public struct Answer: Sendable, Equatable {
        public var qname: String
        public var qtype: UInt16
        /// CNAME targets in answer order; the last one is the canonical name.
        public var cnameChain: [String]
        /// A and AAAA addresses in answer order, in text form.
        public var addresses: [String]
        /// Smallest TTL among the A, AAAA and CNAME answers (0 when there are none).
        public var ttlSeconds: UInt32
        public var rcode: UInt8
        public var truncated: Bool

        public init(
            qname: String, qtype: UInt16, cnameChain: [String] = [], addresses: [String] = [],
            ttlSeconds: UInt32 = 0, rcode: UInt8 = 0, truncated: Bool = false
        ) {
            self.qname = qname
            self.qtype = qtype
            self.cnameChain = cnameChain
            self.addresses = addresses
            self.ttlSeconds = ttlSeconds
            self.rcode = rcode
            self.truncated = truncated
        }
    }

    private static func be16(_ m: [UInt8], _ o: Int) -> Int { Int(m[o]) << 8 | Int(m[o + 1]) }
    private static func be32(_ m: [UInt8], _ o: Int) -> UInt32 {
        UInt32(m[o]) << 24 | UInt32(m[o + 1]) << 16 | UInt32(m[o + 2]) << 8 | UInt32(m[o + 3])
    }

    /// Decode a (possibly compressed) name at `offset`. Returns the lowercase dotted name
    /// without a trailing dot ("." for the root) and the offset just past the name's first
    /// encoding (the pointer, if it starts with one).
    static func readName(_ m: [UInt8], _ offset: Int) -> (name: String, next: Int)? {
        var labels: [String] = []
        var pos = offset
        var next: Int?
        var jumps = 0
        var total = 0
        while true {
            guard pos < m.count else { return nil }
            let len = Int(m[pos])
            if len == 0 {
                if next == nil { next = pos + 1 }
                break
            }
            if len & 0xC0 == 0xC0 {
                guard pos + 1 < m.count else { return nil }
                if next == nil { next = pos + 2 }
                jumps += 1
                guard jumps <= 32 else { return nil }
                pos = (len & 0x3F) << 8 | Int(m[pos + 1])
                continue
            }
            guard len & 0xC0 == 0, pos + 1 + len <= m.count else { return nil }
            total += len + 1
            guard total <= 255 else { return nil }
            labels.append(String(decoding: m[(pos + 1)..<(pos + 1 + len)], as: UTF8.self).lowercased())
            pos += 1 + len
        }
        return (labels.isEmpty ? "." : labels.joined(separator: "."), next ?? pos)
    }

    /// Parse a DNS reply. Returns nil unless it is a response with at least one question.
    /// A reply that is cut off inside the answer section yields what was read so far.
    public static func parseResponse(_ m: [UInt8]) -> Answer? {
        guard m.count >= 12, m[2] & 0x80 != 0 else { return nil }
        let qd = be16(m, 4)
        var an = be16(m, 6)
        guard qd >= 1, let q = readName(m, 12), q.next + 4 <= m.count else { return nil }
        var answer = Answer(
            qname: q.name, qtype: UInt16(be16(m, q.next)), rcode: m[3] & 0x0F,
            truncated: m[2] & 0x02 != 0)
        var pos = q.next + 4
        for _ in 1..<qd {
            guard let skipped = readName(m, pos), skipped.next + 4 <= m.count else { return answer }
            pos = skipped.next + 4
        }
        var ttl: UInt32?
        while an > 0 {
            an -= 1
            guard let owner = readName(m, pos), owner.next + 10 <= m.count else { break }
            let type = be16(m, owner.next)
            let rrTTL = be32(m, owner.next + 4)
            let rdlen = be16(m, owner.next + 8)
            let rdata = owner.next + 10
            guard rdata + rdlen <= m.count else { break }
            switch type {
            case 1 where rdlen == 4:
                answer.addresses.append(m[rdata..<(rdata + 4)].map(String.init).joined(separator: "."))
                ttl = min(ttl ?? rrTTL, rrTTL)
            case 28 where rdlen == 16:
                var buf = [CChar](repeating: 0, count: 64)
                let text: String? = m[rdata..<(rdata + 16)].withUnsafeBytes { raw in
                    inet_ntop(AF_INET6, raw.baseAddress, &buf, socklen_t(buf.count)) == nil
                        ? nil : String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                }
                if let text { answer.addresses.append(text) }
                ttl = min(ttl ?? rrTTL, rrTTL)
            case 5:
                if let target = readName(m, rdata) {
                    answer.cnameChain.append(target.name)
                    ttl = min(ttl ?? rrTTL, rrTTL)
                }
            default:
                break
            }
            pos = rdata + rdlen
        }
        answer.ttlSeconds = ttl ?? 0
        return answer
    }

    /// A SERVFAIL reply to `query` (header plus the first question), or nil when the query
    /// is too malformed to answer.
    public static func servfail(for query: [UInt8]) -> [UInt8]? {
        guard query.count >= 12, be16(query, 4) >= 1, let q = readName(query, 12),
            q.next + 4 <= query.count
        else { return nil }
        var out = Array(query[0..<(q.next + 4)])
        out[2] = 0x80 | (query[2] & 0x01)  // QR, opcode 0, RD echoed
        out[3] = 0x80 | 0x02  // RA, rcode SERVFAIL
        out[4] = 0; out[5] = 1  // one question
        for i in 6..<12 { out[i] = 0 }
        return out
    }
}

public final class HydrangeaResolverShim: @unchecked Sendable {
    public static let listenAddress = "127.0.0.53"

    /// The shim vminitd runs. Its answers go to the GateEvents stream.
    public static let shared = HydrangeaResolverShim(emit: {
        HydrangeaGate.shared.emitResolver(
            qname: $0.qname, qtype: $0.qtype, cnameChain: $0.cnameChain, addresses: $0.addresses,
            ttlSeconds: $0.ttlSeconds, rcode: $0.rcode)
    })

    public enum ShimError: Error, CustomStringConvertible {
        case noUsableUpstream
        case socket(String, Int32)

        public var description: String {
            switch self {
            case .noUsableUpstream: return "resolver shim: no usable upstream nameserver"
            case .socket(let what, let err): return "resolver shim: \(what) failed: \(String(cString: strerror(err)))"
            }
        }
    }

    private struct Upstream {
        var storage: sockaddr_storage
        var length: socklen_t
        var family: Int32
    }

    private let listenHost: String
    private let port: UInt16
    private let upstreamPort: UInt16
    private let timeoutMs: Int32
    private let emit: @Sendable (HydrangeaDNSWire.Answer) -> Void
    private let logSinkStorage = HydrangeaShimBox<@Sendable (String) -> Void>({ _ in })
    private let lock = NSLock()
    private var upstreams: [Upstream] = []
    private var running = false
    private var udpFD: Int32 = -1
    private var tcpFD: Int32 = -1
    private let queue = DispatchQueue(label: "hydrangea.resolver-shim", attributes: .concurrent)
    private let inFlight = DispatchSemaphore(value: 64)

    public init(
        listen: String = HydrangeaResolverShim.listenAddress, port: UInt16 = 53, upstreamPort: UInt16 = 53,
        timeoutMs: Int32 = 2000, emit: @escaping @Sendable (HydrangeaDNSWire.Answer) -> Void
    ) {
        self.listenHost = listen
        self.port = port
        self.upstreamPort = upstreamPort
        self.timeoutMs = timeoutMs
        self.emit = emit
    }

    public func setLog(_ sink: @escaping @Sendable (String) -> Void) { logSinkStorage.set(sink) }
    private func log(_ message: String) { logSinkStorage.get()(message) }

    public var isRunning: Bool { lock.withLock { running } }

    /// Start the shim, or just replace its upstreams when it is already running (one shim
    /// serves the whole VM; the latest nameserver list wins). Throws without changing
    /// anything when no nameserver is usable: the shim's own address is not an upstream.
    public func start(upstreams hosts: [String]) throws {
        let parsed = hosts.filter { $0 != listenHost }.compactMap { makeUpstream($0) }
        guard !parsed.isEmpty else { throw ShimError.noUsableUpstream }
        try lock.withLock {
            upstreams = parsed
            guard !running else { return }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, listenHost, &addr.sin_addr) == 1 else { throw ShimError.socket("listen address", EINVAL) }
            let udp = socket(AF_INET, hgSockDgram, 0)
            guard udp >= 0 else { throw ShimError.socket("udp socket", errno) }
            let tcp = socket(AF_INET, hgSockStream, 0)
            guard tcp >= 0 else {
                let e = errno
                close(udp)
                throw ShimError.socket("tcp socket", e)
            }
            var one: Int32 = 1
            setsockopt(tcp, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                    (bind(udp, p, socklen_t(MemoryLayout<sockaddr_in>.size)),
                     bind(tcp, p, socklen_t(MemoryLayout<sockaddr_in>.size)))
                }
            }
            guard bound.0 == 0, bound.1 == 0, listen(tcp, 64) == 0 else {
                let e = errno
                close(udp)
                close(tcp)
                throw ShimError.socket("bind \(listenHost):\(port)", e)
            }
            udpFD = udp
            tcpFD = tcp
            running = true
            let t1 = Thread { [self] in udpLoop(udp) }
            t1.name = "hydrangea-resolver-udp"
            t1.start()
            let t2 = Thread { [self] in tcpLoop(tcp) }
            t2.name = "hydrangea-resolver-tcp"
            t2.start()
        }
    }

    /// Stop serving. The loops close their sockets on their next wake-up.
    public func stop() { lock.withLock { running = false } }

    private func makeUpstream(_ host: String) -> Upstream? {
        var storage = sockaddr_storage()
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = upstreamPort.bigEndian
            a.sin_addr = v4
            withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: withUnsafeBytes(of: &a) { $0 }) }
            return Upstream(storage: storage, length: socklen_t(MemoryLayout<sockaddr_in>.size), family: AF_INET)
        }
        if inet_pton(AF_INET6, host, &v6) == 1 {
            var a = sockaddr_in6()
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = upstreamPort.bigEndian
            a.sin6_addr = v6
            withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: withUnsafeBytes(of: &a) { $0 }) }
            return Upstream(storage: storage, length: socklen_t(MemoryLayout<sockaddr_in6>.size), family: AF_INET6)
        }
        return nil
    }

    private var currentUpstreams: [Upstream] { lock.withLock { upstreams } }

    // MARK: UDP

    private func udpLoop(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 65_535)
        while isRunning {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, 500)
            if r <= 0 { continue }
            var from = sockaddr_storage()
            var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                    buf.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, p, &fromLen) }
                }
            }
            guard n >= 12 else { continue }
            let query = Array(buf[0..<n])
            guard inFlight.wait(timeout: .now()) == .success else { continue }  // overloaded: the client retries
            let client = from, clientLen = fromLen
            queue.async { [self] in
                defer { inFlight.signal() }
                let reply = forwardUDP(query) ?? HydrangeaDNSWire.servfail(for: query)
                guard let reply else { return }
                publish(reply)
                var dest = client
                _ = withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                        reply.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, p, clientLen) }
                    }
                }
            }
        }
        lock.withLock { if udpFD == fd { udpFD = -1 } }
        close(fd)
    }

    private func forwardUDP(_ query: [UInt8]) -> [UInt8]? {
        for upstream in currentUpstreams {
            let fd = socket(upstream.family, hgSockDgram, 0)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var dest = upstream.storage
            let connected = withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, upstream.length) }
            }
            guard connected == 0, query.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == query.count
            else { continue }
            var buf = [UInt8](repeating: 0, count: 65_535)
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
            while true {
                let left = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard left > 0, poll(&pfd, 1, left) > 0 else { break }
                let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                if n >= 12, buf[0] == query[0], buf[1] == query[1] { return Array(buf[0..<n]) }
            }
        }
        return nil
    }

    // MARK: TCP

    private func tcpLoop(_ fd: Int32) {
        while isRunning {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 500) <= 0 { continue }
            let client = accept4(fd, nil, nil, hgSockCloexec)
            guard client >= 0 else { continue }
            guard inFlight.wait(timeout: .now()) == .success else {
                close(client)
                continue
            }
            queue.async { [self] in
                defer { inFlight.signal() }
                serveTCP(client)
            }
        }
        lock.withLock { if tcpFD == fd { tcpFD = -1 } }
        close(fd)
    }

    private func setTimeouts(_ fd: Int32, ms: Int32) {
        var tv = timeval(tv_sec: Int(ms / 1000), tv_usec: Int((ms % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            got += n
        }
        return out
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + sent, bytes.count - sent, Int32(MSG_NOSIGNAL)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return false }
            sent += n
        }
        return true
    }

    private func serveTCP(_ client: Int32) {
        defer { close(client) }
        setTimeouts(client, ms: 5000)
        while isRunning {
            guard let head = readExact(client, 2) else { return }
            let len = Int(head[0]) << 8 | Int(head[1])
            guard len >= 12, let query = readExact(client, len) else { return }
            let reply = forwardTCP(query) ?? HydrangeaDNSWire.servfail(for: query)
            guard let reply else { return }
            publish(reply)
            guard writeAll(client, [UInt8(reply.count >> 8), UInt8(reply.count & 0xFF)] + reply) else { return }
        }
    }

    private func forwardTCP(_ query: [UInt8]) -> [UInt8]? {
        for upstream in currentUpstreams {
            let fd = socket(upstream.family, hgSockStream, 0)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            setTimeouts(fd, ms: timeoutMs)
            var dest = upstream.storage
            let connected = withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, upstream.length) }
            }
            guard connected == 0,
                writeAll(fd, [UInt8(query.count >> 8), UInt8(query.count & 0xFF)] + query),
                let head = readExact(fd, 2),
                let reply = readExact(fd, Int(head[0]) << 8 | Int(head[1])),
                reply.count >= 12, reply[0] == query[0], reply[1] == query[1]
            else { continue }
            return reply
        }
        return nil
    }

    /// Record a reply before it is returned to the client. A truncated reply with no usable
    /// answers is skipped: the client retries over TCP and that reply is recorded.
    private func publish(_ reply: [UInt8]) {
        guard let answer = HydrangeaDNSWire.parseResponse(reply) else { return }
        if answer.truncated && answer.addresses.isEmpty && answer.cnameChain.isEmpty { return }
        emit(answer)
    }
}

/// A value readable and replaceable from any thread.
final class HydrangeaShimBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ new: T) { lock.withLock { value = new } }
}
#endif
