import Foundation
import Testing

@testable import HydrangeaProtocol

/// The full Hydrangea direct upgrade end to end on loopback (SYNC §3.3): the client driver
/// and host upgrader exchange offer → answer over an in-memory "relay", both punch real UDP
/// sockets, bring up RUDP over the punched sockets, and migrate a live mux session onto the
/// direct path — asserting frames sent before, during, and after the switch arrive in order
/// with no loss. This replaces the QUIC go/no-go gate: the RUDP path is pure POSIX, so the
/// whole thing runs anywhere (Linux CI included).
@Suite(.serialized) struct DirectUpgradeLoopbackTests {
    /// In-memory ordered relay channel pair (mirrors the CoreTests `MemoryChannel`).
    final class RelayPipe: FrameChannel, @unchecked Sendable {
        private let hint: SyncTransportHint?
        private var peer: RelayPipe?
        private let lock = NSLock()
        private var cont: AsyncStream<Data>.Continuation?
        private let stream: AsyncStream<Data>
        private var finished = false

        init(transport: SyncTransportHint?) {
            self.hint = transport
            var c: AsyncStream<Data>.Continuation?
            self.stream = AsyncStream { c = $0 }
            self.cont = c
        }

        static func pair(transport: SyncTransportHint?) -> (RelayPipe, RelayPipe) {
            let a = RelayPipe(transport: transport)
            let b = RelayPipe(transport: transport)
            a.peer = b
            b.peer = a
            return (a, b)
        }

        var peerDescription: String { "relay" }
        var transport: SyncTransportHint? { hint }
        func frames() -> AsyncStream<Data> { stream }
        func send(_ frame: Data) { peer?.deliver(frame) }
        private func deliver(_ frame: Data) {
            lock.lock(); defer { lock.unlock() }
            if !finished { cont?.yield(frame) }
        }
        func close() {
            finish(); peer?.finish()
        }
        private func finish() {
            lock.lock(); defer { lock.unlock() }
            if !finished { finished = true; cont?.finish() }
        }
    }

