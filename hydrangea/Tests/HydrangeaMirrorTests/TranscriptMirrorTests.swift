import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaMirror

private func mirrorEvent(_ seq: UInt64) -> AgentEvent {
    AgentEvent(
        sessionID: SessionID(rawValue: "s1"), seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000),
        backend: .claudeCode, nativeType: nil,
        kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "hi \(seq)", isPartial: false)))
}

private func mirrorHeader(epoch: UInt64? = nil) -> SessionHeader {
    SessionHeader(
        sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
        worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000),
        revertEpoch: epoch)
}

/// A post-revert regrowth event — same seq range a pre-revert `mirrorEvent` used, different
/// content, so tests can assert which generation a mirror ended up holding.
private func regrownEvent(_ seq: UInt64) -> AgentEvent {
    AgentEvent(
        sessionID: SessionID(rawValue: "s1"), seq: seq, at: Date(timeIntervalSince1970: 1_750_000_100),
        backend: .claudeCode, nativeType: nil,
        kind: .assistantText(TextChunk(messageID: "r\(seq)", text: "regrown \(seq)", isPartial: false)))
}

private func tempRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-mirror-\(UUID().uuidString)")
}

@Suite struct TranscriptMirrorStoreTests {
    @Test func writeFullPreservesOriginalSeqs() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        let sid = SessionID(rawValue: "s1")

        let held = try await store.writeFull(
            sid, sourceDeviceID: "devA", header: mirrorHeader(),
            events: (1...5).map { mirrorEvent(UInt64($0)) })
        #expect(held == 5)
        #expect(await store.heldSeq(sid) == 5)
        #expect(await store.sourceDeviceID(sid) == "devA")

        // The mirror must be a verbatim copy — seqs NOT re-stamped by the writer.
        let url = try #require(await store.url(sid))
        let read = try TranscriptReader(url: url).read()
        #expect(read.events.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(read.header.sessionID == sid)
    }

    @Test func appendExtendsContiguousAndStopsAtGap() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        let sid = SessionID(rawValue: "s1")
        _ = try await store.writeFull(
            sid, sourceDeviceID: "devA", header: mirrorHeader(),
            events: (1...3).map { mirrorEvent(UInt64($0)) })

        // 4,5 are contiguous; 7,8 are past a gap and must be dropped (not committed as complete).
        let held = try await store.append(sid, events: [4, 5, 7, 8].map { mirrorEvent($0) })
        #expect(held == 5)
        #expect(await store.heldSeq(sid) == 5)
        let url = try #require(await store.url(sid))
        #expect(try TranscriptReader(url: url).read().events.map(\.seq) == [1, 2, 3, 4, 5])
    }

    @Test func truncateDropsTailAndResetsHeld() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        let sid = SessionID(rawValue: "s1")
        _ = try await store.writeFull(
            sid, sourceDeviceID: "devA", header: mirrorHeader(),
            events: (1...5).map { mirrorEvent(UInt64($0)) })

        // A peer reverted the chat to a tip of 3 — everything past seq 3 must drop.
        let held = try await store.truncate(sid, throughSeq: 3)
        #expect(held == 3)
        #expect(await store.heldSeq(sid) == 3)
        let url = try #require(await store.url(sid))
        let read = try TranscriptReader(url: url).read()
        #expect(read.events.map(\.seq) == [1, 2, 3])
        #expect(read.header.sessionID == sid)  // header preserved

        // A fresh cold store recovers the truncated cursor from disk (no resurrected tail).
        #expect(await TranscriptMirrorStore(root: root).heldSeq(sid) == 3)
    }

}

@Suite struct TranscriptSyncCoordinatorTests {
    /// Records which (session, afterSeq, holder) fetches the coordinator issued.
    private actor CallLog {
        private(set) var calls: [(sessionID: SessionID, afterSeq: UInt64, holder: String)] = []
        func record(_ s: SessionID, _ a: UInt64, _ h: String) { calls.append((s, a, h)) }
        var count: Int { calls.count }
    }

    /// A fetch closure that serves a canned gap-fill from any holder in `goodHolders` and replies
    /// `notHeld` from everyone else, logging every call.
    private func makeFetch(log: CallLog, goodHolders: Set<String>, tip: UInt64)
        -> @Sendable (SessionID, UInt64, String) async -> AsyncStream<TranscriptFetchUpdate> {
        { sessionID, afterSeq, holder in
            await log.record(sessionID, afterSeq, holder)
            return AsyncStream { cont in
                if goodHolders.contains(holder), afterSeq < tip {
                    let events = ((afterSeq + 1)...tip).map { mirrorEvent($0) }
                    cont.yield(.chunk(TranscriptChunk(
                        requestID: "x", sessionID: sessionID, batchIndex: 0, events: events)))
                    cont.yield(.complete(TranscriptFetchComplete(
                        requestID: "x", sessionID: sessionID, throughSeq: tip,
                        headerJSON: afterSeq == 0 ? (try? mirrorHeader().encodedForWire()) : nil)))
                } else if goodHolders.contains(holder) {
                    cont.yield(.complete(TranscriptFetchComplete(
                        requestID: "x", sessionID: sessionID, throughSeq: afterSeq)))
                } else {
                    cont.yield(.unavailable(TranscriptUnavailable(
                        requestID: "x", sessionID: sessionID, reason: .notHeld)))
                }
                cont.finish()
            }
        }
    }

