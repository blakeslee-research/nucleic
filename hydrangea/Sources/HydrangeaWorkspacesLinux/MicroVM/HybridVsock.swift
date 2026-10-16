#if os(Linux)
import Containerization
import Foundation
import Glibc

/// cloud-hypervisor's hybrid vsock (C1 plan §4.1–4.2): the guest's virtio-vsock device is backed by
/// one host Unix socket, so no `/dev/vhost-vsock` is needed.
///
/// - **Host to guest** (`dial`): connect to the device socket, write `CONNECT <port>\n`, read
///   `OK <host port>\n`; the stream is then the guest port's connection. A guest port nobody listens
///   on gets the socket closed instead of `OK`.
/// - **Guest to host** (`listen`): a guest connection to host port `P` arrives on the Unix socket
///   `<device socket>_<P>`, which the host must be listening on.
public enum HybridVsock {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// The device socket refused or the handshake broke off (the VMM is down, or no guest
        /// listener on the port yet).
        case refused(port: UInt32, reason: String)
        case listen(port: UInt32, reason: String)

        public var description: String {
            switch self {
            case .refused(let port, let reason): return "vsock port \(port): \(reason)"
            case .listen(let port, let reason): return "vsock listen \(port): \(reason)"
            }
        }
    }

    /// The Unix socket guest connections to host `port` arrive on.
    public static func listenerPath(device socket: String, port: UInt32) -> String {
        "\(socket)_\(port)"
    }

    /// Connect to guest `port`. The handle owns a fresh descriptor, closed by its consumer, as
    /// Virtualization's dial hands out.
    public static func dial(device socket: String, port: UInt32, timeout: Duration = .seconds(5))
        throws -> FileHandle
    {
        let fd: Int32
        do {
            fd = try UnixSocket.connect(socket, timeout: timeout)
        } catch {
            throw Failure.refused(port: port, reason: "\(error)")
        }
        do {
            do {
                try UnixSocket.writeAll(fd, Data("CONNECT \(port)\n".utf8))
            } catch {
                throw Failure.refused(port: port, reason: "\(error)")
            }
            // Byte at a time up to the newline, so nothing past the handshake is consumed.
            var line = Data()
            var byte: UInt8 = 0
            while line.count < 64 {
                let count = recv(fd, &byte, 1, 0)
                if count < 0, errno == EINTR { continue }
                guard count == 1 else {
                    throw Failure.refused(
                        port: port,
                        reason: count == 0 ? "closed during the handshake (no guest listener?)"
                            : UnixSocket.errnoText())
                }
                if byte == 0x0A { break }
                line.append(byte)
            }
            let text = String(decoding: line, as: UTF8.self)
            guard text.hasPrefix("OK ") else {
                throw Failure.refused(port: port, reason: "unexpected handshake reply \(text)")
            }
            UnixSocket.clearTimeout(fd)
            return FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        } catch {
            close(fd)
            throw error
        }
    }

    /// Listen for guest connections to host `port`, handing each to a vendored ``VsockListener``
    /// (what `LinuxProcess` takes every exec's stdio from). Finishing the listener closes and
    /// unlinks the socket.
    public static func listen(device socket: String, port: UInt32) throws -> VsockListener {
        let path = listenerPath(device: socket, port: port)
        let acceptor = try HybridVsockAcceptor(path: path, port: port)
        let listener = VsockListener(port: port) { _ in acceptor.stop() }
        acceptor.run(into: listener)
        return listener
    }
}

/// One bound `<device>_<port>` socket and the thread accepting on it.
final class HybridVsockAcceptor: @unchecked Sendable {
    private let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false

    init(path: String, port: UInt32) throws {
        unlink(path)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else {
            throw HybridVsock.Failure.listen(port: port, reason: UnixSocket.errnoText())
        }
        var (address, length) = try UnixSocket.address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0, Glibc.listen(fd, 64) == 0 else {
            let why = UnixSocket.errnoText()
            close(fd)
            throw HybridVsock.Failure.listen(port: port, reason: "\(path): \(why)")
        }
        self.path = path
        self.fd = fd
    }

    func run(into listener: VsockListener) {
        let thread = Thread { [self] in
            while true {
                let connection = accept(fd, nil, nil)
                if connection < 0 {
                    if errno == EINTR { continue }
                    break
                }
                _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
                if isStopped || !listener.accept(FileHandle(fileDescriptor: connection, closeOnDealloc: false)) {
                    if isStopped { close(connection) }
                    break
                }
            }
        }
        thread.name = "hybrid-vsock-accept"
        thread.start()
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        let first = lock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        // Wakes the blocked accept(2).
        shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
        unlink(path)
    }
}
#endif
