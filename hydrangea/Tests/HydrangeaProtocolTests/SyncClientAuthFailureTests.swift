import Foundation
import Testing

@testable import HydrangeaProtocol

/// What `SyncClient` does with a host frame it cannot open (OPT-0.1c). A frame that fails
/// authentication comes from a sender that does not share the session's keys, so no later frame
/// will open either: the client ends the connection (as the host does for the same failure)
/// rather than skipping frames on a dead session. A frame that decrypts but cannot be decoded
/// (an older client meeting a newer message) is still skipped.
@Suite struct SyncClientAuthFailureTests {
    /// One end of an in-memory ordered frame pipe.
    final class Link: FrameChannel, @unchecked Sendable {
        private var peer: Link?
        private let lock = NSLock()
        private var cont: AsyncStream<Data>.Continuation?
        private let stream: AsyncStream<Data>
        private var finished = false

        init() {
            var c: AsyncStream<Data>.Continuation?
            self.stream = AsyncStream { c = $0 }
            self.cont = c
        }

        static func pair() -> (Link, Link) {
            let a = Link()
            let b = Link()
            a.peer = b
            b.peer = a
            return (a, b)
        }

        var peerDescription: String { "test-link" }
        var transport: SyncTransportHint? { nil }
        func frames() -> AsyncStream<Data> { stream }
        func send(_ frame: Data) { peer?.deliver(frame) }
        private func deliver(_ frame: Data) {
            lock.lock(); defer { lock.unlock() }
            if !finished { cont?.yield(frame) }
        }
        func close() { finish(); peer?.finish() }
        private func finish() {
            lock.lock(); defer { lock.unlock() }
            if !finished { finished = true; cont?.finish() }
        }
    }

    /// The event kinds the tests watch, in arrival order.
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return names }

        func wait(for name: String, timeout: Duration) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while clock.now < deadline {
                if all.contains(name) { return true }
                try? await clock.sleep(for: .milliseconds(10))
            }
            return all.contains(name)
        }
    }

    /// A connected client, a scripted host and the host's established session.
    struct Rig {
        let client: SyncClient
        let hostEnd: Link
        let hostSession: SecureSession
        let seen: Seen
    }

    /// Runs the client against a scripted host: the host answers the IK handshake and the hello,
    /// and the rig is returned once the client reports `ready`.
    static func connect() async throws -> Rig {
        let hostIdentity = DeviceIdentity()
        let phone = DeviceIdentity()
        let (clientEnd, hostEnd) = Link.pair()
        let client = SyncClient(
            channel: clientEnd, identity: phone, hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: "phone-1", deviceLabel: "Phone",
            protocolVersion: SyncProtocol.version)
        let seen = Seen()
        let events = await client.start()
        Task {
            for await event in events {
                switch event {
                case .ready: seen.add("ready")
                case .sessionList: seen.add("sessionList")
                case .closed: seen.add("closed")
                case .failed: seen.add("failed")
                default: break
                }
            }
        }

        var incoming = hostEnd.frames().makeAsyncIterator()
        _ = await incoming.next()  // the plaintext preamble
        let driver = NoiseSession.makeResponder(identity: hostIdentity, psk: nil)
        while !driver.isComplete {
            if driver.isMyTurnToWrite {
                hostEnd.send(try driver.write())
            } else {
                let frame = try #require(await incoming.next())
                _ = try driver.read(frame)
            }
        }
        let session = try driver.session()
        let helloFrame = try #require(await incoming.next())
        guard case .hello = try session.open(ClientMsg.self, from: helloFrame) else {
            Issue.record("the first sealed frame was not a hello")
            throw CancellationError()
        }
        hostEnd.send(try session.seal(HostMsg.welcome(Welcome(
            grantedScope: .control, host: HostInfo(hostID: "h", hostName: "Mac"),
            capabilities: WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [])))))
        #expect(await seen.wait(for: "ready", timeout: .seconds(10)))
        return Rig(client: client, hostEnd: hostEnd, hostSession: session, seen: seen)
    }

    @Test func aTamperedHostFrameEndsTheClient() async throws {
        let rig = try await Self.connect()
        var frame = try rig.hostSession.seal(HostMsg.sessionList([]))
        frame[frame.startIndex] ^= 0xFF  // a ciphertext byte flipped in flight
        rig.hostEnd.send(frame)

        // The host keeps the pipe open and sends nothing else: the client must end by itself.
        let closed = await rig.seen.wait(for: "closed", timeout: .seconds(5))
        #expect(closed, "a frame that fails authentication must end the connection")
        #expect(!rig.seen.all.contains("sessionList"))
        rig.hostEnd.close()
    }

    @Test func anUndecodableButAuthenticFrameIsStillSkipped() async throws {
        let rig = try await Self.connect()
        // Authentic (sealed under the session keys) but not a `HostMsg` this build can decode.
        rig.hostEnd.send(try rig.hostSession.seal(["not": "a host message"]))
        // The next authentic frame still arrives: the connection was not ended.
        rig.hostEnd.send(try rig.hostSession.seal(HostMsg.sessionList([])))

        #expect(await rig.seen.wait(for: "sessionList", timeout: .seconds(5)))
        #expect(!rig.seen.all.contains("closed"))
        #expect(await rig.client.refusalLineCount == 1)
        #expect(await rig.client.lastRefusalLine?.contains("skipped a host frame") == true)
        rig.hostEnd.close()
    }
}
