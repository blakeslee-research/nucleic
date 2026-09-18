import Foundation
import HydrangeaProtocol

public enum FileMeshDispatchStoreError: Error, Sendable, Equatable {
    case unreadableStore(String)
    case unsupportedVersion(Int)
}

/// Generic serving control paired with `HydrangeaPersistencePreparing`. The coordinator closes
/// the facade on any failed preparation and opens it only after verified reconciliation.
public protocol HydrangeaPersistenceServingGate: Sendable {
    func enablePersistenceServing() async
    func disablePersistenceServing() async
    func isPersistenceServingEnabled() async -> Bool
}

/// Codable disk representation kept private to the continuity layer until the public DTO coding
/// pins land. This preserves `MeshDispatchRecord`'s Stage-B source shape while still giving the
/// queue a deterministic on-disk format.
struct MeshDispatchStoredRecord: Codable, Sendable, Equatable {
    let id: String
    let projectID: String
    let message: String
    let model: String?
    let effort: String?
    let auto: Bool?
    let createdAt: Date
    /// Sticky assignment, carried because losing it across relaunch is exactly the failure the
    /// assignment exists to prevent: an unassigned row is reranked, and a row whose acquisition
    /// already happened somewhere must not be. All five are nil together on an unassigned row and
    /// are then omitted by the synthesized encoder, so `queue.json` stays byte-identical for
    /// every record parked before slice 3 and the envelope's `version` is unchanged.
    let assignedHostID: String?
    let assignedCreateRequest: WireCreateProjectRequest?
    let assignedStartRequest: StartChatRequest?
    let assignedAcquisition: HydrangeaProjectAcquisition?
    let assignedIsCloudRunner: Bool?

    init(_ record: MeshDispatchRecord) {
        id = record.id
        projectID = record.projectID.rawValue
        message = record.message
        model = record.model
        effort = record.effort
        auto = record.auto
        createdAt = record.createdAt
        assignedHostID = record.assignedHostID
        assignedCreateRequest = record.assignedCreateRequest
        assignedStartRequest = record.assignedStartRequest
        assignedAcquisition = record.assignedAcquisition
        assignedIsCloudRunner = record.assignedIsCloudRunner
    }

    var record: MeshDispatchRecord {
        MeshDispatchRecord(
            id: id, projectID: ProjectID(rawValue: projectID), message: message, model: model,
            effort: effort, auto: auto, createdAt: createdAt,
            assignedHostID: assignedHostID,
            assignedCreateRequest: assignedCreateRequest,
            assignedStartRequest: assignedStartRequest,
            assignedAcquisition: assignedAcquisition,
            assignedIsCloudRunner: assignedIsCloudRunner)
    }
}

enum MeshDispatchPendingLegacyOperation: Codable, Sendable, Equatable {
    case upsert(MeshDispatchStoredRecord)
    case delete
}

