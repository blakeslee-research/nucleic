import Foundation
import HydrangeaProtocol
import HydrangeadControl
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The control socket's listener: a Unix stream socket, one accept thread, one reader thread per
/// connection. Plain POSIX rather than NIO because each connection needs its descriptor for the
/// kernel's peer credentials before a byte is read, and a local control socket serves a handful of
/// clients.
///
/// A connection whose peer the authorizer refuses gets one `error unauthorized` frame (id 0) and
/// is closed; nothing it sent is read. An admitted connection's frames go to `handler` in order on
/// its reader thread; the handler decides what runs inline (the handshake) and what runs as a task.
final class HydrangeadControlListener: @unchecked Sendable {
    typealias Admit = @Sendable (HydrangeadPeerCredentials) -> ControlGrant?
    typealias Handler = @Sendable (HydrangeadControlConnection, Data) -> Void
    typealias Refused = @Sendable (HydrangeadPeerCredentials?) -> Void
    typealias Closed = @Sendable (HydrangeadControlConnection) -> Void

    private let path: String
    private let credentials: any HydrangeadPeerCredentialSource
    private let admit: Admit
    private let handler: Handler
    private let refused: Refused
    private let closed: Closed

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var wake: (read: Int32, write: Int32) = (-1, -1)
    private var connections: [ObjectIdentifier: HydrangeadControlConnection] = [:]
    private var stopped = false
    private let acceptDone = DispatchSemaphore(value: 0)

    /// - Parameter closed: told once per admitted connection when its reader ends (the peer left,
    ///   the connection was closed, or the listener stopped): the client registry uncounts it.
    init(
        path: String, credentials: any HydrangeadPeerCredentialSource, admit: @escaping Admit,
        refused: @escaping Refused = { _ in }, closed: @escaping Closed = { _ in },
        handler: @escaping Handler
    ) {
        self.path = path
        self.credentials = credentials
        self.admit = admit
        self.refused = refused
        self.closed = closed
        self.handler = handler
    }

    enum Failure: Error, CustomStringConvertible {
        case system(String, Int32)
        case pathTooLong(String)

        var description: String {
            switch self {
            case .system(let call, let code): return "\(call): \(String(cString: strerror(code)))"
            case .pathTooLong(let path): return "socket path too long: \(path)"
            }
        }
    }

