import Foundation
import Testing

@testable import HydrangeaProtocol

/// `AuditChainVerifier` over signed `VaultAuditEvent` chains (credential vault plan §6.1.4, W3):
/// the six verdicts, draining, forks, restarts, replays of a left chain, the baseline, and the cap.
@Suite struct AuditChainVerifierTests {
    typealias Verifier = AuditChainVerifier<VaultAuditEvent>

    let identity = DeviceIdentity()
    var key: Data { identity.signingPublicKey }

    /// A signed event at `seq` on `chainID` that differs from the chain's own (another kind).
    func other(
        seq: UInt64, chainID: Data = VaultAuditTesting.chainA, prevHash: Data,
        kind: VaultAuditKind = .refused
    ) throws -> VaultAuditEvent {
        try VaultAuditTesting.bare(chainID: chainID, seq: seq, prevHash: prevHash, kind: kind)
            .signed(with: identity.sign)
    }

    // MARK: Appended and duplicate

    @Test func threeLinkedEventsAppend() throws {
        let events = try VaultAuditTesting.chain(identity, count: 3)
        var verifier = Verifier()
        #expect(verifier.through(origin: "origin-a") == nil)
        for event in events {
            #expect(verifier.ingest(event, signingPublicKey: key) == .appended)
        }
        #expect(verifier.through(origin: "origin-a") == 3)
        #expect(verifier.chainID(origin: "origin-a") == VaultAuditTesting.chainA)
        #expect(verifier.forks(origin: "origin-a").isEmpty)
        #expect(try events[1].prevHash == events[0].eventHash())
        #expect(try events[2].prevHash == events[1].eventHash())
    }

    // MARK: Rejected

    @Test func badSignaturesAndMalformedEventsAreRejected() throws {
        let events = try VaultAuditTesting.chain(identity, count: 2)
        var verifier = Verifier()
        #expect(verifier.ingest(events[0], signingPublicKey: DeviceIdentity().signingPublicKey) == .rejected)
        #expect(verifier.through(origin: "origin-a") == nil, "a rejected event sets no baseline")

        #expect(verifier.ingest(events[0], signingPublicKey: key) == .appended)
        var tampered = events[1]
        tampered.kind = .accepted
        #expect(verifier.ingest(tampered, signingPublicKey: key) == .rejected)
        var truncated = events[1]
        truncated.signature = Data(truncated.signature.prefix(63))
        #expect(verifier.ingest(truncated, signingPublicKey: key) == .rejected)
        #expect(verifier.through(origin: "origin-a") == 1)

        // A seq-1 event must carry the genesis prevHash, even when validly signed.
        var badStart = VaultAuditTesting.bare(chainID: VaultAuditTesting.chainB, seq: 1)
        badStart.prevHash = Data(repeating: 0x01, count: 32)
        let signedBadStart = try badStart.signed(with: identity.sign)
        #expect(verifier.ingest(signedBadStart, signingPublicKey: key) == .rejected)
        var fresh = Verifier()
        #expect(fresh.ingest(signedBadStart, signingPublicKey: key) == .rejected)
        #expect(verifier.ingest(events[1], signingPublicKey: key) == .appended)
    }

    // MARK: Gaps

    @Test func gapsAreHeldAndDrainedInOrder() throws {
        let events = try VaultAuditTesting.chain(identity, count: 5)
        var verifier = Verifier()
        #expect(verifier.ingest(events[0], signingPublicKey: key) == .appended)
        #expect(verifier.ingest(events[3], signingPublicKey: key) == .heldGap)
        #expect(verifier.ingest(events[2], signingPublicKey: key) == .heldGap)
        #expect(verifier.ingest(events[3], signingPublicKey: key) == .duplicate)
        #expect(verifier.heldCount(origin: "origin-a") == 2)
        #expect(verifier.through(origin: "origin-a") == 1)

        // Seq 2 fills the gap: 3 and 4 follow it out of the held set.
        #expect(verifier.ingest(events[1], signingPublicKey: key) == .appended)
        #expect(verifier.through(origin: "origin-a") == 4)
        #expect(verifier.heldCount(origin: "origin-a") == 0)
        #expect(verifier.ingest(events[4], signingPublicKey: key) == .appended)
        #expect(verifier.through(origin: "origin-a") == 5)
    }

