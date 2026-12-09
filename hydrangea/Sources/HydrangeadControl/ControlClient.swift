import Foundation
import HydrangeaProtocol
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// A control-protocol client over the daemon's Unix socket. `connect` dials, sends `hello` (id 0)
/// and waits for `welcome`; requests are then numbered from 1 and may be in flight together. A
/// reader thread owns the socket's receive side, so a request blocked on a long verb (`pairingJoin`)
/// never parks the cooperative pool.
public final class HydrangeadControlClient: @unchecked Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case pathTooLong(String)
        case connect(String, Int32)
        /// The daemon closed the connection (or it broke) before answering.
        case closed
        /// The daemon answered with a reply the request does not expect.
        case unexpectedReply(String)

        public var description: String {
            switch self {
            case .pathTooLong(let path): return "socket path too long: \(path)"
            case .connect(let path, let code):
                return "cannot connect to \(path): \(String(cString: strerror(code)))"
            case .closed: return "the daemon closed the connection"
            case .unexpectedReply(let tag): return "unexpected reply \(tag)"
            }
        }
    }

    public let welcome: ControlWelcome

    private let socket: ControlStreamSocket
    private let state: State

    /// Dial `path` and complete the handshake. Throws ``ControlError`` when the daemon refuses
    /// (`unauthorized`, `unsupportedVersion`, and from T1 `clientNotApproved` for a revoked client
    /// and `busy` past a cap), else ``Failure``. `client` is the declared client name (a
    /// reverse-DNS string, ``ControlClientName``); `welcome.client` says what the daemon made of it.
    public static func connect(
        path: String, client: String, versions: [Int] = HydrangeadControlAPI.supportedVersions,
        clientVersion: String? = nil
    ) async throws -> HydrangeadControlClient {
        let fd = try ControlStreamSocket.dial(path: path)
        let state = State()
        let reader = Thread { Self.readLoop(fd: fd, state: state) }
        reader.name = "hydrangead-control-client"
        reader.start()
        let hello = ControlRequestFrame(
            id: 0,
            request: .hello(
                ControlHello(versions: versions, client: client, clientVersion: clientVersion)))
        let reply: ControlReply
        do {
            reply = try await Self.exchange(hello, fd: fd, state: state)
        } catch {
            fd.shutdown()
            throw error
        }
        switch reply {
        case .welcome(let welcome):
            return HydrangeadControlClient(welcome: welcome, socket: fd, state: state)
        case .error(let error):
            fd.shutdown()
            throw error
        default:
            fd.shutdown()
            throw Failure.unexpectedReply(reply.tag)
        }
    }

    private init(welcome: ControlWelcome, socket: ControlStreamSocket, state: State) {
        self.welcome = welcome
        self.socket = socket
        self.state = state
    }

    deinit { socket.shutdown() }

    /// Send one request and wait for its reply, whatever it is (an `error` reply is returned, not
    /// thrown).
    public func send(_ request: ControlRequest) async throws -> ControlReply {
        try await Self.exchange(
            ControlRequestFrame(id: state.nextID(), request: request), fd: socket, state: state)
    }

    /// Close the connection; requests in flight fail with ``Failure/closed``.
    public func close() { socket.shutdown() }

    // MARK: Typed verbs (an `error` reply is thrown as ``ControlError``)

    public func ping() async throws {
        try await expect(.ping) { if case .pong = $0 { return () } else { return nil } }
    }

    public func status() async throws -> ControlStatus {
        try await expect(.status) { if case .status(let v) = $0 { return v } else { return nil } }
    }

    public func check() async throws -> String {
        try await expect(.check) { if case .check(let v) = $0 { return v.text } else { return nil } }
    }

    public func openLease(_ request: ControlLeaseOpen) async throws -> ControlLease {
        try await expect(.leaseOpen(request)) {
            if case .lease(let v) = $0 { return v } else { return nil }
        }
    }

    public func releaseLease(token: String) async throws -> Bool {
        try await expect(.leaseRelease(ControlLeaseRelease(token: token))) {
            if case .leaseReleased(let v) = $0 { return v.released } else { return nil }
        }
    }

    public func approvals() async throws -> [ApprovalRequest] {
        try await expect(.approvals) {
            if case .approvals(let v) = $0 { return v.approvals } else { return nil }
        }
    }

    public func resolveApproval(
        _ id: ApprovalID, _ decision: Decision, responder: String? = nil
    ) async throws -> ControlApprovalOutcome {
        try await expect(
            .approvalResolve(
                ControlApprovalResolve(approvalID: id, decision: decision, responder: responder))
        ) { if case .approvalResolved(let v) = $0 { return v.outcome } else { return nil } }
    }

    public func openPairingWindow() async throws -> ControlPairingWindow {
        try await expect(.pairingOpen) {
            if case .pairingWindow(let v) = $0 { return v } else { return nil }
        }
    }

    public func closePairingWindow(_ windowID: String) async throws {
        try await expect(.pairingClose(ControlPairingClose(windowID: windowID))) {
            if case .done = $0 { return () } else { return nil }
        }
    }

    public func pairingRequests() async throws -> [ControlPairingRequest] {
        try await expect(.pairingRequests) {
            if case .pairingRequests(let v) = $0 { return v.requests } else { return nil }
        }
    }

    public func respondToPairing(_ requestID: String, approve: Bool) async throws -> Bool {
        try await expect(.pairingRespond(ControlPairingRespond(requestID: requestID, approve: approve))) {
            if case .pairingResponded(let v) = $0 { return v.settled } else { return nil }
        }
    }

    public func joinMesh(code: String) async throws -> ControlMeshPeer {
        try await expect(.pairingJoin(ControlPairingJoin(code: code))) {
            if case .pairingJoined(let v) = $0 { return v.peer } else { return nil }
        }
    }

    public func pairedDevices() async throws -> [ControlPairedDevice] {
        try await expect(.pairedDevices) {
            if case .pairedDevices(let v) = $0 { return v.devices } else { return nil }
        }
    }

    public func revokeDevice(_ deviceID: String) async throws -> Bool {
        try await expect(.pairedDeviceRevoke(ControlDeviceRevoke(deviceID: deviceID))) {
            if case .pairedDeviceRevoked(let v) = $0 { return v.revoked } else { return nil }
        }
    }

    public func sessions() async throws -> [ControlSession] {
        try await expect(.sessions) {
            if case .sessions(let v) = $0 { return v.sessions } else { return nil }
        }
    }

    public func startSession(_ request: ControlSessionStart) async throws -> SessionID {
        try await expect(.sessionStart(request)) {
            if case .sessionStarted(let v) = $0 { return v.sessionID } else { return nil }
        }
    }

    public func sendInput(_ sessionID: SessionID, _ input: AgentInput) async throws {
        try await expect(.sessionInput(ControlSessionInput(sessionID: sessionID, input: input))) {
            if case .inputAccepted = $0 { return () } else { return nil }
        }
    }

    public func stopSession(_ sessionID: SessionID) async throws -> Bool {
        try await expect(.sessionStop(ControlSessionStop(sessionID: sessionID))) {
            if case .sessionStopped(let v) = $0 { return v.stopped } else { return nil }
        }
    }

    /// A running session's events past `after`, waiting up to `waitSeconds` for one when there is
    /// none. Throws ``ControlError`` `unknownVerb` against a daemon that predates the verb (check
    /// `welcome.verbs` first). `scope: .all` reads another client's session (T1; an approved client
    /// holding `sessions.all`); a parked read past the daemon's long-poll caps throws `busy`.
    public func sessionEvents(
        _ sessionID: SessionID, after: UInt64? = nil, waitSeconds: Double? = nil, limit: Int? = nil,
        scope: ControlListScope? = nil
    ) async throws -> ControlSessionEvents {
        try await expect(
            .sessionEvents(
                ControlSessionEventsRequest(
                    sessionID: sessionID, after: after, waitSeconds: waitSeconds, limit: limit,
                    scope: scope))
        ) { if case .sessionEvents(let v) = $0 { return v } else { return nil } }
    }

    // MARK: Client scope and the client registry (node tenancy T1)

    /// The sessions in `scope`: `.own` (what this client started or leased) or `.all` (an
    /// approved client holding `sessions.all`, else `clientNotApproved`).
    public func sessions(scope: ControlListScope) async throws -> [ControlSession] {
        try await expect(.sessionsQuery(ControlListQuery(scope: scope))) {
            if case .sessions(let v) = $0 { return v.sessions } else { return nil }
        }
    }

    /// The outstanding approvals in `scope`, as ``sessions(scope:)``.
    public func approvals(scope: ControlListScope) async throws -> [ApprovalRequest] {
        try await expect(.approvalsQuery(ControlListQuery(scope: scope))) {
            if case .approvals(let v) = $0 { return v.approvals } else { return nil }
        }
    }

    /// Every client the daemon's registry holds. An approved `operator` client of the daemon's
    /// own uid only; check `welcome.verbs` for `clients` first.
    public func clients() async throws -> [ControlClientInfo] {
        try await expect(.clients) {
            if case .clients(let v) = $0 { return v.clients } else { return nil }
        }
    }

    /// Approve a client by id (or unique name), with `rights` or the default set.
    public func approveClient(
        _ clientID: String, rights: [ControlClientRight]? = nil, teamID: String? = nil
    ) async throws -> ControlClientInfo {
        try await expect(
            .clientApprove(ControlClientApprove(clientID: clientID, rights: rights, teamID: teamID))
        ) { if case .clientApproved(let v) = $0 { return v.client } else { return nil } }
    }

    /// Revoke a client by id (or unique name): its connections close and its leases are released.
    public func revokeClient(_ clientID: String) async throws -> ControlClientRevoked {
        try await expect(.clientRevoke(ControlClientRevoke(clientID: clientID))) {
            if case .clientRevoked(let v) = $0 { return v } else { return nil }
        }
    }

    private func expect<T>(
        _ request: ControlRequest, _ match: (ControlReply) -> T?
    ) async throws -> T {
        let reply = try await send(request)
        if let value = match(reply) { return value }
        if case .error(let error) = reply { throw error }
        throw Failure.unexpectedReply(reply.tag)
    }

    // MARK: Transport

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [UInt64: CheckedContinuation<ControlReply, any Error>] = [:]
        private var closed = false
        private var counter: UInt64 = 0
        /// A handshake-id (0) reply that arrived before `connect` registered its waiter: the
        /// listener writes a refusal the moment it accepts, without reading the hello, so the
        /// reader thread can decode it first. Handed to the handshake when it registers.
        private var earlyHandshakeReply: ControlReply?
        /// The one serial queue the connection's frames are written from: a write blocks while the
        /// peer's receive buffer is full, and must not do that on the cooperative pool.
        let writer = DispatchQueue(label: "hydrangead-control-client-writer")

        enum Registration {
            case registered
            case closed
            case answered(ControlReply)
        }

        func nextID() -> UInt64 {
            lock.withLock {
                counter += 1
                return counter
            }
        }

        /// Register a waiter; `.closed` once the connection is gone, `.answered` when the reply
        /// already arrived (the handshake id only).
        func register(_ id: UInt64, _ continuation: CheckedContinuation<ControlReply, any Error>)
            -> Registration
        {
            lock.withLock {
                if id == 0, let early = earlyHandshakeReply {
                    earlyHandshakeReply = nil
                    return .answered(early)
                }
                guard !closed else { return .closed }
                pending[id] = continuation
                return .registered
            }
        }

        func take(_ id: UInt64) -> CheckedContinuation<ControlReply, any Error>? {
            lock.withLock { pending.removeValue(forKey: id) }
        }

        /// Deliver a decoded reply to its waiter, keeping an unclaimed handshake reply for
        /// `register`; any other unclaimed id is dropped.
        func deliver(_ id: UInt64, _ reply: ControlReply) {
            let waiter = lock.withLock { () -> CheckedContinuation<ControlReply, any Error>? in
                if let waiter = pending.removeValue(forKey: id) { return waiter }
                if id == 0 && !closed { earlyHandshakeReply = reply }
                return nil
            }
            waiter?.resume(returning: reply)
        }

        func closeAll() {
            let waiting = lock.withLock { () -> [CheckedContinuation<ControlReply, any Error>] in
                closed = true
                defer { pending.removeAll() }
                return Array(pending.values)
            }
            for continuation in waiting { continuation.resume(throwing: Failure.closed) }
        }
    }

    private static func exchange(_ frame: ControlRequestFrame, fd: ControlStreamSocket, state: State)
        async throws -> ControlReply
    {
        let bytes = ControlCodec.framed(try ControlCodec.encode(frame))
        return try await withCheckedThrowingContinuation { continuation in
            switch state.register(frame.id, continuation) {
            case .registered:
                break
            case .closed:
                continuation.resume(throwing: Failure.closed)
                return
            case .answered(let reply):
                continuation.resume(returning: reply)
                return
            }
            // The write may block on a peer that does not read; it runs on the connection's own
            // writer queue, one write at a time, and the reply (or the failure)
            // resumes the waiter from there.
            state.writer.async {
                if !fd.writeAll(bytes) {
                    state.take(frame.id)?.resume(throwing: Failure.closed)
                }
            }
        }
    }

    private static func readLoop(fd: ControlStreamSocket, state: State) {
        let accumulator = ControlCodec.accumulator()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        reading: while true {
            let count = fd.read(into: &buffer)
            guard count > 0 else { break }
            guard let frames = try? accumulator.push(Data(buffer[0..<count])) else { break }
            for payload in frames {
                guard let reply = try? ControlCodec.decodeReply(payload) else { break reading }
                state.deliver(reply.id, reply.reply)
            }
        }
        fd.shutdown()
        fd.close()
        state.closeAll()
    }
}

