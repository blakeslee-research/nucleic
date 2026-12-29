import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The Home page's agent status area: which chats it lists, in what state and order (derived from
/// the sidebar snapshot), and the live activity board's bookkeeping.
@MainActor
@Suite("Home agent status")
struct HomeAgentStatusTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func row(
        _ id: String,
        status: SessionStatus,
        disposition: TurnDisposition? = nil,
        pendingApprovals: Int = 0,
        archived: Bool = false,
        hostID: String = "peer-mac"
    ) -> SidebarSessionPresentation {
        let wire = HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p", projectName: "Project",
            backend: .claudeCode, status: status, disposition: disposition, title: id,
            branch: "nucleic/\(id)", lastSeq: 1, diffStat: nil,
            pendingApprovalCount: pendingApprovals, favorite: false, archived: archived,
            model: nil, effort: nil, auto: false,
            updatedAt: t0, lastUserMessageAt: t0,
            workerParentSessionID: nil, workerRootSessionID: nil, createdAt: t0)
        return SidebarSessionPresentation(
            summary: NucleicCore.SessionSummary(wire: wire, hostID: hostID), projected: nil,
            project: nil,
            arrivedByResuscitation: false)
    }

    private func section(_ rows: [SidebarSessionPresentation]) -> SidebarProjectSection {
        let project = ProjectSummary(id: ProjectID(rawValue: "p"), name: "Project")
        return SidebarProjectSection(project: project, active: rows, archived: [])
    }

    @Test func classifiesInFlightStatesAndDropsSettledOnes() {
        func state(_ s: SessionStatus, _ d: TurnDisposition? = nil, attention: Bool = false)
            -> HomeAgentState?
        {
            HomeAgentState.classify(status: s, disposition: d, needsAttention: attention)
        }
        #expect(state(.running) == .running)
        #expect(state(.provisioning) == .running)
        #expect(state(.queued) == .queued)
        #expect(state(.awaitingInput, .waitingBackground) == .monitoring)
        #expect(state(.awaitingInput, .awaitingInput, attention: true) == .needsYou)
        // A running supervisor whose worker is blocked reads as needing you, not running.
        #expect(state(.running, attention: true) == .needsYou)
        #expect(state(.awaitingInput, .completed) == nil)
        #expect(state(.idle) == nil)
        #expect(state(.finished) == nil)
        #expect(state(.interrupted) == nil)
        #expect(state(.error) == nil)
    }

    @Test func listsNeedsYouFirstAndKeepsSidebarOrderWithinAState() {
        let rows = [
            row("run-a", status: .running),
            row("done", status: .awaitingInput, disposition: .completed),
            row("queued", status: .queued),
            row("blocked", status: .awaitingApproval, pendingApprovals: 1),
            row("run-b", status: .running),
            row("watch", status: .awaitingInput, disposition: .waitingBackground),
        ]
        let status = HomeAgentStatus(sections: [section(rows)])
        #expect(status.entries.map(\.row.title) == ["blocked", "run-a", "run-b", "watch", "queued"])
        #expect(status.count(.needsYou) == 1)
        #expect(status.count(.running) == 2)
        #expect(status.count(.monitoring) == 1)
        #expect(status.count(.queued) == 1)
    }

    @Test func listsARowSharedByTwoSectionsOnce() {
        let shared = row("shared", status: .running)
        let status = HomeAgentStatus(sections: [section([shared]), section([shared])])
        #expect(status.entries.count == 1)
    }

    @Test func emptyWhenNothingIsInFlight() {
        let status = HomeAgentStatus(sections: [
            section([row("idle", status: .idle), row("finished", status: .finished)])
        ])
        #expect(status.isEmpty)
    }

    @Test func boardCountsActiveWorkersPerRootAndForgetsThem() {
        let board = ChatActivityBoard()
        let root = SessionID(rawValue: "root")
        let w1 = SessionID(rawValue: "w1")
        let w2 = SessionID(rawValue: "w2")
        board.noteWorker(w1, root: root, active: true)
        board.noteWorker(w1, root: root, active: true)  // repeated batches don't double-count
        board.noteWorker(w2, root: root, active: true)
        #expect(board.activeWorkers(under: root) == 2)
        board.noteWorker(w1, root: root, active: false)
        #expect(board.activeWorkers(under: root) == 1)
        board.forget(w2)
        #expect(board.activeWorkers(under: root) == 0)
        #expect(board.activeWorkerCounts.isEmpty)
    }

    @Test func boardFoldsATopLevelChatsActivityAndClearsItWhenTheTurnEnds() {
        let board = ChatActivityBoard()
        let chat = SessionID(rawValue: "chat")
        let call = ToolCall(
            toolCallID: "t1", name: "Bash", input: .object(["command": .string("swift build")]))
        func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(
                sessionID: chat, seq: seq, at: t0, backend: .claudeCode, nativeType: nil, kind: kind)
        }
        board.fold([event(1, .toolCallStarted(call))], for: chat, relativeTo: nil)
        #expect(board.activity(for: chat)?.line == "Running swift build")
        board.fold(
            [event(2, .runFinished(RunFinished(outcome: .completed)))], for: chat, relativeTo: nil)
        #expect(board.activity(for: chat) == nil)
    }
}
