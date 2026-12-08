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

    // MARK: Removal for lack of a row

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
}

/// The presence view through a real node: the node folds each event first, as
/// `clientIngestCast` does, then hands it to `ingestPeerCasts`; the app's
/// `runnerPresenceByHost` moves only by the node's change events.
@MainActor
@Suite("Peer cast reset — the presence view follows the node",
       .serialized, .isolatedContainerSettings, .serializedHydrangeaNodeOverride)
struct PeerCastResetThroughTheNodeTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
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
