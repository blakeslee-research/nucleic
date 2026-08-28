import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaRemoteProjection

/// The display-time gathering that keeps an Orchestra supervisor transcript readable: a run of
/// adjacent standalone file-lock notes becomes one row instead of dozens of near-identical ones.
///
/// It runs *after* the projection, never inside it, so nothing here can perturb the incremental
/// fold's prefix-equivalence invariant. What these cases pin down is that gathering preserves the
/// lock trail exactly (order and content, so the folded view says what the individual rows would
/// have), that it never swallows a note the user may need to act on, and that a row's identity
/// holds still while a live fan-out streams its locks in.
@Suite struct TranscriptDisplayRowsTests {

    // MARK: - Builders

    private func note(_ seq: UInt64, _ text: String,
                      lock: NoteLock?, lockEvent: Bool = true,
                      stall: ProcessStallNote? = nil) -> TranscriptItem {
        TranscriptItem(id: "note-\(seq)", seq: seq,
                       kind: .note(text: text, icon: "lock.fill", lockEvent: lockEvent,
                                   lock: lock, processStall: stall))
    }

    private func lockNote(_ seq: UInt64, _ state: NoteLock.State, _ paths: String...) -> TranscriptItem {
        note(seq, "lock \(state.rawValue)", lock: NoteLock(state: state, paths: paths))
    }

    private func message(_ seq: UInt64, _ text: String) -> TranscriptItem {
        TranscriptItem(id: "msg-\(seq)", seq: seq, kind: .message(role: .assistant, text: text))
    }

    private func locks(_ row: TranscriptDisplayRow?) -> [NoteLock]? {
        guard case .lockRun(let locks) = row?.kind else { return nil }
        return locks
    }

    // MARK: - Gathering

