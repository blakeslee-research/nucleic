import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaMesh

@testable import HydrangeaNode
@testable import NucleicCore

/// The app's copy of a peer's state casts across link drops and resets. The stored rows are the
/// record: for each (origin, state channel, key) the highest cast seen by any route — live, an
/// incremental batch row, or a reset row. A catch-up RESET is merged into them per key
/// (`AppStore.mergePeerStateReset`, `GRDBMetadataStore.mergeStateCastReset`): a row lands only
/// above the stored row for its key, and a stored key the batch lacks is removed (its row marked a
/// tombstone in place) only at or below the batch's tip and only in the origin's own complete
/// answer (delivered by the origin, one chunk). So the stored row, and the cursor the next
/// subscribe sends (the stored tip), never fall, except when the origin is forgotten
/// (`removeCasts`). The node keeps the same rule for
/// runner presence (hydrangea/Tests/HydrangeaNodeTests/PresenceResetRegressionTests.swift); each
/// test below names its node twin.
///
/// Peer runner cards reach `runnerPresenceByHost` only through the node's change events, never
/// through `ingestPeerCasts` (the node folds every event first; its events are that view's one
/// writer for peer cards). These stores have no node, so the presence tests assert the stored
/// rows and tip, and that the view stays untouched; `PeerCastResetThroughTheNodeTests` drives a
/// real node. The typing view has no node counterpart and is checked here. No test waits: every
/// step is awaited directly.
@MainActor
@Suite("Peer cast reset — the highest cast seen by any route is never lowered",
       .serialized, .isolatedContainerSettings)
struct PeerCastResetRegressionTests {
    private static let origin = "peer-b"
    /// A second link (a peer that mirrors `peer-b`'s casts).
    private static let mirror = "peer-y"
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// One store over an in-memory cast table; `cleanup` removes its transcripts directory.
    private struct Fixture {
        let store: AppStore
        let database: GRDBMetadataStore
        let transcripts: URL

        func cleanup() { try? FileManager.default.removeItem(at: transcripts) }
    }