/// The node-owned parked-dispatch queue. The complete queue, deletion evidence, and any legacy
/// mirror intent are one small JSON envelope, so every primary mutation is one atomic replacement.
public actor FileMeshDispatchStore: MeshDispatchPersisting {
    private static let formatVersion = 1

    private struct Envelope: Codable {
        var version: Int
        var records: [MeshDispatchStoredRecord]
        var deletionTombstones: [String: Date]
        var pendingLegacyOperations: [String: MeshDispatchPendingLegacyOperation]
    }

    private struct State {
        var records: [String: MeshDispatchRecord]
        var deletionTombstones: [String: Date]
        var pendingLegacyOperations: [String: MeshDispatchPendingLegacyOperation]
    }

    private let url: URL
    private let now: @Sendable () -> Date
    private var state: State
    private var loadFailure: FileMeshDispatchStoreError?

    /// `directory` is `<durabilityStoreRoot>/hydrangea/dispatch`; the store owns `queue.json`.
    public init(directory: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.init(url: directory.appendingPathComponent("queue.json"), now: now)
    }

    /// File-specific initializer used by import/upgrade tests.
    public init(url: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.url = url
        self.now = now
        switch Self.load(url: url) {
        case .success(let loaded):
            state = loaded
            loadFailure = nil
        case .failure(let error):
            state = State(records: [:], deletionTombstones: [:], pendingLegacyOperations: [:])
            loadFailure = error
        }
    }

    public func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        try update { state in
            state.records[record.id] = record
            state.deletionTombstones[record.id] = nil
        }
    }

    public func queuedMeshDispatches() async throws -> [MeshDispatchRecord] {
        try requireHealthy()
        return Self.sorted(state.records.values)
    }

    public func removeMeshDispatch(id: String) async throws {
        let removedAt = now()
        try update { state in
            state.records[id] = nil
            state.deletionTombstones[id] = removedAt
        }
    }

    public func removeMeshDispatches(projectID: ProjectID) async throws {
        let removedAt = now()
        try update { state in
            let ids = state.records.values.filter { $0.projectID == projectID }.map(\.id)
            for id in ids {
                state.records[id] = nil
                state.deletionTombstones[id] = removedAt
            }
        }
    }

    // MARK: - Atomic primary + legacy-intent operations

    func stageLegacyUpsert(_ record: MeshDispatchRecord) throws {
        try update { state in
            state.records[record.id] = record
            state.deletionTombstones[record.id] = nil
            state.pendingLegacyOperations[record.id] = .upsert(MeshDispatchStoredRecord(record))
        }
    }

    func stageLegacyDelete(id: String) throws {
        let removedAt = now()
        try update { state in
            state.records[id] = nil
            state.deletionTombstones[id] = removedAt
            state.pendingLegacyOperations[id] = .delete
        }
    }

    func stageLegacyProjectDelete(_ projectID: ProjectID) throws -> [String] {
        let removedAt = now()
        return try update { state in
            let ids = state.records.values.filter { $0.projectID == projectID }.map(\.id)
            for id in ids {
                state.records[id] = nil
                state.deletionTombstones[id] = removedAt
                state.pendingLegacyOperations[id] = .delete
            }
            return ids
        }
    }

    func pendingLegacyOperations() throws -> [String: MeshDispatchPendingLegacyOperation] {
        try requireHealthy()
        return state.pendingLegacyOperations
    }

    func clearPendingLegacyOperation(
        id: String, matching operation: MeshDispatchPendingLegacyOperation
    ) throws {
        guard state.pendingLegacyOperations[id] == operation else { return }
        try update { $0.pendingLegacyOperations[id] = nil }
    }

    // MARK: - Import/reconciliation operations

    func importRecordIfAbsent(_ record: MeshDispatchRecord) throws -> Bool {
        try requireHealthy()
        if state.records[record.id] != nil { return false }
        try update { state in
            state.records[record.id] = record
            state.deletionTombstones[record.id] = nil
        }
        return true
    }

    func reconcileAdopt(_ record: MeshDispatchRecord) throws {
        try update { state in
            state.records[record.id] = record
            state.deletionTombstones[record.id] = nil
        }
    }

    func reconcileDelete(id: String) throws {
        let removedAt = now()
        try update { state in
            state.records[id] = nil
            state.deletionTombstones[id] = removedAt
        }
    }

    func deletionTombstones() throws -> [String: Date] {
        try requireHealthy()
        return state.deletionTombstones
    }

    func pruneDeletionTombstones(before cutoff: Date, legacyIDs: Set<String>) throws {
        try update { state in
            state.deletionTombstones = state.deletionTombstones.filter { id, deletedAt in
                deletedAt >= cutoff || legacyIDs.contains(id)
                    || state.pendingLegacyOperations[id] == .delete
            }
        }
    }

    // Test/diagnostic visibility without exposing the envelope as a second mutation surface.
    func pendingLegacyOperationCount() throws -> Int {
        try pendingLegacyOperations().count
    }

    func deletionTombstone(id: String) throws -> Date? {
        try deletionTombstones()[id]
    }

    func canonicalRecordBytes() throws -> Data {
        try requireHealthy()
        return try Self.canonicalBytes(Self.sorted(state.records.values))
    }

    static func canonicalBytes(_ records: [MeshDispatchRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(sorted(records).map(MeshDispatchStoredRecord.init))
    }

    private static func sorted<S: Sequence>(_ records: S) -> [MeshDispatchRecord]
    where S.Element == MeshDispatchRecord {
        records.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
    }

    private func requireHealthy() throws {
        if let loadFailure { throw loadFailure }
    }

    @discardableResult
    private func update<T>(_ mutation: (inout State) throws -> T) throws -> T {
        try requireHealthy()
        var next = state
        let result = try mutation(&next)
        try persist(next)
        state = next
        return result
    }

    private func persist(_ state: State) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let envelope = Envelope(
            version: Self.formatVersion,
            records: Self.sorted(state.records.values).map(MeshDispatchStoredRecord.init),
            deletionTombstones: state.deletionTombstones,
            pendingLegacyOperations: state.pendingLegacyOperations)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(envelope).write(to: url, options: .atomic)
    }

    private static func load(url: URL) -> Result<State, FileMeshDispatchStoreError> {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .success(State(
                records: [:], deletionTombstones: [:], pendingLegacyOperations: [:]))
        }
        do {
            let envelope = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: url))
            guard envelope.version == formatVersion else {
                return .failure(.unsupportedVersion(envelope.version))
            }
            let records = Dictionary(
                envelope.records.map { ($0.id, $0.record) }, uniquingKeysWith: { _, newer in newer })
            guard records.count == envelope.records.count else {
                return .failure(.unreadableStore("duplicate parked-dispatch id"))
            }
            return .success(State(
                records: records,
                deletionTombstones: envelope.deletionTombstones,
                pendingLegacyOperations: envelope.pendingLegacyOperations))
        } catch {
            return .failure(.unreadableStore(String(describing: error)))
        }
    }
}

