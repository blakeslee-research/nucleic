import Foundation
import Testing
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// `MultipathFrameChannel`'s write-queue accounting. The mux owns a backlog for the copies only it
/// holds — retransmit entries (until the peer's ack, or until a failback flush hands them to the
/// relay leg) and sends parked mid-failback (until flushed) — and reports `outboundBacklogBytes` as
/// own + primary + direct, with every layer charging the one bound account.
///
/// The peer is scripted by hand (raw pipe ends) so each state — acked, failing back, flushed — is
/// reached deterministically.
@Suite struct MultipathBacklogTests {
    typealias Pipe = MultipathChannelTests.PipeChannel

    /// A leg that reports a write queue like a real transport: `send` charges it, and nothing
    /// completes until the test calls `completeAll()`.
    final class CountingLeg: FrameChannel, @unchecked Sendable {
        let inner: Pipe
        let backlog = OutboundBacklog()

        init(_ inner: Pipe) { self.inner = inner }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { inner.transport }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) {
            backlog.enqueued(frame.count)
            inner.send(frame)
        }
        func close() {
            inner.close()
            backlog.close()
        }
        var outboundBacklogBytes: Int? { backlog.bytes }
        func bindOutboundAccount(_ account: OutboundByteAccount) { backlog.bind(account) }
        func completeAll() { backlog.written(backlog.bytes) }
    }

    actor ControlLog {
        private(set) var kinds: [MultipathFrameChannel.Control.Kind] = []
        func append(_ kind: MultipathFrameChannel.Control.Kind) { kinds.append(kind) }
        func contains(_ kind: MultipathFrameChannel.Control.Kind) -> Bool { kinds.contains(kind) }
    }

    /// An upgraded mux (`mux`) facing a scripted peer: `relayPeer` / `directPeer` are the raw ends.
    struct Harness {
        let mux: MultipathFrameChannel
        let relay: CountingLeg
        let direct: CountingLeg
        let relayPeer: Pipe
        let directPeer: Pipe
        let account: OutboundByteAccount
        let relayControls = ControlLog()
        static let keyMaterial = Data(repeating: 7, count: 32)
        let key = MultipathFrameChannel.bindingKey(handshakeHash: Harness.keyMaterial)

        /// Peer → mux direct-leg control (`ack`).
        func peerAcks(through seq: UInt64) {
            directPeer.send(
                MultipathFrameChannel.sequenced(
                    seq: MultipathFrameChannel.controlSeqSentinel,
                    frame: MultipathFrameChannel.Control.encode(.ack, generation: 1, value: seq, key: key)))
        }

        /// Peer → mux relay-leg control (`resyncAck` with the peer's received count).
        func peerAnswersResync(received: UInt64) {
            relayPeer.send(
                MultipathFrameChannel.Control.encode(.resyncAck, generation: 1, value: received, key: key))
        }

        /// What the mux holds beyond its two legs' own queues.
        var ownBytes: Int {
            (mux.outboundBacklogBytes ?? 0) - relay.backlog.bytes - direct.backlog.bytes
        }
    }

    /// `bindBeforeAttach` binds the account while only the relay leg exists, so the direct leg
    /// has to pick it up when it is attached later.
    private func upgraded(bindBeforeAttach: Bool) async throws -> Harness {
        let budget = OutboundByteBudget(processLimit: .max, peerLimit: .max)
        let account = budget.account(peer: "peer-mux")
        let (relayLocal, relayPeer) = Pipe.pair(transport: .relay)
        let (directLocal, directPeer) = Pipe.pair(transport: .direct)
        let relay = CountingLeg(relayLocal)
        let direct = CountingLeg(directLocal)
        let mux = MultipathFrameChannel(primary: relay)
        let harness = Harness(
            mux: mux, relay: relay, direct: direct, relayPeer: relayPeer, directPeer: directPeer,
            account: account)
        mux.arm(bindingKey: harness.key)
        if bindBeforeAttach { mux.bindOutboundAccount(account) }
        mux.attachDirect(direct)
        if !bindBeforeAttach { mux.bindOutboundAccount(account) }

        // Peer: answer the mux's PROBE on the direct leg; note control frames on the relay leg.
        let keyMaterial = Harness.keyMaterial
        Task { [directPeer] in
            let key = MultipathFrameChannel.bindingKey(handshakeHash: keyMaterial)
            for await raw in directPeer.frames() {
                guard let (seq, frame) = MultipathFrameChannel.desequence(raw),
                      seq == MultipathFrameChannel.controlSeqSentinel,
                      let control = MultipathFrameChannel.Control.decode(frame, key: key),
                      control.kind == .probe
                else { continue }
                directPeer.send(
                    MultipathFrameChannel.sequenced(
                        seq: MultipathFrameChannel.controlSeqSentinel,
                        frame: MultipathFrameChannel.Control.encode(
                            .probeAck, generation: control.generation, value: control.value, key: key)))
            }
        }
        let relayControls = harness.relayControls
        Task { [relayPeer] in
            let key = MultipathFrameChannel.bindingKey(handshakeHash: keyMaterial)
            for await frame in relayPeer.frames() {
                if let control = MultipathFrameChannel.Control.decode(frame, key: key) {
                    await relayControls.append(control.kind)
                }
            }
        }

        let switched = await mux.verifyAndSwitch(timeout: .seconds(3))
        try #require(switched)
        // Probe and SWITCH are written; start from a clean ledger.
        relay.completeAll()
        direct.completeAll()
        return harness
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() { return true }
            try? await clock.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func payload(_ i: Int, size: Int = 1_000) -> Data {
        Data(repeating: UInt8(i & 0xFF), count: size)
    }

    @Test func retransmitBytesAreChargedUntilTheMuxAckTrimsThem() async throws {
        for bindBeforeAttach in [true, false] {
            let h = try await upgraded(bindBeforeAttach: bindBeforeAttach)
            #expect(h.account.charged == 0)
            #expect(h.mux.outboundBacklogBytes == 0)

            for i in 1...3 { h.mux.send(payload(i)) }
            // Own retransmit copies (3 × 1000) + the direct leg's queue (3 × (8 + 1000)).
            #expect(h.ownBytes == 3_000)
            #expect(h.direct.backlog.bytes == 3 * 1_008)
            #expect(h.relay.backlog.bytes == 0)
            #expect(h.mux.outboundBacklogBytes == 3_000 + 3 * 1_008)
            #expect(h.account.charged == h.mux.outboundBacklogBytes)

            // The direct leg writing them out does not release the mux's copies — only the ack does.
            h.direct.completeAll()
            #expect(h.ownBytes == 3_000)
            #expect(h.account.charged == 3_000)

            h.peerAcks(through: 2)
            #expect(await waitUntil { h.ownBytes == 1_000 })
            #expect(h.account.charged == 1_000)

            h.peerAcks(through: 3)
            #expect(await waitUntil { h.ownBytes == 0 })
            #expect(h.account.charged == 0)
            h.mux.close()
        }
    }

    @Test func closeReleasesEverythingTheMuxHolds() async throws {
        let h = try await upgraded(bindBeforeAttach: true)
        for i in 1...4 { h.mux.send(payload(i)) }
        #expect(h.account.charged == 4_000 + 4 * 1_008)

        h.mux.close()
        #expect(h.mux.outboundBacklogBytes == 0)
        #expect(h.account.charged == 0)

        // Nothing is charged after close.
        h.mux.send(payload(9))
        #expect(h.account.charged == 0)
    }

    @Test func failbackFlushMovesTheChargeToTheRelayLeg() async throws {
        let h = try await upgraded(bindBeforeAttach: true)
        for i in 1...3 { h.mux.send(payload(i)) }
        h.direct.completeAll()
        #expect(h.ownBytes == 3_000)

        h.mux.failbackToRelay()
        // The mux has sent RESYNC; it is now waiting on the peer's count.
        #expect(await waitUntil { await h.relayControls.contains(.resync) })
        h.relay.completeAll() // the RESYNC marker itself is written
        #expect(h.ownBytes == 3_000) // retransmit copies still wait on the exchange

        // The peer processed none of the direct frames: all three are replayed on the relay leg.
        h.peerAnswersResync(received: 0)
        #expect(await waitUntil { h.mux.activePath == .relay && h.ownBytes == 0 })

        // The charge moved: own copies are gone, the relay leg's queue holds the three frames, and
        // the account sees exactly that (the dead direct leg released its queue on close).
        #expect(h.relay.backlog.bytes == 3_000)
        #expect(h.mux.outboundBacklogBytes == 3_000)
        #expect(h.account.charged == 3_000)

        h.relay.completeAll()
        #expect(h.account.charged == 0)
        h.mux.close()
    }

    @Test func failbackReleasesOnlyTheBytesTheRelayLegIsGivenAndTheAckedOnesAreAlreadyGone() async throws {
        let h = try await upgraded(bindBeforeAttach: false)
        for i in 1...4 { h.mux.send(payload(i)) }
        h.direct.completeAll()
        h.peerAcks(through: 1)
        #expect(await waitUntil { h.ownBytes == 3_000 })

        h.mux.failbackToRelay()
        #expect(await waitUntil { await h.relayControls.contains(.resync) })
        h.relay.completeAll()
        // The peer got frames through seq 2: seqs 3 and 4 are replayed; seq 2's copy is dropped
        // without being resent.
        h.peerAnswersResync(received: 2)
        #expect(await waitUntil { h.mux.activePath == .relay && h.ownBytes == 0 })
        #expect(h.relay.backlog.bytes == 2_000)
        #expect(h.account.charged == 2_000)
        h.mux.close()
    }

    @Test func sendsParkedDuringFailbackAreCountedUntilFlushed() async throws {
        let h = try await upgraded(bindBeforeAttach: true)
        h.mux.send(payload(1))
        h.direct.completeAll()

        h.mux.failbackToRelay()
        #expect(await waitUntil { await h.relayControls.contains(.resync) })
        h.relay.completeAll()

        // Mid-failback: new sends park in the mux and nothing reaches either leg.
        for i in 2...4 { h.mux.send(payload(i, size: 2_000)) }
        #expect(h.relay.backlog.bytes == 0)
        #expect(h.direct.backlog.bytes == 0)
        // retransmit (1 × 1000) + parked (3 × 2000)
        #expect(h.ownBytes == 1_000 + 6_000)
        #expect(h.mux.outboundBacklogBytes == 7_000)
        #expect(h.account.charged == 7_000)

        // Peer processed frame 1 already: only the parked sends reach the relay leg on flush.
        h.peerAnswersResync(received: 1)
        #expect(await waitUntil { h.mux.activePath == .relay && h.ownBytes == 0 })
        #expect(h.relay.backlog.bytes == 6_000)
        #expect(h.account.charged == 6_000)
        h.mux.close()
        #expect(h.account.charged == 0)
    }

    @Test func oneAckTrimsThousandsOfSmallRetransmitEntriesWithExactAccounting() async throws {
        let h = try await upgraded(bindBeforeAttach: true)
        let frames = 5_000
        let size = 16
        for i in 1...frames { h.mux.send(payload(i, size: size)) }
        h.direct.completeAll()
        #expect(h.ownBytes == frames * size)
        #expect(h.account.charged == frames * size)

        // One ack for all but the last two frames releases the whole prefix, byte for byte.
        h.peerAcks(through: UInt64(frames - 2))
        #expect(await waitUntil { h.ownBytes == 2 * size })
        #expect(h.account.charged == 2 * size)

        // A stale (already-trimmed) ack changes nothing; the final one empties the queue.
        h.peerAcks(through: 10)
        h.peerAcks(through: UInt64(frames))
        #expect(await waitUntil { h.ownBytes == 0 })
        #expect(h.account.charged == 0)
        h.mux.close()
    }
}
