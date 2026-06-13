import Foundation

/// The metadata persistence surface (RUNTIME §4). Event bodies stay in the JSONL
/// transcript; this stores only what must be *queried* — session lists, status,
/// resume pointers, and the live approval queue.
///
/// SessionController depends on this protocol, not on GRDB directly, so the event
/// pipeline stays storage-agnostic and tests can use an in-memory fake.
public protocol SessionMetadataStore: Sendable {
    func saveProject(_ project: Project) async throws
    func loadProjects() async throws -> [Project]
    func deleteProject(id: ProjectID) async throws

    /// Insert-or-update a session row (the SessionController calls this as metadata
    /// changes — status transitions, lastSeq, diffstat).
    func saveSession(_ session: Session) async throws
    func loadSession(id: SessionID) async throws -> Session?
    func loadSessions(projectID: ProjectID) async throws -> [Session]
    func deleteSession(id: SessionID) async throws

    /// Record an approval as pending (resolved_at IS NULL).
    func saveApproval(_ request: ApprovalRequest) async throws
    /// Mark an approval resolved with the winning decision.
    func resolveApproval(_ resolved: ApprovalResolved) async throws
    func pendingApprovals(sessionID: SessionID) async throws -> [ApprovalRequest]

    /// Insert-or-update a captured idea (the home "to-do" inbox).
    func saveTodo(_ todo: Todo) async throws
    /// All todos, most-recently-updated first.
    func loadTodos() async throws -> [Todo]
    func deleteTodo(id: TodoID) async throws
}
