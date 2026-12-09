import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// A peer's UDP endpoint as the punch layer sees it — one IP literal + port, family-tagged.
/// String-backed (not `sockaddr` structs) because these travel inside Noise as candidate
/// lists (`DirectCandidate`) and get compared/logged; conversion to raw sockaddr happens
/// only at the send/recv boundary in `UDPSocket`.
public enum UDPEndpoint: Sendable, Hashable, Codable {
    case v4(ip: String, port: UInt16)
    case v6(ip: String, port: UInt16)

    public var ip: String {
        switch self {
        case .v4(let ip, _), .v6(let ip, _): ip
        }
    }

    public var port: UInt16 {
        switch self {
        case .v4(_, let port), .v6(_, let port): port
        }
    }

    public var isIPv6: Bool {
        if case .v6 = self { return true }
        return false
    }

    public var description: String {
        switch self {
        case .v4(let ip, let port): "\(ip):\(port)"
        case .v6(let ip, let port): "[\(ip)]:\(port)"
        }
    }
}

/// A plain BSD-sockets UDP socket — deliberately *not* Network.framework, for two reasons: the
/// punch phase needs precise control of the local port (the QUIC leg later rebinds to it,
/// see `SYNC_PROTOCOL` §3.3), and the whole pre-QUIC core must build on Linux so the NAT
/// simulation (`scripts/nat-sim`) exercises the real STUN/punch code, not a re-implementation.
///
/// Winsock differs from POSIX in handle type, error reporting and option encoding; every one
/// of those differences lives in ``DirectSock`` so this file reads the same on all platforms.
///
/// One socket per address family: the v4 socket carries STUN + v4 punching, an optional v6
/// sibling carries plain v6 reachability probes. Sockets are non-blocking; `receive` polls in
/// short slices so a cancelled Task exits promptly instead of hanging in `recvfrom`.
public final class UDPSocket: @unchecked Sendable {
    public enum SocketError: Error, Equatable {
        case createFailed(Int32)
        case bindFailed(Int32)
        case sendFailed(Int32)
        case closed
        case badAddress(String)
    }

    private let fd: DirectSocketHandle
    private let lock = NSLock()
    private var isClosed = false
    public let isIPv6: Bool
    /// The OS-assigned (or requested) local port — the value that becomes the candidate port
    /// and, after the punch, the QUIC leg's `requiredLocalEndpoint`.
    public let localPort: UInt16