    @Test func upgradeMigratesLiveSessionInOrder() async throws {
        // Point candidate gathering at an in-process STUN responder (no public servers).
        let stun = try StunResponder()
        defer { stun.stop() }
        setenv("NUCLEIC_STUN_SERVERS", "127.0.0.1:\(stun.port)", 1)
        defer { unsetenv("NUCLEIC_STUN_SERVERS") }

        let (relayClient, relayHost) = RelayPipe.pair(transport: .relay)
        let clientMux = MultipathFrameChannel(primary: relayClient)
        let hostMux = MultipathFrameChannel(primary: relayHost)
        let key = MultipathFrameChannel.bindingKey(handshakeHash: Data(repeating: 5, count: 32))
        clientMux.arm(bindingKey: key)
        hostMux.arm(bindingKey: key)

        let hostSeen = FrameSink()
        let collect = Task { for await f in hostMux.frames() { await hostSeen.add(f) } }
        let clientDrain = Task { for await _ in clientMux.frames() {} }
        defer {
            collect.cancel()
            clientDrain.cancel()
        }

        let replies = DirectReplyBox()
        let host = DirectHostUpgrader(
            mux: hostMux,
            sendAnswer: { replies.deliver(.answer($0)) },
            sendGo: { replies.deliver(.go) },
            sendDecline: { replies.deliver(.decline($0)) })

        // Traffic before the upgrade.
        clientMux.send(Data("before-1".utf8))
        clientMux.send(Data("before-2".utf8))

        let upgraded = await DirectUpgradeDriver.run(
            mux: clientMux, attempts: 1, retryDelay: .seconds(1), replyTimeout: .seconds(15),
            replies: replies
        ) { msg in
            // Detached like the real ConnectionHandler → SyncHost path: the host's punch /
            // verify run concurrently with the client's, rather than blocking the driver.
            switch msg {
            case .directOffer(let offer): Task { await host.start(remoteOffer: offer) }
            case .directSelect(let sel): Task { await host.select(sel) }
            default: break
            }
        }
        try #require(upgraded, "loopback direct upgrade must complete")
        #expect(clientMux.activePath == .direct)

        // Traffic after the switch — must land after the pre-switch frames, in order.
        clientMux.send(Data("after-1".utf8))
        clientMux.send(Data("after-2".utf8))

        let frames = await hostSeen.wait(count: 4, timeout: .seconds(10))
        #expect(frames == [
            Data("before-1".utf8), Data("before-2".utf8),
            Data("after-1".utf8), Data("after-2".utf8),
        ])

        await host.cancel()
        clientMux.close()
        hostMux.close()
    }

    /// Thread-safe append-only log for outcome callbacks.
    final class Recorder<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [T] = []
        func append(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
        var all: [T] { lock.lock(); defer { lock.unlock() }; return items }

        func wait(count: Int, timeout: Duration) async -> [T] {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while clock.now < deadline, all.count < count {
                try? await clock.sleep(for: .milliseconds(20))
            }
            return all
        }
    }

    /// Stands in for `SyncHost`: a fresh `DirectHostUpgrader` per offer (superseding the last),
    /// and a decline for the offers listed in `declining`.
    actor HostSide {
        let mux: MultipathFrameChannel
        let replies: DirectReplyBox
        let outcomes: Recorder<DirectAttemptOutcome>
        let declining: Set<Int>
        private var offers = 0
        private var current: DirectHostUpgrader?

        init(mux: MultipathFrameChannel, replies: DirectReplyBox,
             outcomes: Recorder<DirectAttemptOutcome>, declining: Set<Int>) {
            self.mux = mux
            self.replies = replies
            self.outcomes = outcomes
            self.declining = declining
        }

        func offer(_ offer: DirectPunchOffer) async {
            offers += 1
            if declining.contains(offers) {
                replies.deliver(.decline("not yet"))
                return
            }
            await current?.supersede()
            let replies = self.replies
            let outcomes = self.outcomes
            let upgrader = DirectHostUpgrader(
                mux: mux, attempt: offers,
                sendAnswer: { replies.deliver(.answer($0)) },
                sendGo: { replies.deliver(.go) },
                sendDecline: { replies.deliver(.decline($0)) },
                onOutcome: { outcomes.append($0) })
            current = upgrader
            Task { await upgrader.start(remoteOffer: offer) }
        }

        func select(_ selected: DirectSelect) async {
            guard let current else { return }
            Task { await current.select(selected) }
        }

        func cancel() async { await current?.cancel() }
    }

    /// The session-long driver retries after a failed attempt (here a decline), reports every
    /// attempt, and after a failback from direct upgrades the same session again. Before
    /// 2026-12-06 a session got one attempt: the host refused every later offer.
    @Test func sessionDriverRetriesAndReupgradesAfterFailback() async throws {
        let stun = try StunResponder()
        defer { stun.stop() }
        setenv("NUCLEIC_STUN_SERVERS", "127.0.0.1:\(stun.port)", 1)
        defer { unsetenv("NUCLEIC_STUN_SERVERS") }

        let (relayClient, relayHost) = RelayPipe.pair(transport: .relay)
        let clientMux = MultipathFrameChannel(primary: relayClient)
        let hostMux = MultipathFrameChannel(primary: relayHost)
        let key = MultipathFrameChannel.bindingKey(handshakeHash: Data(repeating: 7, count: 32))
        clientMux.arm(bindingKey: key)
        hostMux.arm(bindingKey: key)
        let hostDrain = Task { for await _ in hostMux.frames() {} }
        let clientDrain = Task { for await _ in clientMux.frames() {} }

        let replies = DirectReplyBox()
        let clientOutcomes = Recorder<DirectAttemptOutcome>()
        let hostOutcomes = Recorder<DirectAttemptOutcome>()
        let host = HostSide(
            mux: hostMux, replies: replies, outcomes: hostOutcomes, declining: [1])
        let schedule = DirectRetrySchedule(
            quickDelay: .milliseconds(200), directPoll: .milliseconds(100),
            minimumHealthyDirect: .zero)
        let driver = Task {
            await DirectUpgradeDriver.runForSession(
                mux: clientMux, replies: replies, trigger: DirectUpgradeTrigger(),
                schedule: schedule, replyTimeout: .seconds(15),
                send: { msg in
                    switch msg {
                    case .directOffer(let offer): Task { await host.offer(offer) }
                    case .directSelect(let sel): Task { await host.select(sel) }
                    default: break
                    }
                },
                onOutcome: { clientOutcomes.append($0) })
        }
        defer {
            driver.cancel()
            replies.finish()
            hostDrain.cancel()
            clientDrain.cancel()
            clientMux.close()
            hostMux.close()
        }

        let first = await clientOutcomes.wait(count: 2, timeout: .seconds(30))
        try #require(first.count >= 2)
        #expect(first[0].result == .failed(.declined("not yet")))
        #expect(first[0].role == .client && first[0].attempt == 1)
        #expect(first[1].succeeded && first[1].attempt == 2)
        #expect(first[1].localNAT != nil && first[1].remoteCandidates != nil)
        #expect(clientMux.activePath == .direct)
        let hostFirst = await hostOutcomes.wait(count: 1, timeout: .seconds(5))
        #expect(hostFirst.first?.role == .host)
        #expect(hostFirst.first?.succeeded == true)

        // The direct path drops: the mux fails back losslessly, and the driver upgrades again.
        clientMux.failbackToRelay()
        let again = await clientOutcomes.wait(count: 3, timeout: .seconds(30))
        try #require(again.count >= 3)
        #expect(again[2].succeeded && again[2].attempt == 3)
        #expect(clientMux.activePath == .direct)

        await host.cancel()
    }

    /// A minimal in-process STUN responder (reflects the observed source as XOR-MAPPED-
    /// ADDRESS) so candidate gathering classifies against loopback.
    final class StunResponder: @unchecked Sendable {
        let port: UInt16
        private let socket: UDPSocket
        private let task: Task<Void, Never>

        init() throws {
            let s = try UDPSocket(port: 0, ipv6: false)
            self.socket = s
            self.port = s.localPort
            self.task = Task {
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    guard let packet = try? await s.receive(deadline: clock.now + .seconds(30))
                    else { continue }
                    guard packet.data.count >= 20 else { continue }
                    let txid = Data(packet.data.suffix(12))
                    var r = Data([0x01, 0x01, 0x00, 0x0C, 0x21, 0x12, 0xA4, 0x42])
                    r += txid
                    r += Data([0x00, 0x20, 0x00, 0x08])
                    let xport = packet.from.port ^ UInt16(StunMessage.magicCookie >> 16)
                    r += Data([0x00, 0x01, UInt8(xport >> 8), UInt8(xport & 0xFF)])
                    let octets = packet.from.ip.split(separator: ".").compactMap { UInt8($0) }
                    r += Data(zip(octets, [0x21, 0x12, 0xA4, 0x42]).map(^))
                    try? s.send(r, to: packet.from)
                }
            }
        }

        func stop() {
            task.cancel()
            socket.closeSocket()
        }
    }
}