/// A connected stream socket shared by a reader thread and writers: writes are serialized, and
/// `shutdown` wakes a blocked read without racing the descriptor's reuse (only the reader closes,
/// and never during a write). The daemon's listener uses it for accepted connections too.
public final class ControlStreamSocket: @unchecked Sendable {
    public let fd: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var isShut = false
    private var isClosed = false

    public init(fd: Int32) {
        self.fd = fd
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    public static func dial(path: String) throws -> ControlStreamSocket {
        #if canImport(Glibc)
        let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #elseif canImport(Musl)
        let fd = Musl.socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw HydrangeadControlClient.Failure.connect(path, errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            _ = Self.closeFD(fd)
            throw HydrangeadControlClient.Failure.pathTooLong(path)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
            raw[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Glibc)
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #elseif canImport(Musl)
                Musl.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        guard result == 0 else {
            let code = errno
            _ = Self.closeFD(fd)
            throw HydrangeadControlClient.Failure.connect(path, code)
        }
        return ControlStreamSocket(fd: fd)
    }

    /// Write every byte; false once the peer is gone.
    public func writeAll(_ data: Data) -> Bool {
        writeLock.withLock {
            guard !stateLock.withLock({ isShut }) else { return false }
            return data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var offset = 0
                while offset < raw.count {
                    #if canImport(Glibc)
                    let written = Glibc.send(fd, base + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                    #elseif canImport(Musl)
                    let written = Musl.send(fd, base + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                    #else
                    let written = Darwin.send(fd, base + offset, raw.count - offset, 0)
                    #endif
                    if written < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += written
                }
                return true
            }
        }
    }

    /// Read what is available; 0 at end of stream or after a failure.
    public func read(into buffer: inout [UInt8]) -> Int {
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                #if canImport(Glibc)
                Glibc.read(fd, raw.baseAddress, raw.count)
                #elseif canImport(Musl)
                Musl.read(fd, raw.baseAddress, raw.count)
                #else
                Darwin.read(fd, raw.baseAddress, raw.count)
                #endif
            }
            if count < 0, errno == EINTR { continue }
            return max(count, 0)
        }
    }

    public func shutdown() {
        let first = stateLock.withLock { () -> Bool in
            defer { isShut = true }
            return !isShut && !isClosed
        }
        if first {
            #if canImport(Glibc)
            _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
            #elseif canImport(Musl)
            _ = Musl.shutdown(fd, Int32(SHUT_RDWR))
            #else
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            #endif
        }
    }

    /// Release the descriptor, after any write in progress.
    public func close() {
        writeLock.withLock {
            let first = stateLock.withLock { () -> Bool in
                defer {
                    isClosed = true
                    isShut = true
                }
                return !isClosed
            }
            if first { _ = Self.closeFD(fd) }
        }
    }

    private static func closeFD(_ fd: Int32) -> Int32 {
        #if canImport(Glibc)
        Glibc.close(fd)
        #elseif canImport(Musl)
        Musl.close(fd)
        #else
        Darwin.close(fd)
        #endif
    }
}

// MARK: - Mesh view (node tenancy T4)

extension HydrangeadControlClient {
    /// The hosts the daemon's node dials. Needs the client right `mesh.view` (else
    /// `clientNotApproved`); check `welcome.verbs` for `meshPeers` first. `query` narrows by
    /// `hosts` and bounds the answer by `maxBytes`; without one the whole view is read.
    public func meshPeers(_ query: ControlMeshQuery? = nil) async throws -> ControlMeshPeers {
        try await expect(query.map(ControlRequest.meshPeersQuery) ?? ControlRequest.meshPeers) {
            if case .meshPeers(let v) = $0 { return v } else { return nil }
        }
    }

