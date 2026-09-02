import Foundation
import Testing

@testable import NucleicCore

@MainActor
@Suite("Sidebar completion visibility")
struct SidebarCompletionVisibilityTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func summary(
        _ title: String,
        status: SessionStatus = .finished,
        disposition: TurnDisposition? = nil,
        unseen: Bool = false,
        acknowledgedAt: Date? = nil
    ) -> SessionSummary {
        let session = Session(
            id: .generate(), projectID: .generate(), backend: .claudeCode,
            title: title, status: status, transcriptPath: "/tmp/\(title)",
            unseenCompletion: unseen, completionAcknowledgedAt: acknowledgedAt,
            lastTurnDisposition: disposition,
            createdAt: now.addingTimeInterval(-3600), updatedAt: now)
        return SessionSummary(session, pendingApprovalCount: 0)
    }

    @Test func collapsedProjectKeepsUnseenAndRecentlyAcknowledgedDoneChats() {
        let rows = [
            summary("a"), summary("b"), summary("c"),
            // Unseen completion has no time limit: the green cue must remain reachable.
            summary("unseen", unseen: true),
            // The grace window begins at acknowledgement, not at completion/update time.
            summary("recent", acknowledgedAt: now.addingTimeInterval(-29 * 60)),
            summary("expired", acknowledgedAt: now.addingTimeInterval(-31 * 60)),
            // Legacy completed rows have no acknowledgement stamp and fold normally.
            summary("legacy"),
            // A stale stamp must not exempt a chat that is no longer Done.
            summary(
                "asking", status: .awaitingInput, disposition: .awaitingInput,
                acknowledgedAt: now),
        ]

        #expect(AppStore.sidebarCollapsedRows(rows, limit: 3, now: now).map(\.title)
                == ["a", "b", "c", "unseen", "recent"])
    }

    @Test func acknowledgementTimestampRoundTrips() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = Project(
            name: "demo", rootPath: "/repos/demo", defaultBranch: "main", createdAt: now)
        try await store.saveProject(project)
        let session = Session(
            id: .generate(), projectID: project.id, backend: .claudeCode,
            title: "done", status: .finished, transcriptPath: "/tmp/done",
            completionAcknowledgedAt: now,
            createdAt: now.addingTimeInterval(-3600), updatedAt: now)

        try await store.saveSession(session)
        #expect(try await store.loadSession(id: session.id)?.completionAcknowledgedAt == now)
    }
}
