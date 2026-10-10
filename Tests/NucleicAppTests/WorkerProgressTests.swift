import Foundation
import NucleicCore
import NucleicProjection
import HydrangeaProtocol
import Testing

@testable import NucleicApp

/// The Mac-side worker vocabulary — what the Workers panel, the composer's working card and the
/// transcript's plan card all say about a worker.
///
/// The *derivation* moved into `NucleicProjection` (counting, wave chaining and group arrangement
/// are pinned by `NucleicProjectionTests/NucleicWorkerTreeTests`), so what is left here is the
/// mapping onto the presentation states these views draw, and the one presentation type that stays
/// Mac-side because its input never crosses the wire — the worker lock-wait banner.
@Suite("Worker status presentation")
struct WorkerProgressTests {

    private static let host = "peer-mac"
    private static let localHost = "this-mac"

    /// A worker's projected row, built the way the fold builds one: from the owner's published
    /// summary plus the host it belongs to. Deliberately a *peer's* host id, so nothing here can
    /// pass only because the worker happens to be running on this Mac.
    private func row(
        _ name: String,
        status: SessionStatus,
        disposition: TurnDisposition? = nil,
        pendingApprovals: Int = 0,
        createdAt: TimeInterval = 0
    ) -> NucleicSessionRow {
        let summary = HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: name),
            projectID: "p",
            projectName: "p",
            backend: .claudeCode,
            status: status,
            disposition: disposition,
            title: name,
            branch: "feature",
            lastSeq: 0,
            diffStat: nil,
            pendingApprovalCount: pendingApprovals,
            pendingQuestionCount: nil,
            favorite: false,
            archived: false,
            effort: "high",
            auto: false,
            shipBranch: nil,
            updatedAt: Date(timeIntervalSince1970: createdAt),
            lastUserMessageAt: nil,
            workerParentSessionID: SessionID(rawValue: "parent"),
            workerRootSessionID: SessionID(rawValue: "parent"),
            worktreePath: "/tmp/\(name)",
            createdAt: Date(timeIntervalSince1970: createdAt),
            parentRef: "main",
            appFacets: NucleicFacetCodec.setting(
                NucleicSessionFacet(orchestra: true),
                namespace: NucleicFacetNamespace.session))
        return NucleicSessionRow(
            summary: summary,
            hostID: Self.host, hostLabel: "Peer", localHostID: Self.localHost)
    }

    /// Every projected state maps onto exactly one presentation state, and the mapping is total —
    /// a new case in the projection can't silently arrive as something else.
    ///
    /// `.blocked` folds into `.running` on purpose: a worker stopped on a question or an approval
    /// hasn't reported, and these cards ask "is this worker still working?". The *reason* rides
    /// separately on `NucleicWorkerNode.statusLabel`, which the panel shows instead of the bare word.
    @Test func projectedStatesMapOntoPresentationStates() {
        let mapped = NucleicWorkerRunState.allCases.map { ($0, WorkerRunState($0)) }
        #expect(
            mapped.map(\.1) == [.waiting, .running, .monitoring, .running, .done, .failed],
            "unmapped projected run state: \(mapped)")
        #expect(WorkerRunState(.blocked).isRunning)
        #expect(WorkerRunState(.queued).isWaiting)
        #expect(WorkerRunState(.monitoring).isMonitoring)
        #expect(WorkerRunState(.done).isSettled)
        #expect(WorkerRunState(.failed).isSettled)
    }

    /// A worker reaches Done the moment its autonomous turn finishes, while archival is a separate
    /// supervisor decision. So "done" comes from the run's outcome: `.finished`, or any
    /// `.awaitingInput` stop. Everything else is working, and an errored or interrupted run failed.
    /// Read off the projected row, so a peer's worker is classified exactly as a local one.
    @Test func stateReadsTheRunOutcome() {
        #expect(WorkerRunState(row: row("a", status: .finished)) == .done)
        #expect(
            WorkerRunState(row: row("b", status: .awaitingInput, disposition: .completed)) == .done)
        // An unclassified stop is still Done: workers do not become interactive chats.
        #expect(WorkerRunState(row: row("c", status: .awaitingInput)) == .done)
        #expect(WorkerRunState(row: row("d", status: .running)) == .running)
        #expect(WorkerRunState(row: row("e", status: .error)) == .failed)
        #expect(WorkerRunState(row: row("f", status: .interrupted)) == .failed)
        // Blocked on an approval is still "working" as far as the cards are concerned.
        #expect(
            WorkerRunState(row: row("g", status: .awaitingApproval, pendingApprovals: 1))
                == .running)
    }

    /// A turn that stopped with a `nucleic_monitor` watch armed is the one `.awaitingInput` stop
    /// that is *not* Done: the worker stopped in order to be woken when the watch fires, so its
    /// answer is still coming. Reading it as Done is what let a supervisor act on a report that
    /// hadn't been written.
    @Test func monitoringStopIsNotDone() {
        let watching = WorkerRunState(
            row: row("watch", status: .awaitingInput, disposition: .waitingBackground))
        #expect(watching == .monitoring)
        #expect(watching.label == "Monitoring")
        #expect(!watching.isSettled)
        #expect(!watching.isRunning)
        #expect(watching.isMonitoring)
    }

    /// A worker that hasn't started reads Waiting from its row alone. The owner stamps
    /// `SessionStatus.queued` into every prepared or parked worker it publishes (design §10.3), so
    /// a gated sequence step no longer needs this Mac's in-memory queued set — which is exactly why
    /// a viewer can now tell a parked step from one that is actually running.
    @Test func queuedIsCarriedByTheRow() {
        let gated = row("gated", status: .queued)
        #expect(WorkerRunState(row: gated) == .waiting)
        #expect(WorkerRunState(row: gated).label == "Waiting")
        #expect(!WorkerRunState(row: gated).isRunning)
        #expect(!WorkerRunState(row: gated).isSettled)
        // A worker that already reported keeps its outcome.
        #expect(WorkerRunState(row: row("done", status: .finished)).isSettled)
    }

    /// "No row at all" is its own state, distinct from every live one. A plan card names workers by
    /// session id, and one the projection carries nothing for — never spawned, already deleted, or
    /// on a Mac that isn't reporting — must not inherit a live default: reading it as running left
    /// a card claiming "Working" forever, and reading it as settled would claim the plan landed on
    /// the strength of a worker that never reported either way.
    @Test func unknownIsNeitherRunningNorSettled() {
        #expect(!WorkerRunState.unknown.isRunning)
        #expect(!WorkerRunState.unknown.isSettled)
        #expect(!WorkerRunState.unknown.isWaiting)
        #expect(!WorkerRunState.unknown.isMonitoring)
        #expect(WorkerRunState.unknown.label == "Unknown")
        for projected in NucleicWorkerRunState.allCases {
            #expect(WorkerRunState(projected) != .unknown)
        }
    }

    /// The composer fallback folds the worker's persisted lock transitions: waiting is represented,
    /// then acquired/released retire those paths without hiding another path that remains queued.
    /// Keyed off the projected row, so the banner names the worker from the same place the panel
    /// does — while the events themselves stay a local read, since lock lifecycle isn't published.
    @Test func lockWaitPresentationFollowsLatestLifecycleEvent() throws {
        let worker = row("lock worker", status: .running)
        let waiting = try #require(WorkerLockWaitPresentation(
            row: worker,
            lockEvents: [NoteLock(state: .waiting, paths: ["Sources/App.swift"])]))
        #expect(waiting.id == worker.sessionID)
        #expect(waiting.title == "lock worker")
        #expect(waiting.paths == ["Sources/App.swift"])

        #expect(WorkerLockWaitPresentation(
            row: worker,
            lockEvents: [
                NoteLock(state: .waiting, paths: ["Sources/App.swift"]),
                NoteLock(state: .acquired, paths: ["Sources/App.swift"]),
            ]) == nil)
        let overlapping = try #require(WorkerLockWaitPresentation(
            row: worker,
            lockEvents: [
                NoteLock(state: .waiting, paths: ["Sources/A.swift"]),
                NoteLock(state: .waiting, paths: ["Sources/B.swift"]),
                NoteLock(state: .released, paths: ["Sources/A.swift"]),
            ]))
        #expect(overlapping.paths == ["Sources/B.swift"])
        // A worker with no lock trail at all — including every peer's worker, whose lock events
        // are never on this disk — raises no banner rather than an empty one.
        #expect(WorkerLockWaitPresentation(row: worker, lockEvents: []) == nil)
    }
}
