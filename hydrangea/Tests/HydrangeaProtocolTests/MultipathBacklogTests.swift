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

}