    @Test func heldEventsAreCappedPerOrigin() throws {
        let cap = Verifier.maximumHeld
        #expect(cap == 1000)
        var verifier = Verifier()
        let first = try VaultAuditTesting.chain(identity, count: 1)
        #expect(verifier.ingest(first[0], signingPublicKey: key) == .appended)
        // Gap events at seq 3, 4, ...: each validly signed, none linkable yet.
        for offset in 0..<cap {
            let event = try other(
                seq: 3 + UInt64(offset), prevHash: Data(repeating: 0x33, count: 32))
            #expect(verifier.ingest(event, signingPublicKey: key) == .heldGap)
        }
        #expect(verifier.heldCount(origin: "origin-a") == cap)
        let overflow = try other(seq: 3 + UInt64(cap), prevHash: Data(repeating: 0x33, count: 32))
        #expect(verifier.ingest(overflow, signingPublicKey: key) == .rejected)
        #expect(verifier.heldCount(origin: "origin-a") == cap)

        // The cap is per origin: another origin still holds gaps.
        let elsewhere = try VaultAuditTesting.bare(
            origin: "origin-b", seq: 1).signed(with: identity.sign)
        #expect(verifier.ingest(elsewhere, signingPublicKey: key) == .appended)
        let elsewhereGap = try VaultAuditTesting.bare(
            origin: "origin-b", seq: 5, prevHash: Data(repeating: 0x44, count: 32)
        ).signed(with: identity.sign)
        #expect(verifier.ingest(elsewhereGap, signingPublicKey: key) == .heldGap)
    }

    // MARK: Forks

    @Test func aDifferentEventAtAnAppendedSeqIsAFork() throws {
        let events = try VaultAuditTesting.chain(identity, count: 3)
        var verifier = Verifier()
        for event in events { _ = verifier.ingest(event, signingPublicKey: key) }
        let forked = try other(seq: 2, prevHash: try events[0].eventHash())
        #expect(verifier.ingest(forked, signingPublicKey: key) == .fork)
        #expect(verifier.through(origin: "origin-a") == 3, "a fork does not move the head")

        let forks = verifier.forks(origin: "origin-a")
        #expect(forks.count == 1)
        #expect(forks.first?.shape == .differentEvent)
        #expect(forks.first?.seq == 2)
        #expect(try forks.first?.knownHash == events[1].eventHash())
        #expect(try forks.first?.conflictingHash == forked.eventHash())
        #expect(forks.first?.conflicting == forked)
    }

    // MARK: Restarts and replays

    @Test func replayingALeftChainIsRejectedAndCannotMoveTheOriginBack() throws {
        let old = try VaultAuditTesting.chain(identity, count: 4)
        let new = try VaultAuditTesting.chain(
            identity, chainID: VaultAuditTesting.chainB, count: 2, kind: .chainStarted, atOffset: 100)
        var verifier = Verifier()
        for event in old.prefix(3) { _ = verifier.ingest(event, signingPublicKey: key) }
        // A held gap of the old chain is dropped by the restart.
        #expect(verifier.ingest(
            try other(seq: 5, prevHash: Data(repeating: 0x77, count: 32)), signingPublicKey: key)
            == .heldGap)
        #expect(verifier.ingest(new[0], signingPublicKey: key) == .restart)
        #expect(verifier.heldCount(origin: "origin-a") == 0)

        // Every event of the old chain, its seq 1 included, is now rejected.
        for event in old {
            #expect(verifier.ingest(event, signingPublicKey: key) == .rejected)
        }
        #expect(verifier.chainID(origin: "origin-a") == VaultAuditTesting.chainB)
        #expect(verifier.through(origin: "origin-a") == 1)
        #expect(verifier.ingest(new[1], signingPublicKey: key) == .appended)
    }

    // MARK: Stale restarts (review fixes 2026-11-13, item 7)

    // MARK: Baseline

    // MARK: Generic

}