    /// Waits until no backfill is in flight for `sid`. `sync` reserves the session before it
    /// returns, so a fetch that is still running reads as in flight here. The wait is bounded in
    /// wall-clock time, not in yields: the fetch hops between actors and writes a file, which a
    /// loop of `Task.yield()` can outrun on a busy machine. A fetch that never finishes is
    /// reported as a failure instead of letting the assertions after it fail confusingly.
    private func settle(_ coordinator: TranscriptSyncCoordinator, _ sid: SessionID) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while await coordinator.isFetching(sid) {
            if ContinuousClock.now >= deadline {
                Issue.record("backfill for \(sid.rawValue) still in flight after 10s")
                return
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// What one holder serves in the epoch-aware fetch fake: its tip, the revert epoch it stamps
    /// on the served header + completion (nil = an old build that strips/never had it), and
    /// whether its content is the post-revert regrowth (vs the original pre-revert events).
    private struct Holder: Sendable {
        let tip: UInt64
        let epoch: UInt64?
        var regrown = false
    }

    /// Epoch-aware fetch fake: each holder in `holders` serves its canned generation; everyone
    /// else replies `notHeld`. Logs every call like `makeFetch`.
    private func makeEpochFetch(log: CallLog, holders: [String: Holder])
        -> @Sendable (SessionID, UInt64, String) async -> AsyncStream<TranscriptFetchUpdate> {
        { sessionID, afterSeq, holder in
            await log.record(sessionID, afterSeq, holder)
            return AsyncStream { cont in
                guard let h = holders[holder] else {
                    cont.yield(.unavailable(TranscriptUnavailable(
                        requestID: "x", sessionID: sessionID, reason: .notHeld)))
                    cont.finish()
                    return
                }
                if afterSeq < h.tip {
                    let events = ((afterSeq + 1)...h.tip).map {
                        h.regrown ? regrownEvent($0) : mirrorEvent($0)
                    }
                    cont.yield(.chunk(TranscriptChunk(
                        requestID: "x", sessionID: sessionID, batchIndex: 0, events: events)))
                }
                cont.yield(.complete(TranscriptFetchComplete(
                    requestID: "x", sessionID: sessionID, throughSeq: max(afterSeq, h.tip),
                    headerJSON: afterSeq == 0
                        ? (try? mirrorHeader(epoch: h.epoch).encodedForWire()) : nil,
                    revertEpoch: h.epoch)))
                cont.finish()
            }
        }
    }

    /// THE missed-revert case tip arithmetic can't see (the reason revert epochs exist): we
    /// mirrored to seq 5, went offline, the owner reverted to 3 and regrew to 7 — its tip is now
    /// *ahead* of our cursor, so the old `held > lastSeq` heal never fires and a plain top-up
    /// would stitch new events 6..7 onto our stale 4..5. The epoch mismatch must force a full
    /// refetch that replaces the whole mirror with the owner's post-revert generation.
    @Test func healsEpochMismatchWhenRegrowthPassedOurCursor() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        let sid = SessionID(rawValue: "s1")
        _ = try await store.writeFull(
            sid, sourceDeviceID: "owner", header: mirrorHeader(epoch: 1),
            events: (1...5).map { mirrorEvent(UInt64($0)) })
        let log = CallLog()
        let coordinator = TranscriptSyncCoordinator(
            mirrorStore: store,
            fetch: makeEpochFetch(
                log: log, holders: ["owner": Holder(tip: 7, epoch: 2, regrown: true)]))

        await coordinator.sync(
            sessions: [.init(
                sessionID: sid, lastSeq: 7, revertEpoch: 2, archived: false,
                ownerDeviceID: "owner")],
            candidates: ["owner"])
        await settle(coordinator, sid)

        #expect(await log.calls.first?.afterSeq == 0)  // full refetch, NOT a 5→7 top-up
        #expect(await store.heldSeq(sid) == 7)
        #expect(await store.heldEpoch(sid) == 2)
        let read = try TranscriptReader(url: #require(await store.url(sid))).read()
        // Every seq — including the reused 1..5 range — is the owner's post-revert content.
        #expect(read.events.allSatisfy {
            if case .assistantText(let c) = $0.kind { return c.text.hasPrefix("regrown") }
            return false
        })
    }

    /// A top-up whose serve raced a fresh revert (the holder's epoch moved past the summary we
    /// reconciled against) must be discarded, not appended — the next tick heals against the new
    /// advertised epoch instead.
    @Test func topUpRejectedWhenServeRacesARevert() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        let sid = SessionID(rawValue: "s1")
        _ = try await store.writeFull(
            sid, sourceDeviceID: "owner", header: mirrorHeader(epoch: 1),
            events: (1...3).map { mirrorEvent(UInt64($0)) })
        let log = CallLog()
        let coordinator = TranscriptSyncCoordinator(
            mirrorStore: store,
            fetch: makeEpochFetch(
                log: log, holders: ["owner": Holder(tip: 5, epoch: 2, regrown: true)]))

        // The summary we reconcile on still says epoch 1 — the owner reverted after reporting it.
        await coordinator.sync(
            sessions: [.init(
                sessionID: sid, lastSeq: 5, revertEpoch: 1, archived: false,
                ownerDeviceID: "owner")],
            candidates: ["owner"])
        await settle(coordinator, sid)

        #expect(await log.calls.first?.afterSeq == 3)  // it was a top-up attempt…
        #expect(await store.heldSeq(sid) == 3)         // …whose mismatched serve was discarded
        #expect(await store.heldEpoch(sid) == 1)
    }
}
