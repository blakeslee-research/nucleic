import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// OPT-0.8.3: a client's writes ran on the cooperative pool. A write blocks while the peer's receive
/// buffer is full, so a daemon that stops reading, and a few concurrent sends, held every pool thread
/// and nothing else in the process could run. The writes now run on the connection's own serial queue.
///
/// The peer here is a bare Unix socket that answers the handshake and then never reads. Every
/// descriptor and thread the test makes is closed on the way out.
@Suite("ControlClient: writes stay off the cooperative pool", .serialized)
struct ControlClientHazardTests {
    /// A listener that accepts one connection, answers `hello` with `welcome`, then holds the
    /// connection open without reading another byte, until ``stop()``.
    private final class StallingDaemon: @unchecked Sendable {
        let path: String
        private var listenFD: Int32 = -1
        private let lock = NSLock()
        private var accepted: Int32 = -1
        private let release = DispatchSemaphore(value: 0)
        private let finished = DispatchSemaphore(value: 0)

        init() throws {
            path = "/tmp/hyd-cl-\(UUID().uuidString.prefix(8).lowercased()).sock"
            #if canImport(Glibc)
            let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
            #else
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            #endif
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                for (index, byte) in bytes.enumerated() { raw[index] = byte }
                raw[bytes.count] = 0
            }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(fd, 4) == 0 else {
                close(fd)
                if bound == 0 { unlink(path) }  // bound here, so the file is ours to remove
                throw POSIXError(.EADDRINUSE)
            }
            listenFD = fd
            let thread = Thread { [self] in serve() }
            thread.name = "test-stalling-daemon"
            thread.start()
        }

        private func serve() {
            defer { finished.signal() }
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            lock.withLock { accepted = client }
            let socket = ControlStreamSocket(fd: client)
            // Read the hello, answer it, then stop reading.
            let accumulator = ControlCodec.accumulator()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var hello = false
            while !hello {
                let count = socket.read(into: &buffer)
                guard count > 0, let frames = try? accumulator.push(Data(buffer[0..<count])) else {
                    socket.close()
                    return
                }
                hello = !frames.isEmpty
            }
            let welcome = ControlReplyFrame(
                id: 0,
                reply: .welcome(
                    ControlWelcome(
                        version: 1, daemon: "stalling", hostID: "h", hostName: "h", verbs: [],
                        peer: ControlPeer(uid: 0, gid: 0, pid: nil, grant: .sameUser))))
            if let bytes = try? ControlCodec.encode(welcome) { _ = socket.writeAll(ControlCodec.framed(bytes)) }
            release.wait()
            socket.shutdown()
            socket.close()
        }

        /// Hang up on the client: the accepted connection is closed, which also ends a write that
        /// is blocked on it (shutting the client's own end does not).
        func hangUp() { release.signal() }

        func stop() {
            release.signal()
            // A daemon that never accepted: a connection unblocks `accept`.
            if lock.withLock({ accepted }) < 0, let wake = try? ControlStreamSocket.dial(path: path) {
                wake.shutdown()
                wake.close()
            }
            finished.wait()
            close(listenFD)
            unlink(path)
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    @Test("clientWritesDoNotBlockTheCooperativePool: 50 sends to a peer that never reads leave the pool free")
    func clientWritesDoNotBlockTheCooperativePool() async throws {
        let daemon = try StallingDaemon()
        defer { daemon.stop() }
        let client = try await HydrangeadControlClient.connect(path: daemon.path, client: "tests")

        // One megabyte each: far more than a socket buffer holds, so the first write to a peer that
        // reads nothing blocks for good, and the rest wait behind it.
        let input = AgentInput(text: String(repeating: "x", count: 1_000_000))
        let sends = (0..<50).map { _ in
            Task { _ = try? await client.send(.sessionInput(ControlSessionInput(sessionID: SessionID(rawValue: "S-stall"), input: input))) }
        }

        // An unrelated task, started half a second after the sends: it needs a pool thread. Every
        // wait here is a dispatch timer, not the pool, which may be the thing that is stuck (even
        // `Task.sleep` could not resume then).
        let ran = Flag()
        let ranInTime = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { Task { ran.set() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                let verdict = ran.isSet
                // Whatever the verdict, release the blocked writes so the test can end.
                client.close()
                daemon.hangUp()
                continuation.resume(returning: verdict)
            }
        }
        #expect(ranInTime, "an unrelated task did not run within 1 s of its start: the pool is blocked in writes")
        for send in sends { await send.value }
    }

    @Test("a send to a closed connection still fails with closed, from the writer queue")
    func sendAfterCloseFails() async throws {
        let daemon = try StallingDaemon()
        defer { daemon.stop() }
        let client = try await HydrangeadControlClient.connect(path: daemon.path, client: "tests")
        client.close()
        await #expect(throws: HydrangeadControlClient.Failure.closed) {
            _ = try await client.send(.ping)
        }
    }
}
