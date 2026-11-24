import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

/// The stale runner card after a link drop: on a mesh with mirrors, a catch-up reset answering a
/// re-subscribe could replace a newer card with an older one, so dispatches were ranked on a card
/// the host had already superseded. A catch-up reset must never put back anything older than the
/// highest-sequence card or tombstone the node has seen for a host (live, or a row of any
/// catch-up batch, over any link); the cursor never falls except when the origin is forgotten;
/// a host a reset lacks is removed only by the origin's own complete reset, and stays removed;
/// the durable seed must not overwrite a card received in this process; overlapping
/// publications must end on the newest card; a stopped node writes no card, and `stop()` waits
/// (bounded) for one in flight; and a parked dispatch must be retried when its host's card
/// turns ready.
///
/// `clientCastCursors` (what PeerClient calls before every castSubscribe) plays no part in the
/// rule; the tests that call it only spell out where the subscribes happen in a sequence.
@Suite("Runner presence reset, seed, publication and parked-dispatch regressions")
struct PresenceResetRegressionTests {
    // MARK: - Reset

    @Test("A catch-up reset older than a live card does not replace it")
    func resetSnapshotOlderThanALiveCardNeverRegressesIt() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 5)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 4)], tip: 4),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.dispatchCandidates().map(\.presence) == [good])
        // The cursor keeps the live sequence, never the snapshot's lower tip.
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)

        // The same cast again in a later reset changes nothing.
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(good, host: "peer-b", seq: 5)], tip: 5),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)
        await node.stop()
    }

    @Test("A catch-up reset older than a live tombstone does not bring the host back")
    func resetSnapshotOlderThanALiveTombstoneNeverResurrectsTheHost() async {
        let (node, runtime) = await Self.connectedNode()
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(.live([Self.cast(Self.card("peer-b"), host: "peer-b", seq: 3)]), runtime)
        await Self.emit(.live([Self.cast(nil, host: "peer-b", seq: 5)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 4)], tip: 4),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.dispatchCandidates().isEmpty)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)
        await node.stop()
    }

    /// Origin X, mirror Y, this node subscribed to both. Y's reset carries X's
    /// newer card first; X's own live copy of it is skipped by the cursor; X's overtaken snapshot
    /// must not then replace it or pull the cursor back.
    @Test("A card that came first through a mirror's reset wins the origin's older reset")
    func aLiveCardSkippedByTheCursorStillWinsTheOriginsReset() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-x", ready: true)
        let stale = Self.card("peer-x", ready: false)

        _ = await node.clientCastCursors(generationID: 1)  // to peer-y
        _ = await node.clientCastCursors(generationID: 1)  // to peer-x
        await Self.emit(
            Self.reset(origin: "peer-x", [Self.cast(good, host: "peer-x", seq: 6)], tip: 6),
            runtime, from: "peer-y")
        #expect(await node.runnerPresenceByHost["peer-x"] == good)
        await Self.emit(.live([Self.cast(good, host: "peer-x", seq: 6)]), runtime, from: "peer-x")
        await Self.emit(
            Self.reset(origin: "peer-x", [Self.cast(stale, host: "peer-x", seq: 5)], tip: 5),
            runtime, from: "peer-x")
        #expect(await node.runnerPresenceByHost["peer-x"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-x"] == 6)
        await node.stop()
    }

    @Test("A winning live cast the cursor skipped becomes the held card, not only a skipped row")
    func aWinningLiveCastTheCursorSkippedIsApplied() async {
        let (node, runtime) = await Self.connectedNode()
        let relayed = Self.card("peer-x", active: 4)
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        // Origin peer-b relays two hosts; its newer peer-x cast arrives first, so its peer-b cast
        // (6 <= cursor 7) is skipped by the per-origin cursor and never held.
        await Self.emit(.live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 7)]), runtime)
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 6)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        await Self.emit(
            Self.reset(origin: "peer-b", [
                Self.cast(stale, host: "peer-b", seq: 5),
                Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 7),
            ], tip: 7),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceByHost["peer-x"] == relayed)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 7)
        await node.stop()
    }

    /// On wake every connected peer is re-subscribed in a loop; a live card between the two
    /// subscribes is newer than the first link's answer.
    @Test("Two links at wake: a live card between the two subscribes survives the first link's older reset")
    func twoLinksAtWakeKeepTheLiveCard() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)
        // Both links answered an earlier subscribe.
        await Self.emit(Self.batch(origin: "peer-b", tip: 0), runtime, from: "peer-b")
        await Self.emit(Self.batch(origin: "peer-b", tip: 0), runtime, from: "peer-y")

        _ = await node.clientCastCursors(generationID: 1)  // wake: link 1 (peer-b)
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 6)]), runtime)
        _ = await node.clientCastCursors(generationID: 1)  // wake: link 2 (peer-y)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 5)], tip: 5),
            runtime, from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 6)
        await node.stop()
    }

    /// A link re-subscribed while its first answer was still on the way. The first answer is
    /// older than the live card; the second is empty, as the cursor already covered it.
    @Test("Two overlapping answers on one link both leave a newer live card in place")
    func overlappingAnswersOnOneLinkKeepTheLiveCard() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)
        await Self.emit(Self.batch(origin: "peer-b", tip: 0), runtime)

        _ = await node.clientCastCursors(generationID: 1)  // h1
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 6)]), runtime)
        _ = await node.clientCastCursors(generationID: 1)  // h2, same link
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 5)], tip: 5),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 6)
        await Self.emit(Self.batch(origin: "peer-b", tip: 6), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 6)
        await node.stop()
    }

    @Test("Two older answers in a row on one link both leave the newer live card in place")
    func twoOlderAnswersInARowKeepTheLiveCard() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)
        await Self.emit(Self.batch(origin: "peer-b", tip: 0), runtime)

        _ = await node.clientCastCursors(generationID: 1)  // h1
        _ = await node.clientCastCursors(generationID: 1)  // h2, same link (wake)
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 6)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 4)], tip: 4),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 6)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 5)], tip: 5),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 6)
        await node.stop()
    }

    /// A card counts however long ago it was seen: a link's later answer below it (good@5 ->
    /// stale@4) must not lower it or the cursor. With monotonic sequences that needs a holder
    /// resetting below a sequence it already sent.
    @Test("A reset below a card seen before the link's previous batch still does not lower it")
    func aCardSeenBeforeTheLinksPreviousBatchStillWins() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        _ = await node.clientCastCursors(generationID: 1)  // h1
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 5)]), runtime)
        await Self.emit(Self.batch(origin: "peer-b", tip: 5), runtime)  // the answer to h1
        _ = await node.clientCastCursors(generationID: 1)  // h2
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 4)], tip: 4),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)
        await node.stop()
    }

    /// Two subscribes unanswered on one link, a third cursor hand-out between the two answers.
    /// Neither answer, nor the hand-out between them, may let the older snapshot replace the
    /// newer live card, which a dispatch would otherwise rank on until the host casts again.
    @Test("Two unanswered subscribes on one link with a hand-out between the answers keep the newer live card")
    func aHandOutBetweenTwoAnswersKeepsTheLiveCard() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        _ = await node.clientCastCursors(generationID: 1)  // h1
        _ = await node.clientCastCursors(generationID: 1)  // h2 (both answers: reset [S@3])
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 4)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 3)], tip: 3),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 4)
        _ = await node.clientCastCursors(generationID: 1)  // h3 (answer: empty batch, tip 4)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 3)], tip: 3),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 4)
        await Self.emit(Self.batch(origin: "peer-b", tip: 4), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 4)
        await node.stop()
    }

    /// Origin peer-b holds 1 and 2, mirror peer-y only 1; both answer with a reset, the origin's
    /// first. No live cast is involved: a newer card seen only in a reset still wins.
    @Test("Two resets from two links arriving newer then older leave the newer card")
    func twoResetsNewerThenOlderKeepTheNewerCard() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(good, host: "peer-b", seq: 2)], tip: 2),
            runtime, from: "peer-b")
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 1)], tip: 1),
            runtime, from: "peer-y")
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 2)
        await node.stop()
    }

    @Test("A tombstone that came as a reset row is not undone by a later reset with an older row")
    func aTombstoneSeenInAResetIsNotResurrected() async {
        let (node, runtime) = await Self.connectedNode()
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(.live([Self.cast(Self.card("peer-b"), host: "peer-b", seq: 3)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(nil, host: "peer-b", seq: 5)], tip: 5),
            runtime, from: "peer-y")
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 4)], tip: 4),
            runtime, from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.presenceHighestCastByHost["peer-b"]?.deleted == true)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)
        await node.stop()
    }

    /// The incremental row is skipped by the per-origin cursor (another host of the origin got
    /// there first), so it is never held; it still counts as seen against the next reset.
    @Test("A row of an incremental batch counts as seen, even one the cursor skipped")
    func anIncrementalBatchRowCountsAsSeen() async {
        let (node, runtime) = await Self.connectedNode()
        let relayed = Self.card("peer-x", active: 4)
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(.live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 7)]), runtime)
        await Self.emit(
            Self.batch(origin: "peer-b", tip: 7, [Self.cast(good, host: "peer-b", seq: 6)]),
            runtime, from: "peer-y")
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        await Self.emit(
            Self.reset(origin: "peer-b", [
                Self.cast(stale, host: "peer-b", seq: 5),
                Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 7),
            ], tip: 7),
            runtime, from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 7)
        await node.stop()
    }

    @Test("The cursor never falls, through lower resets and batches, until the origin is forgotten")
    func theCursorFallsOnlyWhenTheOriginIsForgotten() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 7)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 2)], tip: 3),
            runtime)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 7)
        await Self.emit(Self.batch(origin: "peer-b", tip: 1), runtime)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 7)
        await Self.emit(Self.reset(origin: "peer-b", [], tip: 0), runtime)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 7)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)

        await node.forgetRunnerPresenceOrigin("peer-b")
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == nil)
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.presenceHighestCastByHost["peer-b"] == nil)
        await node.stop()
    }

    /// The known limit, which no sequence rule can see: the origin's cast store was re-created
    /// with the same identity, so its sequence restarted low, and nothing told this node to forget
    /// it. The old card's record and the cursor stay above every fresh cast until the origin's
    /// sequence passes them.
    @Test("Re-created store without a forget: the fresh low-sequence casts are skipped and the old card stays")
    func aRecreatedStoreWithoutAForgetKeepsTheOldCard() async {
        let (node, runtime) = await Self.connectedNode()
        let old = Self.card("peer-b", active: 5)
        let fresh = Self.card("peer-b", active: 1)
        let next = Self.card("peer-b", active: 2)

        await Self.emit(.live([Self.cast(old, host: "peer-b", seq: 500)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(fresh, host: "peer-b", seq: 2)], tip: 2),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == old)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 500)
        await Self.emit(.live([Self.cast(next, host: "peer-b", seq: 3)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == old)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 500)
        await node.stop()
    }

    /// What the app's revoke and identity reset reach (`revokeNodePairedDevice`,
    /// `resetIdentityAndPairings`): the origin's card, cursor and records go in one step, so the
    /// fresh low-sequence reset that follows applies.
    @Test("Re-created store with a forget: the origin's records go and a fresh low-sequence reset applies")
    func aRecreatedStoreAfterAForgetTakesTheFreshCard() async {
        let (node, runtime) = await Self.connectedNode()
        let old = Self.card("peer-b", active: 5)
        let fresh = Self.card("peer-b", active: 1)
        let next = Self.card("peer-b", active: 2)

        await Self.emit(.live([Self.cast(old, host: "peer-b", seq: 500)]), runtime)
        #expect(await node.presenceHighestCastByHost["peer-b"]?.castSeq == 500)
        await node.forgetRunnerPresenceOrigin("peer-b")
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == nil)
        #expect(await node.presenceHighestCastByHost["peer-b"] == nil)

        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(fresh, host: "peer-b", seq: 2)], tip: 2),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == fresh)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 2)
        await Self.emit(.live([Self.cast(next, host: "peer-b", seq: 3)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == next)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 3)
        await node.stop()
    }

    @Test("An ordinary reset with no newer cast seen replaces the origin's cards, removes a host it lacks, and moves the cursor to its tip")
    func anOrdinaryResetWithNoLiveCastBehavesAsBefore() async {
        let (node, runtime) = await Self.connectedNode()
        let first = Self.card("peer-b", active: 1)
        let relayed = Self.card("peer-x", active: 4)
        let second = Self.card("peer-b", active: 3)

        await Self.emit(
            Self.reset(origin: "peer-b", [
                Self.cast(first, host: "peer-b", seq: 3),
                Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2),
            ], tip: 3),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == first)
        #expect(await node.runnerPresenceByHost["peer-x"] == relayed)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 3)

        _ = await node.clientCastCursors(generationID: 1)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(second, host: "peer-b", seq: 6)], tip: 6),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == second)
        #expect(await node.runnerPresenceByHost["peer-x"] == nil)
        // The origin's own complete answer (the link is peer-b): the removal is remembered.
        #expect(await node.presenceHighestCastByHost["peer-x"]?.deleted == true)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.castSeq == 6)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 6)
        await node.stop()
    }

    // MARK: - Removal for lack of a row

    /// A mirror can lack a key it simply never received (it missed that live cast), so a
    /// mirror's reset that lacks a host changes nothing for it: card, record and all.
    /// App twin: `aMirrorsResetLackingAKeyLeavesIt`.
    @Test("A mirror's reset that lacks a host leaves its card and record")
    func aMirrorsResetLackingAHostLeavesIt() async {
        let (node, runtime) = await Self.connectedNode()
        let relayed = Self.card("peer-x", active: 4)
        let good = Self.card("peer-b", ready: true)

        await Self.emit(.live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2)]), runtime)
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 3)]), runtime)
        // peer-y missed peer-x's cast and later got peer-b's own at 5.
        let newer = Self.card("peer-b", active: 1)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(newer, host: "peer-b", seq: 5)], tip: 5),
            runtime, from: "peer-y")
        #expect(await node.runnerPresenceByHost["peer-x"] == relayed)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.castSeq == 2)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.deleted == false)
        #expect(await node.runnerPresenceByHost["peer-b"] == newer)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)
        await node.stop()
    }

    /// The origin's own complete reset lacks a host: it is removed, and its record becomes a
    /// tombstone at the tip, so a mirror's older row (reset or live) never brings it back; only a
    /// cast above the tip does. App twin: `theOriginsOwnCompleteResetRemovesAKeyForGood`.
    @Test("The origin's own complete reset removes a host it lacks, and a mirror's older row does not bring it back")
    func theOriginsOwnCompleteResetRemovesAHostForGood() async {
        let (node, runtime) = await Self.connectedNode()
        let relayed = Self.card("peer-x", active: 4)
        let good = Self.card("peer-b", ready: true)
        let back = Self.card("peer-x", active: 7)

        await Self.emit(.live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2)]), runtime)
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 3)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(good, host: "peer-b", seq: 3)], tip: 4),
            runtime, from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-x"] == nil)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.deleted == true)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.castSeq == 4)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)

        // A mirror behind the origin still has peer-x's old row: in its reset, and live.
        await Self.emit(
            Self.reset(origin: "peer-b", [
                Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2),
                Self.cast(good, host: "peer-b", seq: 3),
            ], tip: 3),
            runtime, from: "peer-y")
        await Self.emit(
            .live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2)]), runtime,
            from: "peer-y")
        #expect(await node.runnerPresenceByHost["peer-x"] == nil)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 4)

        // Only a cast above the tip brings it back.
        await Self.emit(.live([Self.cast(back, host: "peer-x", origin: "peer-b", seq: 5)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-x"] == back)
        await node.stop()
    }

    /// The first chunk of a chunked answer carries `reset` and lacks the later chunks' keys by
    /// construction (`complete: false`), so absence counts for nothing even from the origin.
    /// App twin: `aChunkedResetFromTheOriginNeverRemovesOrLowers`.
    @Test("A chunked reset from the origin does not remove a host its first chunk lacks")
    func aChunkedResetFromTheOriginDoesNotRemoveOnAbsence() async {
        let (node, runtime) = await Self.connectedNode()
        let relayed = Self.card("peer-x", active: 4)
        let good = Self.card("peer-b", ready: true)

        await Self.emit(.live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2)]), runtime)
        await Self.emit(
            Self.reset(
                origin: "peer-b", [Self.cast(good, host: "peer-b", seq: 3)], tip: 4,
                complete: false),
            runtime, from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-x"] == relayed)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.deleted == false)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        await node.stop()
    }

    /// No transport delivers an origin's own snapshot under another id (the link's id is the
    /// paired record's, the peer's host id), so "not the origin's link" is a mirror, above. A
    /// caller that does not name the link at all (`ingestRunnerPresence` without `from:`) never
    /// removes on absence either.
    @Test("A reset ingested without its delivering link never removes a host it lacks")
    func aResetWithNoLinkNeverRemovesOnAbsence() async {
        let node = NodeTestRuntime(
            castMigrationPort: NodeTestCastMigrationPort(),
            dispatchDelegate: FakeDispatchDelegate()
        ).makeNode(enabled: [])
        let relayed = Self.card("peer-x", active: 4)

        _ = await node.ingestRunnerPresence(
            .live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2)]))
        _ = await node.ingestRunnerPresence(Self.reset(origin: "peer-b", [], tip: 4))
        #expect(await node.runnerPresenceByHost["peer-x"] == relayed)
        _ = await node.ingestRunnerPresence(Self.reset(origin: "peer-b", [], tip: 4), from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-x"] == nil)
    }

    // MARK: - Forget

    /// Revoke forgets the device's presence first, then awaits the tombstone, the paired list and
    /// the reconcile that closes its link; a live card and an answer from it that land during
    /// those awaits put the card and cursor back, so it forgets again at the end.
    @Test("A batch from a device that lands during its revoke leaves no card, record or cursor")
    func aBatchInFlightDuringARevokeLeavesNothingBehind() async {
        let runtime = NodeTestRuntime(
            suspension: .leaveMeshTombstone,
            durabilityRuntimeFactory: .nodeTestInert,
            castMigrationPort: NodeTestCastMigrationPort(),
            dispatchDelegate: FakeDispatchDelegate())
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await Self.waitUntil("the first client generation committed") {
            await runtime.clientCommitSignal.value() >= 1
        }
        await runtime.store(generation: 1).upsert(nodeTestDevice(id: "peer-b"))
        await Self.emit(.live([Self.cast(Self.card("peer-b"), host: "peer-b", seq: 3)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] != nil)

        let revoke = Task { await node.revokePairedDevice(id: "peer-b") }
        // The revoke is parked in its durable tombstone, after its first forget. Bounded: a
        // revoke that returned false before its tombstone never reaches the gate.
        let gateReached = NodeTestCounterSignal()
        Task {
            await runtime.gate.waitUntilReached()
            await gateReached.record()
        }
        let parked = await Self.waitUntil("the revoke reached its durable tombstone") {
            await gateReached.value() > 0
        }
        guard parked else {
            await runtime.gate.release()
            _ = await revoke.value
            await node.stop()
            return
        }
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        await Self.emit(
            .live([Self.cast(Self.card("peer-b", active: 2), host: "peer-b", seq: 4)]), runtime)
        await Self.emit(Self.batch(origin: "peer-b", tip: 6), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] != nil)
        await runtime.gate.release()
        #expect(await revoke.value)

        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.presenceHighestCastByHost["peer-b"] == nil)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == nil)
        await node.stop()
    }

    @Test("Forgetting an origin on a node with no committed client starts no drain and no sweep")
    func aForgetOnAStoppedNodeStartsNoWork() async {
        let node = NodeTestRuntime(
            castMigrationPort: NodeTestCastMigrationPort(),
            dispatchDelegate: FakeDispatchDelegate()
        ).makeNode(enabled: [])
        _ = await node.ingestRunnerPresence(
            .live([Self.cast(Self.card("peer-b"), host: "peer-b", seq: 1)]))
        #expect(await node.runnerPresenceByHost["peer-b"] != nil)

        #expect(await node.revokePairedDevice(id: "peer-b") == false)
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.dispatchDrainTask == nil)
        #expect(await node.rebalanceSweepTask == nil)
    }

    @Test("Forgetting, or revoking, this machine's own id never drops its own card")
    func aForgetNeverTouchesThisMachinesOwnCard() async {
        let own = Self.card("self-device")
        let runtime = NodeTestRuntime(
            castMigrationPort: NodeTestCastMigrationPort(),
            dispatchDelegate: FakeDispatchDelegate(card: own))
        runtime.ownerDeviceIDProvider.install("self-device")
        let node = runtime.makeNode(enabled: [])
        await node.publishPresenceNow()
        #expect(await node.runnerPresenceByHost["self-device"] == own)

        await node.forgetRunnerPresenceOrigin("self-device")
        #expect(await node.runnerPresenceByHost["self-device"] == own)
        #expect(await node.revokePairedDevice(id: "self-device") == false)
        #expect(await node.runnerPresenceByHost["self-device"] == own)
    }

    // MARK: - Seed

    @Test("The durable seed of a later client generation does not overwrite a card received in this process")
    func theSeedNeverOverwritesACardReceivedInThisProcess() async {
        let seeded = Self.card("peer-b", active: 4)
        let live = Self.card("peer-b", active: 1)
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": seeded])
        let runtime = NodeTestRuntime(castMigrationPort: port, dispatchDelegate: FakeDispatchDelegate())
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await Self.waitUntil("the first client generation committed") {
            await runtime.clientCommitSignal.value() >= 1
        }
        await Self.waitForSeed(node, port: port, reads: 1)
        #expect(await node.runnerPresenceByHost["peer-b"] == seeded)

        await runtime.client(generation: 1).emitCast(
            .live([Self.cast(live, host: "peer-b", seq: 1)]), from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-b"] == live)

        // A new client generation reads the (older) durable copy again.
        await node.restartTransports(TransportSelection(enabled: [.lan], directPathEnabled: true))
        await Self.waitUntil("the second client generation committed") {
            await runtime.clientCommitSignal.value() >= 2
        }
        await Self.waitForSeed(node, port: port, reads: 2)
        #expect(await node.runnerPresenceByHost["peer-b"] == live)
        await node.stop()
    }

    // MARK: - Single-flight publication

    @Test("Two overlapping publications go out in order and leave the record on the newest card")
    func overlappingPublicationsLeaveTheRecordOnTheNewestCard() async {
        let gate = NodeTestSuspensionGate()
        let stale = Self.card("self-device", ready: false)
        let good = Self.card("self-device", ready: true)
        let delegate = GatedCardDelegate(card: stale, gate: gate)
        let port = NodeTestCastMigrationPort()
        let runtime = NodeTestRuntime(castMigrationPort: port, dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [])
        runtime.ownerDeviceIDProvider.install("self-device")

        // X composes the stale card and is held inside the compose.
        let first = Task { await node.publishPresenceNow() }
        await gate.waitUntilReached(1)
        // Y starts after the card turned good.
        await delegate.setCard(good)
        let secondDone = NodeTestCounterSignal()
        let second = Task {
            await node.publishPresenceNow()
            await secondDone.record()
        }
        await Self.waitUntil("the second publication queued for the slot or finished") {
            let queued = await node.presencePublicationWaiters.isEmpty == false
            let finished = await secondDone.value() > 0
            return queued || finished
        }
        await gate.release()
        await first.value
        await second.value

        let published = await port.published()
        let record = await node.lastPublishedRunnerPresence
        #expect(published == [stale, good])
        #expect(record == good)
        #expect(published.last == record)
        #expect(await node.runnerPresenceByHost["self-device"] == good)
    }

    @Test("A publication queued at shutdown, and one cancelled while queued, still finish and free the slot")
    func queuedAndCancelledPublicationsFinishAtShutdown() async {
        let gate = NodeTestSuspensionGate()
        let stale = Self.card("self-device", ready: false)
        let good = Self.card("self-device", ready: true)
        let delegate = GatedCardDelegate(card: stale, gate: gate)
        let port = NodeTestCastMigrationPort()
        let runtime = NodeTestRuntime(castMigrationPort: port, dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [])
        runtime.ownerDeviceIDProvider.install("self-device")

        let first = Task { await node.publishPresenceNow() }
        await gate.waitUntilReached(1)
        await delegate.setCard(good)
        let queued = Task { await node.publishPresenceNow() }
        let cancelled = Task { await node.publishPresenceNow() }
        await Self.waitUntil("both later publications queued for the slot") {
            await node.presencePublicationWaiters.count == 2
        }
        cancelled.cancel()
        await node.stop()
        await gate.release()
        let finished = await Self.waitUntil("all three publications returned after shutdown") {
            await node.presencePublicationHeld == false
        }
        guard finished else { return }
        await first.value
        await queued.value
        await cancelled.value

        #expect(await node.presencePublicationWaiters.isEmpty)
        // The queued one composed afresh after the holder; the cancelled one found that card
        // unchanged and published nothing.
        #expect(await port.published() == [stale, good])
        #expect(await node.lastPublishedRunnerPresence == good)
    }

    // MARK: - No publication after stop()

    /// A stopped node's debounced card could land in the cast store two seconds after `stop()`
    /// returned, above the card of a node started over the same store, so peers ranked the
    /// restarted host on the stopped node's card.
    @Test("After stop() returns, a presence request schedules nothing and writes no card")
    func aStoppedNodeWritesNoPresenceCard() async {
        let (node, runtime, port, clock) = await Self.publishingNode()
        defer { withExtendedLifetime(runtime) {} }
        // The slot is free: stop() does not wait for it (`awaitPresencePublicationInFlight`
        // returns at once, before it creates its bound's timer).
        await node.stop()
        #expect(await node.presencePublicationReleaseWatchers.isEmpty)
        let sleepsBefore = await clock.snapshot().started
        let writesBefore = await port.published().count

        await node.schedulePresencePublication()
        #expect(await node.presencePublishTask == nil)
        await node.publishPresenceNow()
        // Bounded: give anything that was wrongly scheduled the time to reach the debounce or
        // the port, then check that nothing did.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await clock.snapshot().started == sleepsBefore)
        #expect(await port.published().count == writesBefore)
        #expect(await node.presencePublicationDroppedWhileStopped)
    }

    /// A start can also publish through the server-commit follow-up (`runServerCommitFollowUp`,
    /// when the client committed before the fold), which would pass this test without the code
    /// under test. The fold is held until the card is written, so the follow-up cannot have
    /// republished: the one card written is the dropped request's.
    @Test("A node started again publishes the request it dropped while stopped: exactly one card, not the server fold's republish")
    func aNodeStartedAgainPublishesTheDroppedRequest() async {
        let (node, runtime, port, clock) = await Self.publishingNode()
        defer { withExtendedLifetime(runtime) {} }
        await node.stop()
        await node.schedulePresencePublication()
        #expect(await node.presencePublicationDroppedWhileStopped)
        let writesBefore = await port.published().count
        let republishesBefore = await node.serverFoldPresenceRepublishCount

        runtime.holdServerCommitFold()
        // Returns while the fold is parked (a plain `start()` would wait for it).
        await node.startDetachingServerCommitFollowUp()
        #expect(await node.presencePublicationStopped == false)
        #expect(await node.presencePublicationDroppedWhileStopped == false)
        await Self.waitUntil("the restarted node's durable seed landed") {
            await node.presenceSeedTask == nil
        }
        let armed = await Self.waitUntil("start() armed the dropped publication's debounce") {
            let scheduled = await node.presencePublishTask != nil
            let sleeping = await clock.snapshot().outstanding > 0
            return scheduled && sleeping
        }
        if armed {
            await clock.releaseAll()
            let wrote = await Self.waitUntil("the restarted node wrote its card") {
                await port.published().count > writesBefore
            }
            let published = await port.published()
            #expect(wrote)
            #expect(published.count == writesBefore + 1)
            #expect(published.last?.hostName == "self-device")
            #expect(await node.lastPublishedRunnerPresence == published.last)
            // The fold is still parked: no follow-up republished.
            #expect(await node.serverFoldPresenceRepublishCount == republishesBefore)
        }
        await runtime.serverCommitGate.release()
        await node.awaitServerCommitFollowUp()
        await node.stop()
        await clock.releaseAll()
    }

    /// A publication already past its pre-write check (here: the test holds the publication
    /// slot, as a publication inside its port write does) when `stop()` sets the flag.
    /// `stop()` waits for it, so its write has landed when `stop()` returns; a normal release
    /// ends the wait at once and logs nothing.
    @Test("stop() waits for the publication holding the slot before it returns")
    func stopWaitsForThePublicationInFlight() async {
        let (node, runtime, _, clock) = await Self.publishingNode()
        defer { withExtendedLifetime(runtime) {} }
        let log = PresenceStopLog()
        await node.setServerRecoveryPolicy(Self.policy(log))

        await node.beginPresencePublication()
        let stopped = NodeTestCounterSignal()
        let stopping = Task {
            await node.stop()
            await stopped.record()
        }
        let waiting = await Self.waitUntil("stop() set the flag and waits for the slot's holder") {
            await node.presencePublicationReleaseWatchers.count == 1
        }
        #expect(waiting)
        #expect(await node.presencePublicationStopped)
        #expect(await stopped.value() == 0)

        await node.endPresencePublication()
        await stopping.value
        #expect(await node.presencePublicationReleaseWatchers.isEmpty)
        #expect(await node.presencePublicationHeld == false)
        // Firing the (cancelled) bound's timer, should the probe still list it, changes nothing.
        await clock.releaseAll()
        #expect(log.lines(containing: Self.stopWaitLine).isEmpty)
    }

    /// The bound: a publication that never finishes delays `stop()` until the bound's timer fires
    /// (the clock probe stands in for its two seconds) and no longer. `stop()` never took the
    /// slot, so the holder still holds it and frees it normally afterwards; one line is logged.
    @Test("A publication that never finishes delays stop() by the bound only")
    func stopGoesOnAfterTheBound() async {
        let (node, runtime, _, clock) = await Self.publishingNode()
        defer { withExtendedLifetime(runtime) {} }
        let log = PresenceStopLog()
        await node.setServerRecoveryPolicy(Self.policy(log))

        await node.beginPresencePublication()
        let stopped = NodeTestCounterSignal()
        let stopping = Task {
            await node.stop()
            await stopped.record()
        }
        let waiting = await Self.waitUntil("stop() waits for the slot's holder") {
            await node.presencePublicationReleaseWatchers.count == 1
        }
        #expect(waiting)
        #expect(await stopped.value() == 0)

        let returned = await Self.waitUntil("stop() returned once its bound elapsed") {
            await clock.releaseAll()
            return await stopped.value() == 1
        }
        #expect(returned)
        #expect(await node.presencePublicationHeld)
        #expect(await node.presencePublicationReleaseWatchers.isEmpty)
        #expect(log.lines(containing: Self.stopWaitLine).count == 1)

        await node.endPresencePublication()
        await stopping.value
        #expect(await node.presencePublicationHeld == false)
        #expect(log.lines(containing: Self.stopWaitLine).count == 1)
    }

    /// Two `stop()` calls at once (a storage relocation's quiesce racing a Remote Access restart
    /// both stop the node), the second arriving after the first has set the flag and is waiting:
    /// the second finds the node already not running, but it must still wait for the publication
    /// in flight, or the stopped node's card can land after it returned. A second `stop()` that
    /// overtakes the first before the flag is set waits for it at the release point instead
    /// (`NodeStopSerialisationTests`).
    @Test("A second, concurrent stop() also waits for the publication holding the slot")
    func aConcurrentSecondStopAlsoWaitsForThePublicationInFlight() async {
        let (node, runtime, _, clock) = await Self.publishingNode()
        defer { withExtendedLifetime(runtime) {} }
        let log = PresenceStopLog()
        await node.setServerRecoveryPolicy(Self.policy(log))

        await node.beginPresencePublication()
        let stopped = NodeTestCounterSignal()
        let first = Task {
            await node.stop()
            await stopped.record()
        }
        let firstWaiting = await Self.waitUntil("the first stop() set the flag and waits for the slot's holder") {
            await node.presencePublicationReleaseWatchers.count == 1
        }
        #expect(firstWaiting)
        let second = Task {
            await node.stop()
            await stopped.record()
        }
        let secondParked = await Self.waitUntil("the second stop() waits for the slot's holder too, or returned") {
            let watching = await node.presencePublicationReleaseWatchers.count == 2
            let returned = await stopped.value() > 0
            return watching || returned
        }
        #expect(secondParked)
        #expect(await stopped.value() == 0, "a stop() returned while the publication was in flight")
        #expect(await node.presencePublicationReleaseWatchers.count == 2)

        await node.endPresencePublication()
        await first.value
        await second.value
        #expect(await stopped.value() == 2)
        #expect(await node.presencePublicationReleaseWatchers.isEmpty)
        #expect(await node.presencePublicationHeld == false)
        // Firing the (cancelled) bounds' timers, should the probe still list them, changes nothing.
        await clock.releaseAll()
        #expect(log.lines(containing: Self.stopWaitLine).isEmpty)
    }

    // MARK: - Parked dispatches

    @Test("A parked dispatch is placed when its host's card turns ready")
    func parkedDispatchRetriesWhenTheHostCardBecomesReady() async throws {
        let clock = NodeTestClockProbe()
        let store = InMemoryMeshDispatchStore()
        try await store.enqueueMeshDispatch(Self.record())
        let port = NodeTestCastMigrationPort(contexts: [Self.context()])
        let (node, runtime) = await Self.connectedNode(
            port: port, delegate: FakeDispatchDelegate(dispatchStore: store), clock: clock)

        await Self.emit(.live([Self.cast(Self.card("peer-b", ready: false), host: "peer-b", seq: 1)]), runtime)
        await Self.waitUntilNoDrainRuns(node)
        #expect(Self.sentChatIDs(runtime).isEmpty)
        #expect(await store.snapshot().map(\.id) == ["parked"])

        await Self.emit(.live([Self.cast(Self.card("peer-b", ready: true), host: "peer-b", seq: 2)]), runtime)
        let placed = await Self.landPlacement(node, runtime)
        #expect(placed)
        await Self.waitUntilNoDrainRuns(node)
        #expect(await store.snapshot().isEmpty)
        await clock.releaseAll()
        await node.stop()
    }

    @Test("A ready card that arrives while a drain is in flight is retried when that drain ends")
    func parkedDispatchRetriesWhenTheReadyCardArrivesDuringADrain() async throws {
        let clock = NodeTestClockProbe()
        let gate = NodeTestSuspensionGate()
        let store = InMemoryMeshDispatchStore(readGate: gate)
        try await store.enqueueMeshDispatch(Self.record())
        // The drain in flight took its contexts before the record could be placed: it skips it.
        let port = NodeTestCastMigrationPort(contexts: [])
        let (node, runtime) = await Self.connectedNode(
            port: port, delegate: FakeDispatchDelegate(dispatchStore: store), clock: clock)
        await gate.waitUntilReached(1)

        await port.setContexts([Self.context()])
        await Self.emit(.live([Self.cast(Self.card("peer-b", ready: true), host: "peer-b", seq: 1)]), runtime)
        await gate.release()

        let placed = await Self.landPlacement(node, runtime)
        #expect(placed, "the request that arrived during the drain was dropped")
        await Self.waitUntilNoDrainRuns(node)
        #expect(await store.snapshot().isEmpty)
        await clock.releaseAll()
        await node.stop()
    }

    @Test("Drains requested while a drain runs make it run exactly once more")
    func aDrainRequestedDuringADrainRunsExactlyOnceMore() async throws {
        let gate = NodeTestSuspensionGate()
        let store = InMemoryMeshDispatchStore(readGate: gate)
        try await store.enqueueMeshDispatch(Self.record())
        let port = NodeTestCastMigrationPort()
        let node = NodeTestRuntime(
            castMigrationPort: port,
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store)
        ).makeNode(enabled: [])

        await node.requestDispatchDrain()
        await gate.waitUntilReached(1)
        await node.requestDispatchDrain()
        await node.requestDispatchDrain()
        await node.requestDispatchDrain()
        await gate.release()
        await Self.waitUntilNoDrainRuns(node)

        #expect(await port.resolutionBatches().count == 2)
        // The first pass, then the re-run's parked check and its pass.
        #expect(await store.readCount() == 3)
        #expect(await node.dispatchDrainRequestedAgain == false)
    }

    @Test("A requested drain that found a dispatch operation in progress runs when it ends")
    func aDrainBehindAnOperationRunsWhenTheOperationEnds() async throws {
        let gate = NodeTestSuspensionGate()
        let store = InMemoryMeshDispatchStore(readGate: gate)
        try await store.enqueueMeshDispatch(Self.record())
        let port = NodeTestCastMigrationPort(contexts: [Self.context()])
        let node = NodeTestRuntime(
            castMigrationPort: port,
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store)
        ).makeNode(enabled: [])

        // Another operation holds the scheduler (here a direct drain, parked in its store read).
        let holder = Task { await node.drainParkedDispatches(contexts: []) }
        await gate.waitUntilReached(1)
        await node.requestDispatchDrain()
        await Self.waitUntilNoDrainRuns(node)
        #expect(await port.resolutionBatches().count == 1)

        await gate.release()
        _ = await holder.value
        await Self.waitUntilNoDrainRuns(node)
        #expect(await port.resolutionBatches().count == 2)
        #expect(await node.dispatchDrainAwaitsOperation == false)
    }

    @Test("Nothing re-runs when nothing is parked")
    func nothingRunsWhenNothingIsParked() async {
        let gate = NodeTestSuspensionGate()
        let store = InMemoryMeshDispatchStore(readGate: gate)
        let port = NodeTestCastMigrationPort()
        let node = NodeTestRuntime(
            castMigrationPort: port,
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store)
        ).makeNode(enabled: [])

        await node.requestDispatchDrain()
        await gate.waitUntilReached(1)
        await node.requestDispatchDrain()
        await node.requestDispatchDrain()
        await gate.release()
        await Self.waitUntilNoDrainRuns(node)

        // The requested pass ran; the re-run only checked the queue, found it empty, and stopped.
        #expect(await port.resolutionBatches().count == 1)
        #expect(await store.readCount() == 2)
    }

    // MARK: - Helpers

    private static let projectID = ProjectID(rawValue: "project-local")
    private static let targetProjectID = ProjectID(rawValue: "project-peer")
    private static let sentAt = Date(timeIntervalSince1970: 1_704_164_645)

    /// The one wait in this suite: polls `condition` until it holds, bounded by `timeout`, and
    /// records a failure naming what was awaited instead of hanging the suite. Returns whether
    /// the condition held.
    @discardableResult
    private static func waitUntil(
        _ what: String,
        timeout: Duration = .seconds(5),
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if await condition() { return true }
        Issue.record("timed out after \(timeout) waiting until \(what)", sourceLocation: sourceLocation)
        return false
    }

    private static func descriptor(id: ProjectID = projectID) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: id,
            name: "Demo",
            rootCommitSHA: "root-sha",
            normalizedRemote: "example.test/repo",
            defaultBranch: "main")
    }

    /// `ready: false` is a card the scorer passes over (not accepting mesh dispatch).
    private static func card(_ hostID: String, ready: Bool = true, active: Int = 0) -> RunnerPresence {
        RunnerPresence(
            hostName: hostID,
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: ready,
            activeSessionCount: active,
            maxConcurrent: nil,
            backends: [],
            projects: [descriptor(id: targetProjectID)],
            canCreateProjects: true,
            updatedAt: sentAt)
    }

    /// A card, or a tombstone when `presence` is nil.
    private static func cast(
        _ presence: RunnerPresence?, host: String, origin: String? = nil, seq: UInt64
    ) -> WireCast {
        WireCast(
            originHostID: origin ?? host,
            channel: MeshCastChannel.runnerPresence,
            castSeq: seq,
            mode: .state,
            key: host,
            typeID: RunnerPresence.typeID,
            payload: presence?.encodedCastPayload() ?? Data(),
            deleted: presence == nil,
            sentAt: sentAt)
    }

    /// A reset; `complete: false` is the first chunk of a chunked answer.
    private static func reset(
        origin: String, _ casts: [WireCast], tip: UInt64, complete: Bool = true
    ) -> PeerClient.PeerCastEvent {
        .catchUp(CastCatchUp(
            originHostID: origin,
            channel: MeshCastChannel.runnerPresence,
            mode: .state,
            batchIndex: 0,
            casts: casts,
            complete: complete,
            tipSeq: tip,
            reset: true))
    }

    private static func policy(_ log: PresenceStopLog) -> HydrangeaServerRecoveryPolicy {
        var policy = HydrangeaServerRecoveryPolicy()
        policy.log = { _, message in log.append(message) }
        return policy
    }

    private static let stopWaitLine = "presence: stop() went on after"

    /// A non-reset (incremental) batch; with no casts, the empty answer a holder sends when the
    /// subscriber's cursor covers its tip.
    private static func batch(
        origin: String, tip: UInt64, _ casts: [WireCast] = []
    ) -> PeerClient.PeerCastEvent {
        .catchUp(CastCatchUp(
            originHostID: origin,
            channel: MeshCastChannel.runnerPresence,
            mode: .state,
            batchIndex: 0,
            casts: casts,
            complete: true,
            tipSeq: tip,
            reset: false))
    }

    private static func emit(
        _ event: PeerClient.PeerCastEvent, _ runtime: NodeTestRuntime, from link: String = "peer-b"
    ) async {
        await runtime.client(generation: 1).emitCast(event, from: link)
    }

    private static func chat() -> HydrangeaChatDispatch {
        HydrangeaChatDispatch(
            projectID: projectID,
            projectName: "Demo",
            project: descriptor(),
            cloneURL: "https://example.test/repo.git",
            cloneBranch: "main",
            message: "run the suite")
    }

    private static func context() -> HydrangeaQueuedDispatchContext {
        HydrangeaQueuedDispatchContext(recordID: "parked", chat: chat())
    }

    private static func record() -> MeshDispatchRecord {
        MeshDispatchRecord(
            id: "parked",
            projectID: projectID,
            message: "run the suite",
            model: nil,
            effort: nil,
            auto: nil,
            createdAt: sentAt)
    }

    /// A started node whose generation-1 client sees `peer-b` connected. With `clock`, the start
    /// budget sleeps on the probe, so a placed start waits for the test's acknowledgement.
    private static func connectedNode(
        port: NodeTestCastMigrationPort = NodeTestCastMigrationPort(),
        delegate: FakeDispatchDelegate = FakeDispatchDelegate(),
        clock: NodeTestClockProbe? = nil
    ) async -> (HydrangeaNode, NodeTestRuntime) {
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            timeoutClock: clock,
            probedSleepDurations: clock == nil
                ? nil : [.seconds(HydrangeaNode.startBudgetSeconds)],
            castMigrationPort: port,
            dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await waitUntil("the first client generation committed") {
            await runtime.clientCommitSignal.value() >= 1
        }
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-b",
                label: "Peer B",
                connected: true,
                canReceiveSessionTransfer: true,
                canAcknowledgeDispatch: true),
        ])
        await waitUntil("the node saw peer-b connected") {
            await node.diagnostics.clientSnapshot().peerCount == 1
        }
        return (node, runtime)
    }

    /// A started node that publishes `self-device`'s card. Only the 2 s presence timers (the
    /// publication debounce and the seed bound) sleep on `clock`, so a test decides when a
    /// debounced publication fires.
    private static func publishingNode() async -> (
        HydrangeaNode, NodeTestRuntime, NodeTestCastMigrationPort, NodeTestClockProbe
    ) {
        let clock = NodeTestClockProbe()
        let port = NodeTestCastMigrationPort()
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            timeoutClock: clock,
            probedSleepDurations: [.seconds(2)],
            castMigrationPort: port,
            dispatchDelegate: FakeDispatchDelegate(card: card("self-device")))
        runtime.ownerDeviceIDProvider.install("self-device")
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await waitUntil("the first client generation committed") {
            await runtime.clientCommitSignal.value() >= 1
        }
        return (node, runtime, port, clock)
    }

    private static func waitForSeed(
        _ node: HydrangeaNode, port: NodeTestCastMigrationPort, reads: Int
    ) async {
        await waitUntil("durable seed read \(reads) started and landed") {
            let started = await port.snapshotReadCount()
            let pending = await node.presenceSeedTask != nil
            return started >= reads && !pending
        }
    }

    /// Returns once no drain task is running (bounded). A re-run replaces the finished task in
    /// the same actor turn, so this never returns between a drain and its re-run.
    private static func waitUntilNoDrainRuns(_ node: HydrangeaNode) async {
        await waitUntil("no dispatch drain task runs") { await node.dispatchDrainTask == nil }
    }

    private static func sentChatIDs(_ runtime: NodeTestRuntime) -> [String] {
        runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
            if case .chat(let requestID) = command.kind { return requestID }
            return nil
        }
    }

    /// Waits (bounded) until a drain has sent a start to `peer-b` and is awaiting its reply, then
    /// acknowledges it. False when every drain finished without placing anything, or on timeout.
    private static func landPlacement(_ node: HydrangeaNode, _ runtime: NodeTestRuntime) async -> Bool {
        var placed = false
        await waitUntil("a drain sent a start to peer-b, or every drain finished without one") {
            let waiting = await runtime.snapshotWithNodeState().outstandingChatWaiters
            if waiting == 1, let requestID = sentChatIDs(runtime).last {
                await runtime.client(generation: 1).emitChatStarted(
                    WireChatStarted(
                        requestID: requestID,
                        sessionID: SessionID(rawValue: "landed-session")),
                    from: "peer-b")
                placed = true
                return true
            }
            guard await node.dispatchDrainTask == nil else { return false }
            // A start sent by the very last pass may still be registering its waiter.
            let againWaiting = await runtime.snapshotWithNodeState().outstandingChatWaiters
            return againWaiting == 0 && sentChatIDs(runtime).isEmpty
        }
        return placed
    }
}