    private func makeFixture() throws -> Fixture {
        let database = try GRDBMetadataStore(path: nil)
        let transcripts = FileManager.default.temporaryDirectory
            .appendingPathComponent("peer-cast-reset-\(UUID().uuidString)", isDirectory: true)
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(now: { [now] in now }),
            transcriptsDir: transcripts, now: { [now] in now }
        ) { _ in ScriptedBackend { _, _ in } }
        store.syncHostID = "self-sentinel"
        return Fixture(store: store, database: database, transcripts: transcripts)
    }

    // MARK: Casts

    private func presenceCast(
        seq: UInt64, ready: Bool = true, active: Int = 0, key: String? = nil,
        origin: String = PeerCastResetRegressionTests.origin
    ) throws -> WireCast {
        try peerCastResetPresenceCast(
            seq: seq, ready: ready, active: active, key: key ?? origin, origin: origin, at: now)
    }

    private func presenceTombstone(seq: UInt64) -> WireCast {
        WireCast(
            originHostID: Self.origin, channel: MeshCastChannel.runnerPresence, castSeq: seq,
            mode: .state, key: Self.origin, typeID: RunnerPresence.typeID, payload: Data(),
            deleted: true, sentAt: now)
    }

    /// A settled draft `peer-b` left in `session` (settled, so no lock and no expiry timer).
    private func typingCast(seq: UInt64, session: String, text: String) throws -> WireCast {
        let state = ComposerTypingState(
            sessionID: SessionID(rawValue: session), deviceID: Self.origin, deviceName: "B",
            text: text, at: now, editing: false)
        let payload = try #require(state.encodedCastPayload())
        return WireCast(
            originHostID: Self.origin, channel: MeshCastChannel.composerTyping, castSeq: seq,
            mode: .state, key: session, typeID: ComposerTypingState.typeID, payload: payload,
            sentAt: now)
    }

    // MARK: Driving the ingest

    /// A hand-out of cursors for a subscribe (on some link: the app is not told which one).
    @discardableResult
    private func handOutCursors(_ fixture: Fixture) async -> [CastCursor] {
        await fixture.store.castSubscribeCursors()
    }

    private func live(
        _ fixture: Fixture, _ casts: [WireCast], from link: String = PeerCastResetRegressionTests.origin
    ) async {
        await fixture.store.ingestPeerCasts(.live(casts), from: link)
    }

    /// A reset; `complete: false` is the first chunk of a chunked answer.
    private func reset(
        _ fixture: Fixture, channel: String, _ casts: [WireCast], tipSeq: UInt64,
        origin: String = PeerCastResetRegressionTests.origin,
        from link: String = PeerCastResetRegressionTests.origin, complete: Bool = true
    ) async {
        let batch = CastCatchUp(
            originHostID: origin, channel: channel, mode: .state, batchIndex: 0,
            casts: casts, complete: complete, tipSeq: tipSeq, reset: true)
        await fixture.store.ingestPeerCasts(.catchUp(batch), from: link)
    }

    /// A later chunk of a chunked typing answer (no `reset`).
    private func typingChunk(
        _ fixture: Fixture, _ casts: [WireCast], tipSeq: UInt64, index: Int, complete: Bool
    ) async {
        let batch = CastCatchUp(
            originHostID: Self.origin, channel: MeshCastChannel.composerTyping, mode: .state,
            batchIndex: index, casts: casts, complete: complete, tipSeq: tipSeq, reset: false)
        await fixture.store.ingestPeerCasts(.catchUp(batch), from: Self.origin)
    }

    /// A non-reset (incremental) presence batch; with no casts, the empty answer a holder sends
    /// when the subscriber's cursor covers its tip.
    private func batch(
        _ fixture: Fixture, tipSeq: UInt64, _ casts: [WireCast] = [],
        from link: String = PeerCastResetRegressionTests.origin
    ) async {
        let batch = CastCatchUp(
            originHostID: Self.origin, channel: MeshCastChannel.runnerPresence, mode: .state,
            batchIndex: 0, casts: casts, complete: true, tipSeq: tipSeq, reset: false)
        await fixture.store.ingestPeerCasts(.catchUp(batch), from: link)
    }

    // MARK: Reading back

    /// What the app stores for `origin` on `channel`: (castSeq, key, deleted) in seq order.
    private func storedRows(
        _ fixture: Fixture, channel: String = MeshCastChannel.runnerPresence,
        origin: String = PeerCastResetRegressionTests.origin
    ) async throws -> [StoredRow] {
        try await fixture.database.castStateSnapshot(origin: origin, channel: channel)
            .map { StoredRow(seq: $0.castSeq, key: $0.key, deleted: $0.deleted) }
    }

    private struct StoredRow: Equatable {
        let seq: UInt64
        let key: String?
        let deleted: Bool
    }

    /// The stored cursor the next subscribe would carry for `origin` on `channel`.
    private func storedTip(
        _ fixture: Fixture, channel: String = MeshCastChannel.runnerPresence,
        origin: String = PeerCastResetRegressionTests.origin
    ) async -> UInt64? {
        await fixture.store.castTips()
            .first { $0.originHostID == origin && $0.channel == channel }?.tipSeq
    }

    /// The stored card for `key` from `origin`, decoded (nil for a tombstone or no row).
    private func storedCard(
        _ fixture: Fixture, key: String = PeerCastResetRegressionTests.origin,
        origin: String = PeerCastResetRegressionTests.origin
    ) async throws -> RunnerPresence? {
        try await fixture.database
            .castStateSnapshot(origin: origin, channel: MeshCastChannel.runnerPresence)
            .first { $0.key == key && !$0.deleted }
            .flatMap { RunnerPresence.decode($0) }
    }

    private func row(_ seq: UInt64, _ key: String = PeerCastResetRegressionTests.origin,
                     deleted: Bool = false) -> StoredRow {
        StoredRow(seq: seq, key: key, deleted: deleted)
    }

    // MARK: A newer cast seen first

    /// The defect: a good card that came live at 5 is not replaced by the holder's older snapshot
    /// (4, tip 4), and the stored tip stays 5. A reset that replaced wholesale left row 4, not
    /// ready, so dispatch passed over a host that was ready.
    /// Node twin: `resetSnapshotOlderThanALiveCardNeverRegressesIt`.
    @Test func aLiveCardNewerThanTheResetSnapshotSurvivesIt() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence

        await live(fixture, [try presenceCast(seq: 5, ready: true)])
        await reset(fixture, channel: presence, [try presenceCast(seq: 4, ready: false)], tipSeq: 4)

        #expect(try await storedRows(fixture) == [row(5)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 5)

        // The same card again (a reset at the stored row's own seq) changes nothing.
        await reset(fixture, channel: presence, [try presenceCast(seq: 5, ready: true)], tipSeq: 5)
        #expect(try await storedRows(fixture) == [row(5)])
        #expect(await storedTip(fixture) == 5)
        #expect(fixture.store.runnerPresenceByHost[Self.origin] == nil)
    }

    /// A removal that came live at 5 is not undone by an older card at 4.
    /// Node twin: `resetSnapshotOlderThanALiveTombstoneNeverResurrectsTheHost`.
    @Test func aLiveRemovalNewerThanTheResetSnapshotSurvivesIt() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await live(fixture, [presenceTombstone(seq: 5)])
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 4, ready: false)], tipSeq: 4)

        #expect(try await storedRows(fixture) == [row(5, deleted: true)])
        #expect(fixture.store.runnerPresenceByHost[Self.origin] == nil)
        #expect(await storedTip(fixture) == 5)
    }

    /// Origin peer-x, mirror peer-y. Peer-y's reset carries peer-x's
    /// newer card first; peer-x's own live copy of it is then already stored (nothing fresh);
    /// peer-x's overtaken snapshot must not replace it or pull the stored tip back.
    /// Node twin: `aLiveCardSkippedByTheCursorStillWinsTheOriginsReset`.
    @Test func aLiveCardTheStoreAlreadyHeldStillWinsTheOriginsReset() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence
        let peerX = "peer-x"

        await reset(
            fixture, channel: presence, [try presenceCast(seq: 6, ready: true, origin: peerX)],
            tipSeq: 6, origin: peerX, from: Self.mirror)
        await live(fixture, [try presenceCast(seq: 6, ready: true, origin: peerX)], from: peerX)
        await reset(
            fixture, channel: presence, [try presenceCast(seq: 5, ready: false, origin: peerX)],
            tipSeq: 5, origin: peerX, from: peerX)

        #expect(try await storedRows(fixture, origin: peerX) == [row(6, peerX)])
        #expect(try await storedCard(fixture, key: peerX, origin: peerX)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture, origin: peerX) == 6)
    }

    /// Wake: `PeerClient.refreshAfterWake` re-subscribes every connected peer; a card that came
    /// live between the two subscribes survives the first link's older reset.
    /// Node twin: `twoLinksAtWakeKeepTheLiveCard`.
    @Test func twoLinksAtWakeKeepTheLiveCard() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        await batch(fixture, tipSeq: 0, from: Self.origin)
        await batch(fixture, tipSeq: 0, from: Self.mirror)

        await handOutCursors(fixture)  // wake: peer 1 (peer-b)
        await live(fixture, [try presenceCast(seq: 6, ready: true)])
        await handOutCursors(fixture)  // wake: peer 2 (peer-y)
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 5, ready: false)], tipSeq: 5, from: Self.origin)

        #expect(try await storedRows(fixture) == [row(6)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 6)
    }

    /// A link re-subscribed while its first answer was still on the way: the first answer is
    /// older than the live card, the second is empty. The card stays through both.
    /// Node twin: `overlappingAnswersOnOneLinkKeepTheLiveCard`.
    @Test func overlappingAnswersOnOneLinkKeepTheLiveCard() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        await batch(fixture, tipSeq: 0)

        await live(fixture, [try presenceCast(seq: 6, ready: true)])
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 5, ready: false)], tipSeq: 5)
        #expect(await storedTip(fixture) == 6)
        await batch(fixture, tipSeq: 6)

        #expect(try await storedRows(fixture) == [row(6)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 6)
    }

    /// Two answers on one link, both older than the live card.
    /// Node twin: `twoOlderAnswersInARowKeepTheLiveCard`.
    @Test func twoOlderAnswersInARowKeepTheLiveCard() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence

        await live(fixture, [try presenceCast(seq: 6, ready: true)])
        await reset(fixture, channel: presence, [try presenceCast(seq: 4, ready: false)], tipSeq: 4)
        await reset(fixture, channel: presence, [try presenceCast(seq: 5, ready: false)], tipSeq: 5)

        #expect(try await storedRows(fixture) == [row(6)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 6)
    }

    /// A card seen before the link's previous batch still counts, however long ago it came, so
    /// a lower reset from that link does not lower it.
    /// Node twin: `aCardSeenBeforeTheLinksPreviousBatchStillWins`.
    @Test func aCardSeenBeforeTheLinksPreviousBatchStillWins() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await live(fixture, [try presenceCast(seq: 5, ready: true)])
        await batch(fixture, tipSeq: 5, from: Self.mirror)
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 4, ready: false)], tipSeq: 4, from: Self.mirror)

        #expect(try await storedRows(fixture) == [row(5)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 5)
    }

    /// Two subscribes on one link both unanswered, a third cursor hand-out between the two
    /// answers. Neither answer, nor the hand-out between them, may let the older snapshot replace
    /// the newer live card, which a dispatch would otherwise rank on until the host casts again.
    /// Node twin: `aHandOutBetweenTwoAnswersKeepsTheLiveCard`.
    @Test func aHandOutBetweenTwoAnswersKeepsTheLiveCard() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence

        await handOutCursors(fixture)  // h1
        await handOutCursors(fixture)  // h2 (both answers: reset [S@3], tip 3)
        await live(fixture, [try presenceCast(seq: 4, ready: true)])
        await reset(fixture, channel: presence, [try presenceCast(seq: 3, ready: false)], tipSeq: 3)
        #expect(try await storedRows(fixture) == [row(4)])
        let cursors = await handOutCursors(fixture)  // h3 (answer: empty batch, tip 4)
        #expect(cursors.contains(
            CastCursor(originHostID: Self.origin, channel: presence, afterSeq: 4)))
        await reset(fixture, channel: presence, [try presenceCast(seq: 3, ready: false)], tipSeq: 3)
        await batch(fixture, tipSeq: 4)

        #expect(try await storedRows(fixture) == [row(4)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 4)
    }

    /// The origin holds 1 and 2, a mirror only 1; both answer with a reset, the origin's first.
    /// No live cast is involved: a newer card seen only in a reset still wins.
    /// Node twin: `twoResetsNewerThenOlderKeepTheNewerCard`.
    @Test func twoResetsNewerThenOlderKeepTheNewerCard() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence

        await reset(
            fixture, channel: presence, [try presenceCast(seq: 2, ready: true)], tipSeq: 2,
            from: Self.origin)
        await reset(
            fixture, channel: presence, [try presenceCast(seq: 1, ready: false)], tipSeq: 1,
            from: Self.mirror)

        #expect(try await storedRows(fixture) == [row(2)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 2)
    }

    /// A tombstone that came as a reset row stays: neither an older reset row nor a mirror's late
    /// live copy of an older card brings the host back.
    /// Node twin: `aTombstoneSeenInAResetIsNotResurrected`.
    @Test func aTombstoneSeenInAResetIsNotResurrected() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence

        await live(fixture, [try presenceCast(seq: 3)])
        await reset(fixture, channel: presence, [presenceTombstone(seq: 5)], tipSeq: 5, from: Self.mirror)
        #expect(try await storedRows(fixture) == [row(5, deleted: true)])
        await reset(
            fixture, channel: presence, [try presenceCast(seq: 4, ready: false)], tipSeq: 4,
            from: Self.origin)
        await live(fixture, [try presenceCast(seq: 4, ready: false)], from: Self.mirror)

        #expect(try await storedRows(fixture) == [row(5, deleted: true)])
        #expect(await storedTip(fixture) == 5)
    }

    /// A row of an incremental batch counts as seen against the next reset. Origin peer-b relays
    /// a second host's card (peer-x) at 7; a mirror's incremental batch brings peer-b's own card
    /// at 6; peer-b's reset carries its older snapshot (5) and the relayed card.
    /// Node twin: `anIncrementalBatchRowCountsAsSeen`.
    @Test func anIncrementalBatchRowCountsAsSeen() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let relayed = "peer-x"

        await live(fixture, [try presenceCast(seq: 7, active: 4, key: relayed)])
        await batch(fixture, tipSeq: 7, [try presenceCast(seq: 6, ready: true)], from: Self.mirror)
        await reset(fixture, channel: MeshCastChannel.runnerPresence, [
            try presenceCast(seq: 5, ready: false),
            try presenceCast(seq: 7, active: 4, key: relayed),
        ], tipSeq: 7, from: Self.origin)

        #expect(try await storedRows(fixture) == [row(6), row(7, relayed)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 7)
    }

    /// The stored tip (the next subscribe's cursor) never falls through lower resets and batches;
    /// it goes only when the origin is forgotten (`removeCasts`, what revoke, leaving the mesh and
    /// an identity reset call).
    /// Node twin: `theCursorFallsOnlyWhenTheOriginIsForgotten`.
    @Test func theCursorFallsOnlyWhenTheOriginIsForgotten() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence

        await live(fixture, [try presenceCast(seq: 7, ready: true)])
        await reset(fixture, channel: presence, [try presenceCast(seq: 2, ready: false)], tipSeq: 3)
        #expect(await storedTip(fixture) == 7)
        await batch(fixture, tipSeq: 1)
        #expect(await storedTip(fixture) == 7)
        await reset(fixture, channel: presence, [], tipSeq: 0)
        #expect(await storedTip(fixture) == 7)
        #expect(try await storedRows(fixture) == [row(7)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)

        try await fixture.database.removeCasts(origin: Self.origin)
        #expect(await storedTip(fixture) == nil)
        #expect(try await storedRows(fixture).isEmpty)
    }

    /// The known limit, as on the node: the origin's cast store was re-created with the same
    /// identity, so its sequence restarted low, and nothing here forgot it. The old row and the
    /// stored tip stay above every fresh cast until the origin's sequence passes them.
    /// Node twin: `aRecreatedStoreWithoutAForgetKeepsTheOldCard`.
    @Test func aRecreatedStoreWithoutAForgetKeepsTheOldCard() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await live(fixture, [try presenceCast(seq: 500, active: 5)])
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 2, active: 1)], tipSeq: 2)
        #expect(try await storedRows(fixture) == [row(500)])
        #expect(try await storedCard(fixture)?.activeSessionCount == 5)
        #expect(await storedTip(fixture) == 500)

        await live(fixture, [try presenceCast(seq: 3, active: 2)])
        #expect(try await storedRows(fixture) == [row(500)])
        #expect(try await storedCard(fixture)?.activeSessionCount == 5)
        #expect(await storedTip(fixture) == 500)
    }

    /// After a forget (`removeCasts`) the record goes with the rows: the next subscribe carries
    /// no cursor for the origin, the fresh low-sequence reset applies, and the next live card lands.
    /// Node twin: `aRecreatedStoreAfterAForgetTakesTheFreshCard`.
    @Test func aRecreatedStoreAfterAForgetTakesTheFreshCard() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence

        await live(fixture, [try presenceCast(seq: 500, active: 5)])
        try await fixture.database.removeCasts(origin: Self.origin)
        let cursors = await handOutCursors(fixture)
        #expect(!cursors.contains { $0.originHostID == Self.origin })

        await reset(fixture, channel: presence, [try presenceCast(seq: 2, active: 1)], tipSeq: 2)
        #expect(try await storedRows(fixture) == [row(2)])
        #expect(try await storedCard(fixture)?.activeSessionCount == 1)
        #expect(await storedTip(fixture) == 2)

        await live(fixture, [try presenceCast(seq: 3, active: 2)])
        #expect(try await storedRows(fixture) == [row(3)])
        #expect(try await storedCard(fixture)?.activeSessionCount == 2)
        #expect(await storedTip(fixture) == 3)
    }

    /// A mirror's late, lower live cast, the store's half: a reset delivered the newer card (2);
    /// a mirror then forwards the older one (1, which `ingestCasts` returns as fresh although its
    /// compaction deletes it at once) and the newer one again. The stored row stays 2.
    /// `PeerCastResetThroughTheNodeTests` checks the presence view on the same sequence.
    @Test func aMirrorsLateLowerLiveCastKeepsTheHigherRow() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 2, ready: true)], tipSeq: 2)
        await live(fixture, [try presenceCast(seq: 1, ready: false)], from: Self.mirror)
        await live(fixture, [try presenceCast(seq: 2, ready: true)], from: Self.mirror)

        #expect(try await storedRows(fixture) == [row(2)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
        #expect(await storedTip(fixture) == 2)
    }

    /// An ordinary reset from the origin itself, with nothing newer seen: the batch's row
    /// replaces the older one, a stored key the batch lacks (at or below its tip) is removed (its
    /// row marked a tombstone in place), and the stored tip is the batch's.
    /// Node twin: `anOrdinaryResetWithNoLiveCastBehavesAsBefore`.
    @Test func anOrdinaryResetWithNoNewerRowReplacesAsBefore() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await live(fixture, [
            try presenceCast(seq: 1, ready: true),
            try presenceCast(seq: 2, ready: true, key: "peer-b-other"),
        ])
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 3, ready: false)], tipSeq: 3)

        #expect(try await storedRows(fixture) == [row(2, "peer-b-other", deleted: true), row(3)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == false)
        #expect(try await storedCard(fixture, key: "peer-b-other") == nil)
        #expect(await storedTip(fixture) == 3)
    }

    /// Peer runner cards are the node's to fold: the cast path stores them but never writes
    /// `runnerPresenceByHost`, live, incremental or reset (the view's one writer for peer cards is
    /// the node's change events, `foldHydrangeaRunnerPresence`).
    @Test func peerCastsNeverWriteThePresenceView() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await live(fixture, [try presenceCast(seq: 1, ready: true)])
        #expect(fixture.store.runnerPresenceByHost[Self.origin] == nil)
        await batch(fixture, tipSeq: 2, [try presenceCast(seq: 2, ready: true)])
        #expect(fixture.store.runnerPresenceByHost[Self.origin] == nil)
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 3, ready: true)], tipSeq: 3)
        #expect(fixture.store.runnerPresenceByHost[Self.origin] == nil)
        #expect(try await storedRows(fixture) == [row(3)])
    }

    // MARK: Removal for lack of a row

    /// A mirror can lack a key it simply never received, so a mirror's reset that lacks a stored
    /// key leaves its row as it is. Node twin: `aMirrorsResetLackingAHostLeavesIt`.
    @Test func aMirrorsResetLackingAKeyLeavesIt() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let relayed = "peer-x"

        await live(fixture, [
            try presenceCast(seq: 2, active: 4, key: relayed),
            try presenceCast(seq: 3, ready: true),
        ])
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 5, active: 1)], tipSeq: 5, from: Self.mirror)

        #expect(try await storedRows(fixture) == [row(2, relayed), row(5)])
        #expect(try await storedCard(fixture, key: relayed)?.activeSessionCount == 4)
        #expect(await storedTip(fixture) == 5)
    }

    /// The origin's own complete reset lacks a stored key: its row becomes a tombstone in place,
    /// and a mirror behind the origin (its reset, then its live copy, of the same old row)
    /// does not bring it back. Node twin: `theOriginsOwnCompleteResetRemovesAHostForGood`.
    @Test func theOriginsOwnCompleteResetRemovesAKeyForGood() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let presence = MeshCastChannel.runnerPresence
        let relayed = "peer-x"

        await live(fixture, [
            try presenceCast(seq: 2, active: 4, key: relayed),
            try presenceCast(seq: 3, ready: true),
        ])
        await reset(fixture, channel: presence, [try presenceCast(seq: 3, ready: true)], tipSeq: 4)
        #expect(try await storedRows(fixture) == [row(2, relayed, deleted: true), row(3)])

        await reset(fixture, channel: presence, [
            try presenceCast(seq: 2, active: 4, key: relayed),
            try presenceCast(seq: 3, ready: true),
        ], tipSeq: 3, from: Self.mirror)
        await live(fixture, [try presenceCast(seq: 2, active: 4, key: relayed)], from: Self.mirror)
        #expect(try await storedRows(fixture) == [row(2, relayed, deleted: true), row(3)])
        #expect(try await storedCard(fixture, key: relayed) == nil)
        #expect(fixture.store.runnerPresenceByHost[relayed] == nil)
    }

    /// The documented limit of the store's tombstone: it sits at the removed row's own sequence
    /// (2), not at the reset's tip (5), because the tip's primary key belongs to the origin's own
    /// row. A mirror's row for the key above 2 and at or below the tip (the origin cast it again
    /// at 4, then lost it) is stored again; the node keeps the host removed (its record is a
    /// tombstone at the tip), and the presence view follows the node.
    @Test func aMirrorsRowBetweenTheTombstoneAndTheTipComesBackInTheStore() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let relayed = "peer-x"

        await live(fixture, [try presenceCast(seq: 2, active: 4, key: relayed)])
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 5, ready: true)], tipSeq: 5)
        #expect(try await storedRows(fixture) == [row(2, relayed, deleted: true), row(5)])

        await live(fixture, [try presenceCast(seq: 4, active: 6, key: relayed)], from: Self.mirror)
        #expect(try await storedRows(fixture) == [row(4, relayed), row(5)])
        #expect(try await storedCard(fixture, key: relayed)?.activeSessionCount == 6)
    }

    /// A re-created origin store reuses a sequence: the origin's complete snapshot has another
    /// key's row at the removed row's sequence. The stored row is then deleted, not marked, so the
    /// origin's row can take the primary key (a tombstone there would refuse it).
    @Test func aRemovedRowGivesWayToTheOriginsRowAtTheSameSequence() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await live(fixture, [try presenceCast(seq: 3, active: 4, key: "peer-x")])
        await reset(
            fixture, channel: MeshCastChannel.runnerPresence,
            [try presenceCast(seq: 3, ready: true)], tipSeq: 3)

        #expect(try await storedRows(fixture) == [row(3)])
        #expect(try await storedCard(fixture)?.canMaterializeProjects == true)
    }

    // MARK: The typing channel

    /// `composer.typing` follows the same rule: a draft that came live at 5 outlives the
    /// snapshot's older draft (4) for its session, while the snapshot's other session is applied,
    /// in the stored rows and in the typing view.
    @Test func aLiveDraftNewerThanTheResetSnapshotSurvivesIt() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let typing = MeshCastChannel.composerTyping

        await live(fixture, [try typingCast(seq: 5, session: "s-a", text: "new")])
        await reset(fixture, channel: typing, [
            try typingCast(seq: 3, session: "s-b", text: "other"),
            try typingCast(seq: 4, session: "s-a", text: "old"),
        ], tipSeq: 4)

        #expect(try await storedRows(fixture, channel: typing) == [row(3, "s-b"), row(5, "s-a")])
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-a")]?.text == "new")
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-b")]?.text == "other")
        #expect(await storedTip(fixture, channel: typing) == 5)
    }

    /// In the origin's own complete reset, a stored draft the batch has no row for is kept only
    /// past the batch's tip: 5 > tip 4 stays, 3 ≤ tip 4 is removed (a tombstone in place, which
    /// also clears it from the typing view).
    @Test func aStoredDraftWithNoBatchRowIsKeptOnlyPastTheTip() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let typing = MeshCastChannel.composerTyping

        await live(fixture, [
            try typingCast(seq: 3, session: "s-c", text: "dropped"),
            try typingCast(seq: 5, session: "s-a", text: "kept"),
        ])
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-c")]?.text == "dropped")
        await reset(
            fixture, channel: typing, [try typingCast(seq: 4, session: "s-b", text: "snapshot")],
            tipSeq: 4)

        #expect(try await storedRows(fixture, channel: typing)
            == [row(3, "s-c", deleted: true), row(4, "s-b"), row(5, "s-a")])
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-a")]?.text == "kept")
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-c")] == nil)
        #expect(await storedTip(fixture, channel: typing) == 5)
    }

    /// No cap: the record is the stored rows, so every draft above the tip outlives a reset,
    /// however many sessions the origin has drafts in.
    @Test func everyLiveDraftAboveTheTipSurvivesAReset() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let typing = MeshCastChannel.composerTyping

        for seq in UInt64(1)...17 {
            await live(fixture, [try typingCast(seq: seq, session: "d-\(seq)", text: "draft")])
        }
        await reset(fixture, channel: typing, [], tipSeq: 0)

        #expect(try await storedRows(fixture, channel: typing).map(\.seq) == Array(UInt64(1)...17))
        #expect(await storedTip(fixture, channel: typing) == 17)
    }

    /// The same for typing: a mirror's late, lower copy of a draft is fresh to `ingestCasts` but is
    /// compacted away at once, and must not move the typing view back.
    @Test func aLateLowerLiveDraftDoesNotMoveTheTypingView() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let typing = MeshCastChannel.composerTyping

        await live(fixture, [try typingCast(seq: 5, session: "s-a", text: "new")])
        await live(fixture, [try typingCast(seq: 4, session: "s-a", text: "old")], from: Self.mirror)

        #expect(try await storedRows(fixture, channel: typing) == [row(5, "s-a")])
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-a")]?.text == "new")
    }

    /// A draft the origin's own complete reset lacks is removed: its row becomes a tombstone and
    /// the typing view drops it; a mirror's late copy of an older draft (fresh to `ingestCasts`,
    /// compacted away at once) does not bring it back, in the store or in the view.
    @Test func aRemovedDraftStaysRemovedAgainstAMirrorsOlderDraft() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let typing = MeshCastChannel.composerTyping
        let session = SessionID(rawValue: "s-a")

        await live(fixture, [try typingCast(seq: 2, session: "s-a", text: "draft")])
        #expect(fixture.store.composerTypingBySession[session]?.text == "draft")
        await reset(
            fixture, channel: typing, [try typingCast(seq: 3, session: "s-b", text: "other")],
            tipSeq: 3)
        #expect(try await storedRows(fixture, channel: typing)
            == [row(2, "s-a", deleted: true), row(3, "s-b")])
        #expect(fixture.store.composerTypingBySession[session] == nil)

        await live(fixture, [try typingCast(seq: 1, session: "s-a", text: "older")], from: Self.mirror)
        await live(fixture, [try typingCast(seq: 2, session: "s-a", text: "draft")], from: Self.mirror)
        #expect(try await storedRows(fixture, channel: typing)
            == [row(2, "s-a", deleted: true), row(3, "s-b")])
        #expect(fixture.store.composerTypingBySession[session] == nil)
    }

    /// A chunked answer from the origin: the first chunk carries `reset` with `complete: false`
    /// and lacks the later chunks' keys by construction, so it removes nothing; a later chunk's
    /// lower row (the holder behind on that key) is compacted away and does not move the view.
    /// Node twin: `aChunkedResetFromTheOriginDoesNotRemoveOnAbsence`.
    @Test func aChunkedResetFromTheOriginNeverRemovesOrLowers() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let typing = MeshCastChannel.composerTyping

        await live(fixture, [
            try typingCast(seq: 3, session: "s-c", text: "kept"),
            try typingCast(seq: 5, session: "s-a", text: "new"),
        ])
        await reset(
            fixture, channel: typing, [try typingCast(seq: 4, session: "s-b", text: "first")],
            tipSeq: 6, complete: false)
        #expect(try await storedRows(fixture, channel: typing)
            == [row(3, "s-c"), row(4, "s-b"), row(5, "s-a")])
        await typingChunk(
            fixture, [try typingCast(seq: 2, session: "s-a", text: "old")], tipSeq: 6, index: 1,
            complete: true)

        #expect(try await storedRows(fixture, channel: typing)
            == [row(3, "s-c"), row(4, "s-b"), row(5, "s-a")])
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-a")]?.text == "new")
        #expect(fixture.store.composerTypingBySession[SessionID(rawValue: "s-c")]?.text == "kept")
    }

    /// The keyed read behind the typing filter: each asked key's newest stored sequence, a lower
    /// row that compaction removed not among them, a key with no row absent.
    @Test func theKeyedReadReturnsEachKeysNewestStoredSequence() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let typing = MeshCastChannel.composerTyping

        await live(fixture, [
            try typingCast(seq: 5, session: "s-a", text: "new"),
            try typingCast(seq: 3, session: "s-b", text: "other"),
        ])
        await live(fixture, [try typingCast(seq: 4, session: "s-a", text: "old")], from: Self.mirror)

        let newest = try await fixture.database.newestStateCastSeqs(
            origin: Self.origin, channel: typing, keys: ["s-a", "s-b", "s-none"])
        #expect(newest == ["s-a": 5, "s-b": 3])
        let none = try await fixture.database.newestStateCastSeqs(
            origin: Self.origin, channel: typing, keys: [])
        #expect(none.isEmpty)
    }
}