    /// Bind (replacing a stale socket file), set the file's mode and group, listen, and start
    /// accepting.
    func start(mode: mode_t, group: UInt32?) throws {
        unlink(path)
        #if canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw Failure.system("socket", errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw Failure.pathTooLong(path)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw Failure.system("bind \(path)", code)
        }
        if let group, chown(path, uid_t.max, gid_t(group)) != 0 {
            let code = errno
            close(fd)
            unlink(path)
            throw Failure.system("chown \(path)", code)
        }
        guard chmod(path, mode) == 0, listen(fd, 64) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw Failure.system("listen \(path)", code)
        }
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw Failure.system("pipe", code)
        }
        let (wakeRead, wakeWrite) = (pipeFDs[0], pipeFDs[1])
        lock.withLock {
            listenFD = fd
            wake = (wakeRead, wakeWrite)
        }
        let thread = Thread { [self] in acceptLoop(fd: fd, wakeFD: wakeRead) }
        thread.name = "hydrangead-control-accept"
        thread.start()
    }

    /// Stop accepting, close every connection and remove the socket file.
    func stop() {
        let (open, wakeWrite, all) = lock.withLock { () -> (Bool, Int32, [HydrangeadControlConnection]) in
            defer {
                stopped = true
                connections.removeAll()
            }
            return (!stopped && listenFD >= 0, wake.write, Array(connections.values))
        }
        if open {
            var byte: UInt8 = 1
            _ = write(wakeWrite, &byte, 1)
            acceptDone.wait()
            unlink(path)
        }
        for connection in all { connection.close() }
    }

    private func acceptLoop(fd: Int32, wakeFD: Int32) {
        defer {
            close(fd)
            let wakeWrite = lock.withLock { wake.write }
            close(wakeFD)
            close(wakeWrite)
            acceptDone.signal()
        }
        while true {
            var fds = [
                pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&fds, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if fds[1].revents != 0 { return }
            guard fds[0].revents != 0 else { continue }
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == EAGAIN || errno == ECONNABORTED { continue }
                return
            }
            admitConnection(client)
        }
    }

    /// Send FIN, discard whatever the peer still sends until it closes (at most about a second),
    /// then close.
    private static func lingerThenClose(_ socket: ControlStreamSocket, fd: Int32) {
        #if canImport(Glibc)
        _ = Glibc.shutdown(fd, Int32(SHUT_WR))
        #else
        _ = Darwin.shutdown(fd, SHUT_WR)
        #endif
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0, errno == EINTR { continue }
            if ready < 0 { break }
            if ready == 0 { continue }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
        }
        socket.shutdown()
        socket.close()
    }

    private func admitConnection(_ fd: Int32) {
        let socket = ControlStreamSocket(fd: fd)
        let peer = credentials.credentials(ofConnectedSocket: fd)
        guard let peer, let grant = admit(peer) else {
            refused(peer)
            let refusal = ControlReplyFrame(
                id: 0,
                reply: .error(
                    ControlError(
                        code: .unauthorized,
                        message: peer.map {
                            "uid \($0.uid) (gid \($0.gid)) may not use this control socket"
                        } ?? "the peer's credentials could not be read")))
            if let bytes = try? ControlCodec.encode(refusal) {
                _ = socket.writeAll(ControlCodec.framed(bytes))
            }
            // Closing with the peer's hello still unread makes the kernel reset the connection,
            // which can discard the refusal before the peer reads it. Half-close, let the peer see
            // the frame and leave (bounded), and only then close. Nothing it sends is read.
            Thread.detachNewThread { Self.lingerThenClose(socket, fd: fd) }
            return
        }
        let connection = HydrangeadControlConnection(socket: socket, peer: peer, grant: grant)
        let admitted = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            connections[ObjectIdentifier(connection)] = connection
            return true
        }
        guard admitted else {
            connection.close()
            return
        }
        let handler = handler
        let closed = closed
        let thread = Thread { [weak self] in
            connection.readLoop { handler(connection, $0) }
            self?.lock.withLock { _ = self?.connections.removeValue(forKey: ObjectIdentifier(connection)) }
            closed(connection)
        }
        thread.name = "hydrangead-control-conn"
        thread.start()
    }
}

/// One admitted control connection.
final class HydrangeadControlConnection: HydrangeadClientConnection, @unchecked Sendable {
    let socket: ControlStreamSocket
    let peer: HydrangeadPeerCredentials
    let grant: ControlGrant

    private let lock = NSLock()
    private var negotiated: Int?
    private var closing = false
    private var resolvedClient: String?

    /// The registry client `hello` resolved the connection to (node tenancy T1); nil before.
    var clientID: String? {
        get { lock.withLock { resolvedClient } }
        set { lock.withLock { resolvedClient = newValue } }
    }

    init(socket: ControlStreamSocket, peer: HydrangeadPeerCredentials, grant: ControlGrant) {
        self.socket = socket
        self.peer = peer
        self.grant = grant
    }

    /// The version `hello` settled on; nil before the handshake.
    var version: Int? {
        get { lock.withLock { negotiated } }
        set { lock.withLock { negotiated = newValue } }
    }

    var controlPeer: ControlPeer {
        ControlPeer(uid: peer.uid, gid: peer.gid, pid: peer.pid, grant: grant)
    }

    func send(_ frame: ControlReplyFrame) {
        guard let bytes = try? ControlCodec.encode(frame) else { return }
        if !socket.writeAll(ControlCodec.framed(bytes)) { close() }
    }

    /// Answer, then close: for refusals that end the connection.
    func sendAndClose(_ frame: ControlReplyFrame) {
        send(frame)
        close()
    }

    func close() {
        lock.withLock { closing = true }
        socket.shutdown()
    }

    /// Reassemble frames until the peer leaves, a frame is too large, or the connection is closed.
    func readLoop(_ deliver: (Data) -> Void) {
        let accumulator = ControlCodec.accumulator()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        reading: while true {
            let count = socket.read(into: &buffer)
            guard count > 0 else { break }
            guard let frames = try? accumulator.push(Data(buffer[0..<count])) else { break }
            for frame in frames {
                if lock.withLock({ closing }) { break reading }
                deliver(frame)
            }
        }
        socket.shutdown()
        socket.close()
    }
}
