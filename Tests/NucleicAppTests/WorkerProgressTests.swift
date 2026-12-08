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

}