/// A fail-closed serving boundary around the rollback-window store. Startup may replay, import,
/// and reconcile the underlying stores directly, but no scheduler or inbound delegate can observe
/// or mutate the queue until that complete sequence has verified successfully.
public actor StartupGatedMeshDispatchStore: MeshDispatchPersisting,
    HydrangeaPersistenceServingGate
{
    public enum Error: Swift.Error, Sendable, Equatable {
        case startupIncomplete
    }

    private let store: any MeshDispatchPersisting
    private var servingEnabled = false

    public init(store: any MeshDispatchPersisting) {
        self.store = store
    }

    public func enableServing() {
        servingEnabled = true
    }

    public func isServingEnabled() -> Bool {
        servingEnabled
    }

    public func enablePersistenceServing() {
        enableServing()
    }

    public func disablePersistenceServing() {
        servingEnabled = false
    }

    public func isPersistenceServingEnabled() -> Bool {
        isServingEnabled()
    }

    public func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        try requireServing()
        try await store.enqueueMeshDispatch(record)
    }

    public func queuedMeshDispatches() async throws -> [MeshDispatchRecord] {
        try requireServing()
        return try await store.queuedMeshDispatches()
    }

    public func removeMeshDispatch(id: String) async throws {
        try requireServing()
        try await store.removeMeshDispatch(id: id)
    }

    public func removeMeshDispatches(projectID: ProjectID) async throws {
        try requireServing()
        try await store.removeMeshDispatches(projectID: projectID)
    }

    private func requireServing() throws {
        guard servingEnabled else { throw Error.startupIncomplete }
    }
}