    /// Every dialed host's projects and sessions, one page at a time (`nextPage` of a truncated
    /// answer goes in the next query's `page`). With `after` (an earlier answer's cursor) and
    /// `waitSeconds` the read parks until the view changed or the wait ran out; a parked read past
    /// the daemon's long-poll caps throws `busy`.
    public func meshSessions(_ query: ControlMeshQuery? = nil) async throws -> ControlMeshSessions {
        try await expect(query.map(ControlRequest.meshSessionsQuery) ?? ControlRequest.meshSessions) {
            if case .meshSessions(let v) = $0 { return v } else { return nil }
        }
    }

    /// A page of one remote session's transcript. `after: nil` reads the tail; pass the answer's
    /// `next` to read on, with `waitSeconds` to follow it live. A session the node may not see, or
    /// does not know, throws `unknownSession`; a host that is not connected, `nodeUnavailable`.
    public func meshTranscript(_ request: ControlMeshTranscriptRequest) async throws
        -> ControlMeshTranscript
    {
        try await expect(.meshTranscript(request)) {
            if case .meshTranscript(let v) = $0 { return v } else { return nil }
        }
    }

    /// The runner cards the mesh publishes, by host.
    public func meshPresence(_ query: ControlMeshQuery? = nil) async throws -> ControlMeshPresence {
        try await expect(query.map(ControlRequest.meshPresenceQuery) ?? ControlRequest.meshPresence) {
            if case .meshPresence(let v) = $0 { return v } else { return nil }
        }
    }

    /// One remote session's diff, its patch cut at `maxBytes`.
    public func meshDiff(_ request: ControlMeshDiffRequest) async throws -> ControlMeshDiff {
        try await expect(.meshDiff(request)) {
            if case .meshDiff(let v) = $0 { return v } else { return nil }
        }
    }
}