    /// `bindAddress` binds to a specific local IP instead of the wildcard — used by the NAT
    /// sim's multi-homed STUN server so its replies leave from the queried address (a real
    /// STUN client drops a reply whose source doesn't match where it sent the request, and a
    /// NAT's conntrack drops it outright).
    public init(port: UInt16 = 0, ipv6: Bool = false, bindAddress: String? = nil) throws {
        self.isIPv6 = ipv6
        let family: Int32 = ipv6 ? AF_INET6 : AF_INET
        let fd = DirectSock.makeUDP(family: family)
        guard DirectSock.isValid(fd) else { throw SocketError.createFailed(DirectSock.lastError()) }

        // Non-blocking: receive() polls in slices; a blocking recvfrom would pin a
        // concurrency thread for the whole punch budget.
        DirectSock.setNonBlocking(fd)
        DirectSock.setIntOption(fd, level: SOL_SOCKET, name: SO_REUSEADDR, value: 1)

        var bindResult: Int32 = -1
        if ipv6 {
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            // v6-only: the v4 socket handles v4 traffic, so a dual-stack v6 socket would
            // just double-deliver punches on mapped addresses.
            DirectSock.setIntOption(
                fd, level: DirectSock.ipv6OptionLevel, name: IPV6_V6ONLY, value: 1)
            bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    DirectSock.bindSocket(fd, $0, MemoryLayout<sockaddr_in6>.size)
                }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            if let bindAddress, DirectSock.pton(family: AF_INET, bindAddress, into: &addr.sin_addr) {
                // bound to the given IP
            } else {
                addr.sin_addr = DirectSock.anyIPv4Address()
            }
            bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    DirectSock.bindSocket(fd, $0, MemoryLayout<sockaddr_in>.size)
                }
            }
        }
        guard bindResult == 0 else {
            let err = DirectSock.lastError()
            DirectSock.closeHandle(fd)
            throw SocketError.bindFailed(err)
        }

        // Read back the OS-assigned port when we bound to 0.
        var storage = sockaddr_storage()
        var len = MemoryLayout<sockaddr_storage>.size
        let boundPort: UInt16 = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa -> UInt16 in
                guard DirectSock.localName(fd, sa, &len) == 0 else { return port }
                if ipv6 {
                    return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        UInt16(bigEndian: $0.pointee.sin6_port)
                    }
                }
                return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin_port)
                }
            }
        }

        self.fd = fd
        self.localPort = boundPort
    }

    deinit { closeSocket() }

    public func closeSocket() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        DirectSock.closeHandle(fd)
        #if os(Windows)
        lock.unlock()
        #else
        // Wake every receiver parked in a readiness wait: closing the descriptor does not wake
        // a dispatch source, and its `receive` must see `closed` and throw now, not at its deadline.
        let parked = Array(readWaiters.values)
        readWaiters.removeAll()
        lock.unlock()
        for gate in parked { gate.fire() }
        #endif
    }

    /// Sync by design: `NSLock` is unavailable from async contexts, so the async `receive`
    /// loop reads the flag through this hop.
    private var closed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isClosed
    }

    public func send(_ data: Data, to endpoint: UDPEndpoint) throws {
        guard !closed else { throw SocketError.closed }
        guard endpoint.isIPv6 == isIPv6 else { throw SocketError.badAddress(endpoint.description) }

        var storage = sockaddr_storage()
        let saLen = try Self.fill(&storage, from: endpoint)
        let sent = data.withUnsafeBytes { buf in
            withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    DirectSock.sendPacket(fd, buf.baseAddress, data.count, to: sa, saLen)
                }
            }
        }
        // EWOULDBLOCK on a UDP socket means a transient full buffer; punch/STUN datagrams
        // are retransmitted by their own cadence, so dropping one silently is correct.
        if sent < 0 {
            let err = DirectSock.lastError()
            if !DirectSock.isWouldBlock(err) { throw SocketError.sendFailed(err) }
        }
    }

    /// One datagram, or nil at the deadline. Where Dispatch can watch the socket (everywhere but
    /// Windows) the wait is readiness-driven: a datagram wakes the receiver at once and an idle
    /// receiver sleeps instead of polling; cancellation and the deadline end the wait directly.
    /// `closeSocket()` wakes a parked receiver, which then throws `.closed`. Windows keeps the
    /// ≤50 ms polling slices (its socket handle is not a file descriptor).
    public func receive(
        deadline: ContinuousClock.Instant,
        clock: ContinuousClock = ContinuousClock()
    ) async throws -> (data: Data, from: UDPEndpoint)? {
        while true {
            try Task.checkCancellation()
            guard !closed else { throw SocketError.closed }

            if let packet = tryReceive() { return packet }

            let now = clock.now
            guard now < deadline else { return nil }
            #if os(Windows)
            let slice = min(Duration.milliseconds(50), deadline - now)
            try await clock.sleep(for: slice)
            #else
            await waitUntilReadable(for: min(Self.longestWait, deadline - now))
            #endif
        }
    }

    #if !os(Windows)
    /// One wait never lasts longer than this (the loop simply waits again): keeps the timer's
    /// nanosecond arithmetic far from overflow for a very distant deadline.
    static let longestWait = Duration.seconds(60)

    /// The receivers currently parked in `waitUntilReadable`, woken by `closeSocket()`. Guarded
    /// by `lock`.
    private var readWaiters: [ObjectIdentifier: ReadinessGate] = [:]

    private static let readinessQueue = DispatchQueue(
        label: "hydrangea.udp.readiness", qos: .userInitiated)

    /// One-shot rendezvous between the readiness events (socket readable, timer, task
    /// cancellation) and the awaiting task: whichever fires first resumes it, the rest are no-ops.
    private final class ReadinessGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var fired = false

        func install(_ continuation: CheckedContinuation<Void, Never>) {
            let resumeNow: Bool = lock.withLock {
                if fired { return true }
                self.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }

        func fire() {
            let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
                fired = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume()
        }
    }

    /// Suspends until the socket is readable, `interval` elapses, the task is cancelled or
    /// `closeSocket()` runs. The source watches a `dup` of the descriptor, taken (and the wait
    /// registered for `closeSocket()`) under the socket lock, so it cannot race `closeSocket()`
    /// onto a recycled descriptor number; the source's own cancel handler closes the duplicate,
    /// so `closeSocket()` never closes a descriptor a source still observes. A source created on
    /// a socket with datagrams already queued reports readable at once, so a datagram arriving
    /// between `tryReceive()` and here is not missed.
    private func waitUntilReadable(for interval: Duration) async {
        let gate = ReadinessGate()
        let watched: Int32 = lock.withLock {
            guard !isClosed else { return -1 }
            let duplicate = dup(fd)
            if duplicate >= 0 { readWaiters[ObjectIdentifier(gate)] = gate }
            return duplicate
        }
        guard watched >= 0 else {
            // Closed (the caller's next `closed` check throws) or out of descriptors: fall
            // back to a short sleep rather than spin.
            try? await ContinuousClock().sleep(for: .milliseconds(50))
            return
        }
        defer { lock.withLock { _ = readWaiters.removeValue(forKey: ObjectIdentifier(gate)) } }
        let source = DispatchSource.makeReadSource(
            fileDescriptor: watched, queue: Self.readinessQueue)
        // OPT-0.1a fix round 1 (1a-1): the first readable event ends the source's own watch. A dispatch read
        // source keeps firing while the descriptor stays readable, and the datagram is not read until the
        // resumed task calls `tryReceive()`, so on a busy cooperative pool the shared readiness queue would
        // spin on `gate.fire()` (a no-op after the first) until that task got a thread. `cancel()` is
        // idempotent with the one the task makes after the wait, and the cancel handler below still closes
        // the duplicate exactly once. The handler only runs after `source.resume()`, so this never cancels a
        // source that is still suspended. The handler holds the source (a cycle, `weak` cannot be applied to the
        // protocol type), which `cancel()` ends: Dispatch drops a cancelled source's handlers, and every wait ends
        // with a `cancel()`, by this handler or by the task after the wait.
        source.setEventHandler {
            gate.fire()
            source.cancel()
        }
        source.setCancelHandler { DirectSock.closeHandle(watched) }
        let components = interval.components
        let timer = DispatchSource.makeTimerSource(queue: Self.readinessQueue)
        timer.schedule(
            deadline: .now()
                + .nanoseconds(max(0, Int(clamping: components.seconds &* 1_000_000_000
                    &+ components.attoseconds / 1_000_000_000))))
        timer.setEventHandler { gate.fire() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate.install(continuation)
                source.resume()
                timer.resume()
            }
        } onCancel: {
            gate.fire()
        }
        timer.cancel()
        source.cancel()
    }
    #endif

    /// Non-blocking read of one datagram, nil when nothing is queued.
    public func tryReceive() -> (data: Data, from: UDPEndpoint)? {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var storage = sockaddr_storage()
        var len = MemoryLayout<sockaddr_storage>.size
        let count = buffer.withUnsafeMutableBytes { buf in
            withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    DirectSock.receivePacket(fd, buf.baseAddress, buf.count, from: sa, &len)
                }
            }
        }
        guard count > 0, let from = Self.endpoint(from: &storage) else { return nil }
        return (Data(buffer[0..<count]), from)
    }

    // MARK: sockaddr conversion

    /// Fills `storage` and returns the significant length, for the send path.
    static func fill(_ storage: inout sockaddr_storage, from endpoint: UDPEndpoint) throws -> Int {
        switch endpoint {
        case .v4(let ip, let port):
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard DirectSock.pton(family: AF_INET, ip, into: &addr.sin_addr) else {
                throw SocketError.badAddress(ip)
            }
            withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee = addr }
            }
            return MemoryLayout<sockaddr_in>.size
        case .v6(let ip, let port):
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            guard DirectSock.pton(family: AF_INET6, ip, into: &addr.sin6_addr) else {
                throw SocketError.badAddress(ip)
            }
            withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee = addr }
            }
            return MemoryLayout<sockaddr_in6>.size
        }
    }

    static func endpoint(from storage: inout sockaddr_storage) -> UDPEndpoint? {
        let family = Int32(storage.ss_family)
        if family == AF_INET {
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sa -> UDPEndpoint? in
                    guard
                        let ip = withUnsafePointer(to: sa.pointee.sin_addr, {
                            DirectSock.ntop(family: AF_INET, $0)
                        })
                    else { return nil }
                    return .v4(ip: ip, port: UInt16(bigEndian: sa.pointee.sin_port))
                }
            }
        }
        if family == AF_INET6 {
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sa -> UDPEndpoint? in
                    guard
                        let ip = withUnsafePointer(to: sa.pointee.sin6_addr, {
                            DirectSock.ntop(family: AF_INET6, $0)
                        })
                    else { return nil }
                    return .v6(ip: ip, port: UInt16(bigEndian: sa.pointee.sin6_port))
                }
            }
        }
        return nil
    }
}
