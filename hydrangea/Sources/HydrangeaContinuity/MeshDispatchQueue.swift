import Foundation
import HydrangeaProtocol

/// One parked mesh dispatch (mesh dispatch, durable queue): a chat the user asked to run on the
/// mesh that couldn't be placed on any eligible runner right now, held on the dispatching host
/// and retried when a runner comes online. Persists across relaunch.
public struct MeshDispatchRecord: Codable, Sendable, Equatable {
    /// Stable parked-work identity. It is never sent as the per-attempt `startChat` requestID.
    public let id: String
    /// This host's own project id for the chat's repo.
    public let projectID: ProjectID
    public let message: String
    public let model: String?
    public let effort: String?
    public let auto: Bool?
    public let createdAt: Date

    // MARK: Sticky assignment
    //
    // All five are nil together on an unassigned row, which is every row parked before slice 3 and
    // every freshly parked one. They become nonnil only when a side effect has been *sent* to one
    // host, so that an ambiguous outcome (double timeout, disconnect) can be reconciled against
    // exactly that host with exactly the request that was sent, rather than reranked or rebuilt
    // out of project state that may have moved on. Nothing else may rerank an assigned row.

    /// The single host this dispatch is stuck to until it returns something terminal.
    public let assignedHostID: String?
    /// The acquisition request as sent. Replayed verbatim so its request ID stays the idempotency
    /// key for the one side effect.
    public let assignedCreateRequest: WireCreateProjectRequest?
    /// The start request as sent, present only once acquisition resolved.
    public let assignedStartRequest: StartChatRequest?
    /// How the destination reported it came to hold the project.
    public let assignedAcquisition: HydrangeaProjectAcquisition?
    /// Carried so a resumed landing reports the same runner kind the original pass would have.
    public let assignedIsCloudRunner: Bool?

    public init(
        id: String, projectID: ProjectID, message: String, model: String?,
        effort: String?, auto: Bool?, createdAt: Date,
        assignedHostID: String? = nil,
        assignedCreateRequest: WireCreateProjectRequest? = nil,
        assignedStartRequest: StartChatRequest? = nil,
        assignedAcquisition: HydrangeaProjectAcquisition? = nil,
        assignedIsCloudRunner: Bool? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.message = message
        self.model = model
        self.effort = effort
        self.auto = auto
        self.createdAt = createdAt
        self.assignedHostID = assignedHostID
        self.assignedCreateRequest = assignedCreateRequest
        self.assignedStartRequest = assignedStartRequest
        self.assignedAcquisition = assignedAcquisition
        self.assignedIsCloudRunner = assignedIsCloudRunner
    }
}

/// Durable storage for the mesh-dispatch queue. The node-owned file store is injected as a
/// required dependency; the legacy GRDB implementation remains only as the verified rollback
/// mirror during the migration window.
public protocol MeshDispatchPersisting: Sendable {
    func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws
    func queuedMeshDispatches() async throws -> [MeshDispatchRecord]
    func removeMeshDispatch(id: String) async throws
    /// Drop queued dispatches for a project that's going away (deleted/archived).
    func removeMeshDispatches(projectID: ProjectID) async throws
}