/// The node's recovery-policy log lines, for the one `stop()` writes when its wait times out.
private final class PresenceStopLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func lines(containing text: String) -> [String] {
        lock.withLock { lines.filter { $0.contains(text) } }
    }
}

/// A dispatch delegate whose FIRST `presenceCard()` reads the card and then parks on `gate`, so
/// a test can hold one publication mid-compose while another starts. Everything else forwards.
private actor GatedCardDelegate: HydrangeaDispatchDelegate {
    nonisolated let dispatchStore: any MeshDispatchPersisting
    private let base: FakeDispatchDelegate
    private let gate: NodeTestSuspensionGate
    private var card: RunnerPresence
    private var cardReads = 0

    init(card: RunnerPresence, gate: NodeTestSuspensionGate) {
        let base = FakeDispatchDelegate()
        self.base = base
        self.dispatchStore = base.dispatchStore
        self.gate = gate
        self.card = card
    }

    func setCard(_ value: RunnerPresence) { card = value }

    func presenceCard() async -> RunnerPresence {
        cardReads += 1
        let composed = card
        if cardReads == 1 { await gate.wait() }
        return composed
    }

    func runDispatchedChat(
        _ request: StartChatRequest, requestID: String, from sourceDeviceID: String
    ) async -> WireChatStarted {
        await base.runDispatchedChat(request, requestID: requestID, from: sourceDeviceID)
    }

    func materializeProject(
        _ request: WireCreateProjectRequest, from sourceDeviceID: String
    ) async throws -> WireProjectCreated {
        try await base.materializeProject(request, from: sourceDeviceID)
    }

    func placementFacts(pin: HydrangeaMaterializationPin?) async -> HydrangeaPlacementFacts {
        await base.placementFacts(pin: pin)
    }

    func recaptureForDispatch(_ chat: HydrangeaChatDispatch) async -> HydrangeaDispatchRecapture {
        await base.recaptureForDispatch(chat)
    }

    func rebalanceCandidates() async -> [HydrangeaRebalanceCandidate] {
        await base.rebalanceCandidates()
    }

    func didRebalanceSession(_ id: SessionID, to hostID: String, ackPending: Bool) async {
        await base.didRebalanceSession(id, to: hostID, ackPending: ackPending)
    }
}
