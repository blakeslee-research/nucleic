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

    @Test func identicalEventsAreDuplicates() throws {
        let events = try VaultAuditTesting.chain(identity, count: 3)
        var verifier = Verifier()
        for event in events { _ = verifier.ingest(event, signingPublicKey: key) }
        #expect(verifier.ingest(events[1], signingPublicKey: key) == .duplicate)
        #expect(verifier.ingest(events[2], signingPublicKey: key) == .duplicate)

        // The same content signed again (Ed25519 signatures may differ) is the same event.
        var unsigned = events[1]
        unsigned.signature = Data()
        let resigned = try unsigned.signed(with: identity.sign)
        #expect(verifier.ingest(resigned, signingPublicKey: key) == .duplicate)
        #expect(verifier.through(origin: "origin-a") == 3)
        #expect(verifier.forks(origin: "origin-a").isEmpty)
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

    @Test func aDifferentEventAtAHeldSeqIsAFork() throws {
        let events = try VaultAuditTesting.chain(identity, count: 4)
        var verifier = Verifier()
        _ = verifier.ingest(events[0], signingPublicKey: key)
        #expect(verifier.ingest(events[3], signingPublicKey: key) == .heldGap)
        let rival = try other(seq: 4, prevHash: try events[2].eventHash())
        #expect(verifier.ingest(rival, signingPublicKey: key) == .fork)
        #expect(verifier.forks(origin: "origin-a").first?.conflicting == rival)
        // The first one stays held and drains once the gap fills.
        #expect(verifier.ingest(events[1], signingPublicKey: key) == .appended)
        #expect(verifier.ingest(events[2], signingPublicKey: key) == .appended)
        #expect(verifier.through(origin: "origin-a") == 4)
    }

    @Test func aNextEventThatDoesNotLinkIsAFork() throws {
        let events = try VaultAuditTesting.chain(identity, count: 2)
        var verifier = Verifier()
        _ = verifier.ingest(events[0], signingPublicKey: key)
        let unlinked = try other(seq: 2, prevHash: Data(repeating: 0x55, count: 32))
        #expect(verifier.ingest(unlinked, signingPublicKey: key) == .fork)
        #expect(verifier.forks(origin: "origin-a").first?.shape == .brokenLink)
        #expect(verifier.through(origin: "origin-a") == 1)
        #expect(verifier.ingest(events[1], signingPublicKey: key) == .appended)
    }

    @Test func aHeldEventThatDoesNotLinkIsAForkWhenDrained() throws {
        let events = try VaultAuditTesting.chain(identity, count: 2)
        var verifier = Verifier()
        _ = verifier.ingest(events[0], signingPublicKey: key)
        let unlinked = try other(seq: 3, prevHash: Data(repeating: 0x66, count: 32))
        #expect(verifier.ingest(unlinked, signingPublicKey: key) == .heldGap)
        // Seq 2 appends, then meets a held seq 3 that does not follow it: the verdict says fork.
        #expect(verifier.ingest(events[1], signingPublicKey: key) == .fork)
        #expect(verifier.through(origin: "origin-a") == 2)
        #expect(verifier.heldCount(origin: "origin-a") == 0)
        #expect(verifier.forks(origin: "origin-a").first?.shape == .brokenLink)
        #expect(verifier.forks(origin: "origin-a").first?.conflicting == unlinked)
    }

    // MARK: Restarts and replays

    @Test func aNewChainAtSeqOneIsARestart() throws {
        let old = try VaultAuditTesting.chain(identity, count: 3)
        // Written after the old chain's head (item 7: only a newer first event restarts).
        let new = try VaultAuditTesting.chain(
            identity, chainID: VaultAuditTesting.chainB, count: 2, kind: .chainStarted, atOffset: 100)
        var verifier = Verifier()
        for event in old { _ = verifier.ingest(event, signingPublicKey: key) }
        #expect(verifier.ingest(new[0], signingPublicKey: key) == .restart)
        #expect(verifier.chainID(origin: "origin-a") == VaultAuditTesting.chainB)
        #expect(verifier.through(origin: "origin-a") == 1)
        #expect(verifier.ingest(new[1], signingPublicKey: key) == .appended)
        #expect(verifier.ingest(new[0], signingPublicKey: key) == .duplicate)
    }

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

    @Test func aNewChainAboveSeqOneIsHeldUntilItsStartArrives() throws {
        let old = try VaultAuditTesting.chain(identity, count: 2)
        let new = try VaultAuditTesting.chain(
            identity, chainID: VaultAuditTesting.chainC, count: 3, kind: .chainStarted, atOffset: 100)
        var verifier = Verifier()
        for event in old { _ = verifier.ingest(event, signingPublicKey: key) }
        #expect(verifier.ingest(new[1], signingPublicKey: key) == .heldGap)
        #expect(verifier.ingest(new[2], signingPublicKey: key) == .heldGap)
        #expect(verifier.chainID(origin: "origin-a") == VaultAuditTesting.chainA)
        #expect(verifier.through(origin: "origin-a") == 2)

        #expect(verifier.ingest(new[0], signingPublicKey: key) == .restart)
        #expect(verifier.chainID(origin: "origin-a") == VaultAuditTesting.chainC)
        #expect(verifier.through(origin: "origin-a") == 3, "the held events of the new chain drained")
    }

    // MARK: Stale restarts (review fixes 2026-11-13, item 7)

    @Test func anOlderChainsFirstEventAfterTheBaselineIsAForkNotARestart() throws {
        // The live chain, first seen at seq 57 (catch-up after the retention floor), written at base + 1_000 and on.
        let live = try VaultAuditTesting.chain(identity, count: 60, atOffset: 1_000)
        // An older chain the verifier never saw: its first event was written before the live head.
        let older = try VaultAuditTesting.chain(
            identity, chainID: VaultAuditTesting.chainB, count: 3, kind: .chainStarted)
        var verifier = Verifier()
        #expect(verifier.ingest(live[56], signingPublicKey: key) == .appended)
        #expect(verifier.ingest(older[0], signingPublicKey: key) == .fork)
        #expect(verifier.chainID(origin: "origin-a") == VaultAuditTesting.chainA, "the live chain stays")
        #expect(verifier.through(origin: "origin-a") == 57)
        let fork = try #require(verifier.forks(origin: "origin-a").first)
        #expect(fork.shape == .staleRestart)
        #expect(fork.conflicting == older[0])
        #expect(try fork.knownHash == live[56].eventHash())
        // The older chain is refused from then on, and the live chain goes on.
        #expect(verifier.ingest(older[1], signingPublicKey: key) == .rejected)
        #expect(verifier.ingest(older[0], signingPublicKey: key) == .rejected)
        #expect(verifier.ingest(live[57], signingPublicKey: key) == .appended)
        #expect(verifier.through(origin: "origin-a") == 58)
    }

    @Test func aFirstEventAtTheHeadsOwnTimeIsAFork() throws {
        let live = try VaultAuditTesting.chain(identity, count: 3)
        var verifier = Verifier()
        for event in live { _ = verifier.ingest(event, signingPublicKey: key) }
        // seq 1 of chain C at exactly the head's time (base + 3): not newer.
        var same = VaultAuditTesting.bare(chainID: VaultAuditTesting.chainC, seq: 1, kind: .chainStarted, atOffset: 2)
        same.atMilliseconds = live[2].atMilliseconds
        #expect(verifier.ingest(try same.signed(with: identity.sign), signingPublicKey: key) == .fork)
        #expect(verifier.chainID(origin: "origin-a") == VaultAuditTesting.chainA)
        // One millisecond later it is a restart.
        let later = try VaultAuditTesting.bare(
            chainID: VaultAuditTesting.chainB, seq: 1, kind: .chainStarted, atOffset: 3
        ).signed(with: identity.sign)
        #expect(later.atMilliseconds == live[2].atMilliseconds + 1)
        #expect(verifier.ingest(later, signingPublicKey: key) == .restart)
    }

    @Test func heldGapsOfAStaleChainAreDropped() throws {
        let live = try VaultAuditTesting.chain(identity, count: 3, atOffset: 1_000)
        let older = try VaultAuditTesting.chain(
            identity, chainID: VaultAuditTesting.chainB, count: 3, kind: .chainStarted)
        var verifier = Verifier()
        for event in live { _ = verifier.ingest(event, signingPublicKey: key) }
        #expect(verifier.ingest(older[2], signingPublicKey: key) == .heldGap)
        #expect(verifier.ingest(older[0], signingPublicKey: key) == .fork)
        #expect(verifier.heldCount(origin: "origin-a") == 0)
        #expect(verifier.through(origin: "origin-a") == 3)
    }

    // MARK: Baseline

    @Test func theFirstEventSetsTheBaselineAtAnySeq() throws {
        let events = try VaultAuditTesting.chain(identity, count: 60)
        var verifier = Verifier()
        #expect(verifier.ingest(events[56], signingPublicKey: key) == .appended)
        #expect(events[56].seq == 57)
        #expect(verifier.through(origin: "origin-a") == 57)
        #expect(verifier.ingest(events[57], signingPublicKey: key) == .appended)
        #expect(verifier.ingest(events[56], signingPublicKey: key) == .duplicate)
        // Below the baseline nothing can be compared: neither accepted nor reported as a fork.
        #expect(verifier.ingest(events[9], signingPublicKey: key) == .rejected)
        #expect(verifier.forks(origin: "origin-a").isEmpty)
        #expect(verifier.ingest(events[59], signingPublicKey: key) == .heldGap)
        #expect(verifier.ingest(events[58], signingPublicKey: key) == .appended)
        #expect(verifier.through(origin: "origin-a") == 60)
    }

    // MARK: Generic

    /// A minimal conforming event, to show the verifier is not tied to the vault's event.
    struct TinyEvent: AuditChainEvent, Equatable {
        let origin: String
        let chainID: Data
        let seq: UInt64
        let prevHash: Data
        let body: UInt8
        let valid: Bool
        /// The writer's time (item 7): here simply the seq.
        var atMilliseconds: UInt64 { seq }

        /// 32 bytes that differ per seq and body; enough for chaining in a test.
        func eventHash() throws -> Data {
            var hash = Data(repeating: body, count: 16)
            hash.append(Data(repeating: UInt8(truncatingIfNeeded: seq), count: 16))
            return hash
        }
        func verify(signingPublicKey: Data) -> Bool { valid }
    }

    @Test func verifierIsGenericOverItsEvent() throws {
        let chain = Data(repeating: 9, count: 16)
        var verifier = AuditChainVerifier<TinyEvent>()
        let first = TinyEvent(
            origin: "g", chainID: chain, seq: 1, prevHash: AuditChain.genesisPrevHash, body: 1,
            valid: true)
        let second = TinyEvent(
            origin: "g", chainID: chain, seq: 2, prevHash: try first.eventHash(), body: 2,
            valid: true)
        let forged = TinyEvent(
            origin: "g", chainID: chain, seq: 3, prevHash: try second.eventHash(), body: 3,
            valid: false)
        #expect(verifier.ingest(first, signingPublicKey: Data()) == .appended)
        #expect(verifier.ingest(second, signingPublicKey: Data()) == .appended)
        #expect(verifier.ingest(forged, signingPublicKey: Data()) == .rejected)
        #expect(verifier.through(origin: "g") == 2)
    }
}