/// Primary-first rollback mirror. A primary mutation and its legacy intent share one atomic file
/// write; legacy failures leave that intent durable and do not fail an already-durable queue edit.
public actor DualWriteMeshDispatchStore: MeshDispatchPersisting {
    public typealias LegacyFailureHandler = @Sendable (String) -> Void

    private let primary: FileMeshDispatchStore
    private let legacy: any MeshDispatchPersisting
    private let onLegacyFailure: LegacyFailureHandler

    public init(primary: FileMeshDispatchStore, legacy: any MeshDispatchPersisting) {
        self.primary = primary
        self.legacy = legacy
        self.onLegacyFailure = { message in
            print("[Hydrangea] \(message)")
        }
    }

    public init(
        primary: FileMeshDispatchStore, legacy: any MeshDispatchPersisting,
        onLegacyFailure: @escaping LegacyFailureHandler
    ) {
        self.primary = primary
        self.legacy = legacy
        self.onLegacyFailure = onLegacyFailure
    }

    public func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        try await primary.stageLegacyUpsert(record)
        await mirror(id: record.id, operation: .upsert(MeshDispatchStoredRecord(record)))
    }

    public func queuedMeshDispatches() async throws -> [MeshDispatchRecord] {
        try await primary.queuedMeshDispatches()
    }

    public func removeMeshDispatch(id: String) async throws {
        try await primary.stageLegacyDelete(id: id)
        await mirror(id: id, operation: .delete)
    }

    public func removeMeshDispatches(projectID: ProjectID) async throws {
        let ids = try await primary.stageLegacyProjectDelete(projectID)
        do {
            try await legacy.removeMeshDispatches(projectID: projectID)
            let remaining = try await legacy.queuedMeshDispatches()
            guard !remaining.contains(where: { $0.projectID == projectID }) else {
                throw FileMeshDispatchStoreError.unreadableStore(
                    "legacy project delete did not verify")
            }
            for id in ids {
                try await primary.clearPendingLegacyOperation(id: id, matching: .delete)
            }
        } catch {
            onLegacyFailure("legacy mesh-dispatch project delete remains pending: \(error)")
        }
    }

    private func mirror(id: String, operation: MeshDispatchPendingLegacyOperation) async {
        do {
            switch operation {
            case .upsert(let stored):
                try await legacy.enqueueMeshDispatch(stored.record)
                let rows = try await legacy.queuedMeshDispatches()
                guard rows.filter({ $0.id == id }).map(Self.legacyVisible)
                    == [Self.legacyVisible(stored.record)]
                else {
                    throw FileMeshDispatchStoreError.unreadableStore(
                        "legacy upsert did not verify")
                }
            case .delete:
                try await legacy.removeMeshDispatch(id: id)
                let rows = try await legacy.queuedMeshDispatches()
                guard !rows.contains(where: { $0.id == id }) else {
                    throw FileMeshDispatchStoreError.unreadableStore(
                        "legacy delete did not verify")
                }
            }
            try await primary.clearPendingLegacyOperation(id: id, matching: operation)
        } catch {
            onLegacyFailure("legacy mesh-dispatch mutation remains pending for \(id): \(error)")
        }
    }

    /// The part of a record the legacy GRDB table can actually store. Its `mesh_dispatch` schema
    /// predates sticky assignment and has seven columns, so a record's five `assigned*` fields are
    /// dropped on round-trip. Verifying the *whole* record against that row therefore never matches
    /// an assigned record: the mirror would report failure for a legacy write that succeeded exactly
    /// as well as it can, and leave a permanently pending legacy intent behind every assignment.
    /// Comparing the projection asks the only honest question — did the legacy store keep what it
    /// is capable of keeping?
    private static func legacyVisible(_ record: MeshDispatchRecord) -> MeshDispatchRecord {
        MeshDispatchRecord(
            id: record.id, projectID: record.projectID, message: record.message,
            model: record.model, effort: record.effort, auto: record.auto,
            createdAt: record.createdAt)
    }
}
