import Foundation
import HydrangeaProtocol

/// Type-erased startup preparation lets the node coordinator own sequencing without learning
/// the concrete rollback store or queue representation.
public protocol HydrangeaPersistencePreparing: Sendable {
    func preparePersistence() async -> Bool
}

public struct MeshDispatchImportOutcome: Codable, Sendable, Equatable {
    public var rowsRead: Int
    public var recordsWritten: Int
    public var alreadyPresent: Int
    public var completed: Bool

    public init(
        rowsRead: Int, recordsWritten: Int, alreadyPresent: Int, completed: Bool
    ) {
        self.rowsRead = rowsRead
        self.recordsWritten = recordsWritten
        self.alreadyPresent = alreadyPresent
        self.completed = completed
    }
}

public struct MeshDispatchReconcileOutcome: Codable, Sendable, Equatable {
    public var legacyRows: Int
    public var nodeRows: Int
    public var adopted: Int
    public var deletedFromNode: Int
    public var deletedFromLegacy: Int
    public var completed: Bool

    public init(
        legacyRows: Int = 0, nodeRows: Int = 0, adopted: Int = 0,
        deletedFromNode: Int = 0, deletedFromLegacy: Int = 0, completed: Bool
    ) {
        self.legacyRows = legacyRows
        self.nodeRows = nodeRows
        self.adopted = adopted
        self.deletedFromNode = deletedFromNode
        self.deletedFromLegacy = deletedFromLegacy
        self.completed = completed
    }
}