    /// The case that motivates the whole file: a supervisor's run of holder-side lock notes becomes
    /// one row, and that row carries the whole trail in stream order.
    @Test func runOfLockNotesBecomesOneRow() {
        let items = [
            message(1, "supervising"),
            lockNote(2, .acquired, "a.swift"),
            lockNote(3, .acquired, "b.swift"),
            lockNote(4, .released, "a.swift"),
            lockNote(5, .released, "b.swift"),
            lockNote(6, .acquired, "c.swift"),
            message(7, "done"),
        ]
        let rows = TranscriptDisplay.rows(items)
        #expect(rows.count == 3)
        #expect(rows[0].id == "msg-1")
        #expect(rows[2].id == "msg-7")
        #expect(locks(rows[1]) == [
            NoteLock(state: .acquired, paths: ["a.swift"]),
            NoteLock(state: .acquired, paths: ["b.swift"]),
            NoteLock(state: .released, paths: ["a.swift"]),
            NoteLock(state: .released, paths: ["b.swift"]),
            NoteLock(state: .acquired, paths: ["c.swift"]),
        ])
    }

    /// Whatever the run's length, it renders through the one lock view — so a lock reads the same
    /// whether it landed on an edit card or on its own. A lone moment is gathered too.
    @Test func lonesomeLockIsGatheredToo() {
        let rows = TranscriptDisplay.rows([
            message(1, "editing"),
            lockNote(2, .acquired, "a.swift"),
        ])
        #expect(rows.count == 2)
        #expect(locks(rows[1])?.count == 1)
    }

    /// The gathered trail feeds the same shared digest the Mac and the folded cards use, so the
    /// row's summary states where each path ended up rather than replaying every transition.
    @Test func gatheredTrailDigestsToLatestStatePerPath() {
        let rows = TranscriptDisplay.rows([
            lockNote(1, .waiting, "a.swift"),
            lockNote(2, .acquired, "a.swift"),
            lockNote(3, .acquired, "b.swift"),
            lockNote(4, .released, "a.swift"),
        ])
        let digest = LockDigest(locks(rows[0]) ?? [])
        #expect(digest.pathCount == 2)
        #expect(digest.count(.released) == 1)
        #expect(digest.count(.acquired) == 1)
        #expect(digest.dominantState == .acquired)
    }

    // MARK: - What must NOT be gathered

    /// The re-ground and update-conflict notes set `lockEvent` but carry no structured lock. They
    /// are prose the user may have to act on, so they never join a run — and they split the run
    /// they land in, rather than being stepped over to splice its two halves together.
    @Test func unstructuredLockNotesNeverMergeAndSplitTheRun() {
        let rows = TranscriptDisplay.rows([
            lockNote(1, .acquired, "a.swift"),
            lockNote(2, .acquired, "b.swift"),
            note(3, "Your branch drifted — re-ground before editing.", lock: nil),
            lockNote(4, .released, "a.swift"),
            lockNote(5, .released, "b.swift"),
        ])
        #expect(rows.count == 3)
        #expect(locks(rows[0])?.count == 2)
        #expect(rows[1].id == "note-3")
        #expect(locks(rows[1]) == nil)
        #expect(locks(rows[2])?.count == 2)
    }

    /// A note that merely *looks* locky — a live stall alert — carries Kill / Keep-waiting buttons
    /// and must reach the view intact.
    @Test func processStallNotesAreNeverGathered() {
        let stall = ProcessStallNote(id: "s1", label: "swift test", pidCount: 3, idleSeconds: 240)
        let rows = TranscriptDisplay.rows([
            note(1, "swift test looks hung", lock: nil, stall: stall),
        ])
        #expect(rows.count == 1)
        #expect(locks(rows[0]) == nil)
    }

    /// A lock moment with no paths has nothing to gather and nothing a digest could say about it,
    /// so it stays an ordinary row instead of producing an empty summary.
    @Test func pathlessLocksAreNotGathered() {
        let rows = TranscriptDisplay.rows([
            note(1, "lock", lock: NoteLock(state: .acquired, paths: [])),
            note(2, "lock", lock: NoteLock(state: .released, paths: [])),
        ])
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { locks($0) == nil })
    }

    /// Any visible row between two runs keeps them apart, so a gathered row never spans the
    /// conversation it is supposed to be getting out of the way of.
    @Test func interveningRowSplitsTheRun() {
        let rows = TranscriptDisplay.rows([
            lockNote(1, .acquired, "a.swift"),
            lockNote(2, .acquired, "b.swift"),
            message(3, "worker reported back"),
            lockNote(4, .released, "a.swift"),
            lockNote(5, .released, "b.swift"),
        ])
        #expect(rows.count == 3)
        #expect(locks(rows[0])?.count == 2)
        #expect(rows[1].id == "msg-3")
        #expect(locks(rows[2])?.count == 2)
    }

    // MARK: - Identity & order

    /// The row keys off the run's *first* note, so a live fan-out streaming its locks in extends
    /// the same row instead of replacing it — which would drop the reader's expansion and jog the
    /// scroll anchor mid-stream.
    @Test func rowIdentityIsStableAsTheRunGrows() {
        let base = [
            message(1, "supervising"),
            lockNote(2, .acquired, "a.swift"),
            lockNote(3, .acquired, "b.swift"),
        ]
        let first = TranscriptDisplay.rows(base)
        let grown = TranscriptDisplay.rows(base + [lockNote(4, .released, "a.swift")])
        #expect(first[1].id == grown[1].id)
        #expect(first[1].seq == grown[1].seq)
        #expect(locks(grown[1])?.count == 3)
    }

    /// Nothing but lock notes in, one row out — with no leading or trailing row to anchor on.
    @Test func wholeTranscriptOfLocksFoldsToOneRow() {
        let rows = TranscriptDisplay.rows((1...40).map { lockNote(UInt64($0), .acquired, "f\($0).swift") })
        #expect(rows.count == 1)
        #expect(locks(rows[0])?.count == 40)
        #expect(LockDigest(locks(rows[0]) ?? []).pathCount == 40)
    }

    /// Rows that aren't lock notes pass through untouched — identity, order, and seq intact.
    @Test func nonLockRowsPassThrough() {
        let items = [message(1, "a"), message(2, "b"), message(3, "c")]
        let rows = TranscriptDisplay.rows(items)
        #expect(rows.map(\.id) == items.map(\.id))
        #expect(rows.map(\.seq) == items.map(\.seq))
        #expect(rows.allSatisfy { locks($0) == nil })
    }
}