/// The presence view through a real node: the node folds each event first, as
/// `clientIngestCast` does, then hands it to `ingestPeerCasts`; the app's
/// `runnerPresenceByHost` moves only by the node's change events.
@MainActor
@Suite("Peer cast reset — the presence view follows the node",
       .serialized, .isolatedContainerSettings, .serializedHydrangeaNodeOverride)
struct PeerCastResetThroughTheNodeTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// A mirror's late, lower live cast, end to end: the mirror's reset delivers the higher card
    /// (2); the mirror then forwards the older card (1) and the higher one again. The node, the
    /// presence view and the stored row all keep the higher card. Node twin (the node's half):
    /// `aLiveCardSkippedByTheCursorStillWinsTheOriginsReset`.
    @Test func aMirrorsLateLowerLiveCastLeavesTheViewOnTheHigherCard() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        let origin = "peer-b"
        let mirror = "peer-y"
        func deliver(_ event: PeerClient.PeerCastEvent, from link: String) async {
            _ = await node.ingestRunnerPresence(event, from: link)
            await store.ingestPeerCasts(event, from: link)
        }
        func card(_ seq: UInt64, ready: Bool, host: String = "peer-b") throws -> WireCast {
            try peerCastResetPresenceCast(
                seq: seq, ready: ready, active: 0, key: host, origin: host, at: now)
        }

        await deliver(.catchUp(CastCatchUp(
            originHostID: origin, channel: MeshCastChannel.runnerPresence, mode: .state,
            batchIndex: 0, casts: [try card(2, ready: true)], complete: true, tipSeq: 2,
            reset: true)), from: mirror)
        await hydrangeaWaitOrFail(
            outstanding: { "the node's event for the reset's card never reached the view" },
            until: { await MainActor.run { store.runnerPresenceByHost[origin] != nil } })
        #expect(store.runnerPresenceByHost[origin]?.canMaterializeProjects == true)

        await deliver(.live([try card(1, ready: false)]), from: mirror)
        await deliver(.live([try card(2, ready: true)]), from: mirror)
        // Barrier: another host's card goes through the same event stream after anything the
        // two casts above could have emitted.
        await deliver(.live([try card(1, ready: true, host: "peer-z")]), from: "peer-z")
        await hydrangeaWaitOrFail(
            outstanding: { "the barrier card never reached the view" },
            until: { await MainActor.run { store.runnerPresenceByHost["peer-z"] != nil } })

        #expect(store.runnerPresenceByHost[origin]?.canMaterializeProjects == true)
        #expect(await node.runnerPresenceByHost[origin]?.canMaterializeProjects == true)
        let stored = try await fixture.database.castStateSnapshot(
            origin: origin, channel: MeshCastChannel.runnerPresence)
        #expect(stored.map(\.castSeq) == [2])
        #expect(stored.first.flatMap { RunnerPresence.decode($0) }?.canMaterializeProjects == true)
    }
}

/// `origin`'s runner card for `key`; `ready` is the bit the stale-card defect flipped, `active`
/// tells two cards of one host apart.
private func peerCastResetPresenceCast(
    seq: UInt64, ready: Bool, active: Int, key: String, origin: String, at now: Date
) throws -> WireCast {
    let card = RunnerPresence(
        hostName: "B", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
        activeSessionCount: active, maxConcurrent: 4, backends: [], projects: [],
        canCreateProjects: true, updatedAt: now, canMaterializeProjects: ready)
    let payload = try #require(card.encodedCastPayload())
    return WireCast(
        originHostID: origin, channel: MeshCastChannel.runnerPresence, castSeq: seq,
        mode: .state, key: key, typeID: RunnerPresence.typeID, payload: payload, sentAt: now)
}