/// Copies the legacy queue into the node store once, then performs exact legacy-authoritative
/// reconciliation on later launches. Completion is granted only after a full count/id/byte check.
public actor MeshDispatchImporter: HydrangeaPersistencePreparing {
    public static let defaultSource = "grdb.mesh_dispatch.v28"
    public static let markerVersion = 1
    public static let tombstoneTTL: TimeInterval = 30 * 24 * 60 * 60

    private let legacy: any MeshDispatchPersisting
    private let node: FileMeshDispatchStore
    private let markers: HydrangeaImportMarkerStore
    private let source: String
    private let now: @Sendable () -> Date

    public init(
        legacy: any MeshDispatchPersisting, node: FileMeshDispatchStore,
        markers: HydrangeaImportMarkerStore, source: String = MeshDispatchImporter.defaultSource,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.legacy = legacy
        self.node = node
        self.markers = markers
        self.source = source
        self.now = now
    }

    /// The common coordinator retains the Phase-6 sequence: import/replay first, then a complete
    /// legacy-authoritative reconciliation before the serving gate may open.
    public func preparePersistence() async -> Bool {
        let imported = await importIfNeeded()
        guard imported.completed else { return false }
        return await reconcileParkedDispatches().completed
    }

    /// Idempotent initial copy. Once marked, changed legacy state is reconciled exactly rather than
    /// union-imported, so a deletion made by a downgraded build cannot be resurrected.
    public func importIfNeeded() async -> MeshDispatchImportOutcome {
        do {
            guard try await replayPendingLegacyOperations() else { return failedImport() }
        } catch {
            return failedImport()
        }
        if await markers.marker(for: source) != nil {
            let outcome = await reconcileParkedDispatches()
            return MeshDispatchImportOutcome(
                rowsRead: outcome.legacyRows, recordsWritten: outcome.adopted,
                alreadyPresent: max(0, outcome.legacyRows - outcome.adopted),
                completed: outcome.completed)
        }

        do {
            let legacyRows = try await legacy.queuedMeshDispatches()
            guard let legacyByID = Self.exactMap(legacyRows) else {
                return failedImport(rowsRead: legacyRows.count)
            }
            let before = try await node.queuedMeshDispatches()
            guard let beforeByID = Self.exactMap(before) else {
                return failedImport(rowsRead: legacyRows.count)
            }

            // §6.2: a missing or unreadable marker claims no completion, and the next verified
            // import repairs it. The legacy table stays authoritative here exactly as it does
            // once marked, so a row only the node holds (a downgraded build drained it while the
            // marker was also lost) is removed rather than left to fail the exact check below
            // forever. Replay already ran, so a node-only row with unreplayed primary intent was
            // pushed to legacy first and is not node-only. Same-id/different-bytes corruption is
            // refused before anything is deleted: neither side is allowed to win it.
            for (id, legacyRecord) in legacyByID {
                if let nodeRecord = beforeByID[id], nodeRecord != legacyRecord {
                    return failedImport(rowsRead: legacyRows.count)
                }
            }
            for id in beforeByID.keys.sorted() where legacyByID[id] == nil {
                try await node.reconcileDelete(id: id)
            }

            var written = 0
            var alreadyPresent = 0
            for record in legacyRows {
                if let existing = beforeByID[record.id] {
                    if existing == record { alreadyPresent += 1 }
                    // Same id with different bytes is ambiguous. Leave it untouched so the exact
                    // verification below refuses completion rather than silently overwriting it.
                    continue
                }
                if try await node.importRecordIfAbsent(record) { written += 1 }
            }

            guard written + alreadyPresent == legacyRows.count else {
                return MeshDispatchImportOutcome(
                    rowsRead: legacyRows.count, recordsWritten: written,
                    alreadyPresent: alreadyPresent, completed: false)
            }
            let nodeRows = try await node.queuedMeshDispatches()
            guard Self.matchesExactly(nodeRows, legacyRows),
                  Self.exactMap(nodeRows)?.count == legacyByID.count
            else {
                return MeshDispatchImportOutcome(
                    rowsRead: legacyRows.count, recordsWritten: written,
                    alreadyPresent: alreadyPresent, completed: false)
            }
            try await writeMarker(records: legacyRows)
            return MeshDispatchImportOutcome(
                rowsRead: legacyRows.count, recordsWritten: written,
                alreadyPresent: alreadyPresent, completed: true)
        } catch {
            return failedImport()
        }
    }

    /// Startup reconciliation order is load-bearing: replay primary intent first, then treat the
    /// remaining mutable legacy snapshot as authoritative, then verify both complete sets.
    public func reconcileParkedDispatches() async -> MeshDispatchReconcileOutcome {
        do {
            guard try await replayPendingLegacyOperations() else {
                return MeshDispatchReconcileOutcome(completed: false)
            }
            let legacyRows = try await legacy.queuedMeshDispatches()
            let nodeRows = try await node.queuedMeshDispatches()
            guard let legacyByID = Self.exactMap(legacyRows),
                  let nodeByID = Self.exactMap(nodeRows)
            else {
                return MeshDispatchReconcileOutcome(
                    legacyRows: legacyRows.count, nodeRows: nodeRows.count, completed: false)
            }

            // Immutable rows with one id but different bytes are corruption, not a conflict that
            // either side is allowed to win.
            for (id, legacyRecord) in legacyByID {
                if let nodeRecord = nodeByID[id], nodeRecord != legacyRecord {
                    return MeshDispatchReconcileOutcome(
                        legacyRows: legacyRows.count, nodeRows: nodeRows.count, completed: false)
                }
            }

            let tombstones = try await node.deletionTombstones()
            var adopted = 0
            var deletedFromLegacy = 0
            for (id, record) in legacyByID where nodeByID[id] == nil {
                if tombstones[id] != nil {
                    try await legacy.removeMeshDispatch(id: id)
                    deletedFromLegacy += 1
                } else {
                    try await node.reconcileAdopt(record)
                    adopted += 1
                }
            }

            var deletedFromNode = 0
            for id in nodeByID.keys where legacyByID[id] == nil {
                try await node.reconcileDelete(id: id)
                deletedFromNode += 1
            }

            let verifiedLegacy = try await legacy.queuedMeshDispatches()
            let verifiedNode = try await node.queuedMeshDispatches()
            guard Self.matchesExactly(verifiedNode, verifiedLegacy) else {
                return MeshDispatchReconcileOutcome(
                    legacyRows: legacyRows.count, nodeRows: nodeRows.count, adopted: adopted,
                    deletedFromNode: deletedFromNode, deletedFromLegacy: deletedFromLegacy,
                    completed: false)
            }

            let legacyIDs = Set(verifiedLegacy.map(\.id))
            try await node.pruneDeletionTombstones(
                before: now().addingTimeInterval(-Self.tombstoneTTL), legacyIDs: legacyIDs)
            try await writeMarker(records: verifiedLegacy)
            return MeshDispatchReconcileOutcome(
                legacyRows: verifiedLegacy.count, nodeRows: verifiedNode.count, adopted: adopted,
                deletedFromNode: deletedFromNode, deletedFromLegacy: deletedFromLegacy,
                completed: true)
        } catch {
            return MeshDispatchReconcileOutcome(completed: false)
        }
    }

    private func replayPendingLegacyOperations() async throws -> Bool {
        let pending = try await node.pendingLegacyOperations()
        for id in pending.keys.sorted() {
            guard let operation = pending[id] else { continue }
            do {
                switch operation {
                case .upsert(let stored):
                    try await legacy.enqueueMeshDispatch(stored.record)
                    let rows = try await legacy.queuedMeshDispatches()
                    guard rows.filter({ $0.id == id }) == [stored.record] else { return false }
                case .delete:
                    try await legacy.removeMeshDispatch(id: id)
                    let rows = try await legacy.queuedMeshDispatches()
                    guard !rows.contains(where: { $0.id == id }) else { return false }
                }
                try await node.clearPendingLegacyOperation(id: id, matching: operation)
            } catch {
                return false
            }
        }
        return true
    }

    private func writeMarker(records: [MeshDispatchRecord]) async throws {
        let bytes = try FileMeshDispatchStore.canonicalBytes(records)
        let fingerprint = HydrangeaDispatchFingerprint.sha256Hex(bytes)
        try await markers.write(HydrangeaImportMarker(
            source: source, version: Self.markerVersion,
            fingerprint: fingerprint, recordCount: records.count, completedAt: now(),
            destinationFingerprint: fingerprint, byteCount: bytes.count))
    }

    private func failedImport(rowsRead: Int = 0) -> MeshDispatchImportOutcome {
        MeshDispatchImportOutcome(
            rowsRead: rowsRead, recordsWritten: 0, alreadyPresent: 0, completed: false)
    }

    private static func exactMap(
        _ records: [MeshDispatchRecord]
    ) -> [String: MeshDispatchRecord]? {
        var result: [String: MeshDispatchRecord] = [:]
        for record in records {
            guard result.updateValue(record, forKey: record.id) == nil else { return nil }
        }
        return result
    }

    private static func matchesExactly(
        _ left: [MeshDispatchRecord], _ right: [MeshDispatchRecord]
    ) -> Bool {
        guard let lhs = exactMap(left), let rhs = exactMap(right), lhs.count == rhs.count else {
            return false
        }
        return lhs == rhs
    }
}
