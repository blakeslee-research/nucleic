import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaContinuity

enum MeshDispatchTestError: Error {
    case injected
}

final class MeshDispatchFailureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func record(_ message: String) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }
}

actor ScriptedMeshDispatchStore: MeshDispatchPersisting {
    private var rows: [MeshDispatchRecord]
    private var mutationFailures = false
    private var silentlyDropsMutations = false
    private(set) var mutationCallCount = 0

    init(_ rows: [MeshDispatchRecord] = []) {
        self.rows = rows
    }

    func setMutationFailures(_ value: Bool) { mutationFailures = value }
    func setSilentlyDropsMutations(_ value: Bool) { silentlyDropsMutations = value }
    func replaceRows(_ value: [MeshDispatchRecord]) { rows = value }
    func snapshot() -> [MeshDispatchRecord] { rows }

    func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        mutationCallCount += 1
        if mutationFailures { throw MeshDispatchTestError.injected }
        if silentlyDropsMutations { return }
        rows.removeAll { $0.id == record.id }
        rows.append(record)
    }

    func queuedMeshDispatches() async throws -> [MeshDispatchRecord] {
        rows.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
    }

    func removeMeshDispatch(id: String) async throws {
        mutationCallCount += 1
        if mutationFailures { throw MeshDispatchTestError.injected }
        if silentlyDropsMutations { return }
        rows.removeAll { $0.id == id }
    }

    func removeMeshDispatches(projectID: ProjectID) async throws {
        mutationCallCount += 1
        if mutationFailures { throw MeshDispatchTestError.injected }
        if silentlyDropsMutations { return }
        rows.removeAll { $0.projectID == projectID }
    }
}

func meshDispatchTestRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("hydrangea-dispatch-\(UUID().uuidString)", isDirectory: true)
}

func meshDispatchTestRecord(
    _ id: String, project: String = "project-a", message: String? = nil,
    createdAt: TimeInterval = 1_700_000_000
) -> MeshDispatchRecord {
    MeshDispatchRecord(
        id: id, projectID: ProjectID(rawValue: project), message: message ?? "message-\(id)",
        model: "model-\(id)", effort: "high", auto: true,
        createdAt: Date(timeIntervalSince1970: createdAt))
}

@Suite("File mesh dispatch store")
struct MeshDispatchStoreTests {
    @Test("CRUD persists, orders by creation time, and upserts by id")
    func crudOrderingAndUpsert() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileMeshDispatchStore(directory: root)

        try await store.enqueueMeshDispatch(meshDispatchTestRecord("later", createdAt: 20))
        try await store.enqueueMeshDispatch(meshDispatchTestRecord("earlier", createdAt: 10))
        #expect(try await store.queuedMeshDispatches().map(\.id) == ["earlier", "later"])

        let replacement = meshDispatchTestRecord(
            "later", message: "replacement", createdAt: 20)
        try await store.enqueueMeshDispatch(replacement)
        #expect(try await store.queuedMeshDispatches() == [
            meshDispatchTestRecord("earlier", createdAt: 10), replacement,
        ])

        let reopened = FileMeshDispatchStore(directory: root)
        #expect(try await reopened.queuedMeshDispatches() == [
            meshDispatchTestRecord("earlier", createdAt: 10), replacement,
        ])
    }

    @Test("project deletion cascades and leaves durable deletion evidence")
    func projectCascadeAndTombstone() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let tick = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FileMeshDispatchStore(directory: root, now: { tick })
        try await store.enqueueMeshDispatch(meshDispatchTestRecord("a1", project: "a"))
        try await store.enqueueMeshDispatch(meshDispatchTestRecord("a2", project: "a"))
        try await store.enqueueMeshDispatch(meshDispatchTestRecord("b1", project: "b"))

        try await store.removeMeshDispatches(projectID: ProjectID(rawValue: "a"))

        #expect(try await store.queuedMeshDispatches().map(\.id) == ["b1"])
        #expect(try await store.deletionTombstone(id: "a1") == tick)
        #expect(try await store.deletionTombstone(id: "a2") == tick)
        #expect(try await store.deletionTombstone(id: "b1") == nil)
    }

    @Test("a corrupt queue fails closed instead of appearing empty")
    func corruptQueueFailsClosed() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: root.appendingPathComponent("queue.json"))
        let store = FileMeshDispatchStore(directory: root)

        await #expect(throws: FileMeshDispatchStoreError.self) {
            _ = try await store.queuedMeshDispatches()
        }
        await #expect(throws: FileMeshDispatchStoreError.self) {
            try await store.enqueueMeshDispatch(meshDispatchTestRecord("new"))
        }
    }

    // MARK: - Sticky assignment durability

    /// An unassigned row is every row parked before slice 3. Its five sticky fields are nil
    /// together and the synthesized encoder omits them, so `queue.json` carries exactly the keys
    /// it always carried — an older build reading this file back sees no unknown keys, and the
    /// envelope's `version` does not move.
    @Test("an unassigned record writes byte-identical legacy keys")
    func unassignedRecordKeepsLegacyQueueShape() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileMeshDispatchStore(directory: root)
        try await store.enqueueMeshDispatch(meshDispatchTestRecord("a1"))

        let object = try JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent("queue.json")))
        let envelope = try #require(object as? [String: Any])
        #expect(envelope["version"] as? Int == 1)
        let records = try #require(envelope["records"] as? [[String: Any]])
        #expect(records.count == 1)
        #expect(Set(records[0].keys) == [
            "id", "projectID", "message", "model", "effort", "auto", "createdAt",
        ])
    }

    /// The assignment survives relaunch, which is the whole point of storing it: a row whose
    /// acquisition already happened somewhere must never be reranked, and the only thing that
    /// knows it happened is this file.
    @Test("an assigned record round-trips every sticky field across a reopen")
    func assignedRecordRoundTripsAcrossReopen() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let assigned = assignedMeshDispatchTestRecord("a1")
        let store = FileMeshDispatchStore(directory: root)
        try await store.enqueueMeshDispatch(assigned)

        let records = try #require(
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: root.appendingPathComponent("queue.json")))
                as? [String: Any])["records"] as? [[String: Any]]
        let stored = try #require(records?.first)
        #expect(Set(stored.keys) == [
            "id", "projectID", "message", "model", "effort", "auto", "createdAt",
            "assignedHostID", "assignedCreateRequest", "assignedStartRequest",
            "assignedAcquisition", "assignedIsCloudRunner",
        ])

        let reopened = FileMeshDispatchStore(directory: root)
        #expect(try await reopened.queuedMeshDispatches() == [assigned])
    }

    /// Assigning is a whole-record replacement under the same id, not an append: the queue never
    /// holds two rows for one intent, and clearing the assignment restores the legacy shape so a
    /// reranked row cannot keep a stale host behind it.
    @Test("assigning and clearing replace the same id in place")
    func assignmentReplacesTheSameIDInPlace() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileMeshDispatchStore(directory: root)
        try await store.enqueueMeshDispatch(meshDispatchTestRecord("a1"))
        try await store.enqueueMeshDispatch(assignedMeshDispatchTestRecord("a1"))
        #expect(try await store.queuedMeshDispatches() == [assignedMeshDispatchTestRecord("a1")])

        try await store.enqueueMeshDispatch(meshDispatchTestRecord("a1"))
        #expect(try await store.queuedMeshDispatches() == [meshDispatchTestRecord("a1")])
        let records = try #require(
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: root.appendingPathComponent("queue.json")))
                as? [String: Any])["records"] as? [[String: Any]]
        let cleared = try #require(records?.first)
        #expect(cleared.keys.contains(where: { $0.hasPrefix("assigned") }) == false)
    }

    /// The record's durable JSON, pinned in both forms. The unassigned form is what every queue
    /// written before slice 3 contains, and a build that changed it would silently stop reading
    /// parked work. The assigned form must not move once written either: a relaunch part-way
    /// through a dispatch decodes exactly these bytes to learn which host it is stuck to.
    @Test("the record's durable JSON is pinned in both its old and new forms")
    func recordJSONIsPinnedInBothForms() throws {
        try expectRecordCoding(
            MeshDispatchRecord(
                id: "intent-1",
                projectID: ProjectID(rawValue: "project-local"),
                message: "run the suite",
                model: "opus",
                effort: "high",
                auto: true,
                createdAt: Date(timeIntervalSince1970: 1_704_164_645)),
            pinned: #"{"auto":true,"createdAt":"2024-01-02T03:04:05Z","effort":"high","id":"intent-1","message":"run the suite","model":"opus","projectID":"project-local"}"#)

        try expectRecordCoding(
            MeshDispatchRecord(
                id: "intent-1",
                projectID: ProjectID(rawValue: "project-local"),
                message: "run the suite",
                model: "opus",
                effort: "high",
                auto: true,
                createdAt: Date(timeIntervalSince1970: 1_704_164_645),
                assignedHostID: "peer-1",
                assignedStartRequest: StartChatRequest(
                    projectID: ProjectID(rawValue: "project-peer"),
                    message: "run the suite",
                    requestID: "intent-1-start-abc",
                    hydrangeaOriginDeviceID: "origin-device"),
                assignedAcquisition: .held,
                assignedIsCloudRunner: false),
            pinned: #"{"assignedAcquisition":"held","assignedHostID":"peer-1","assignedIsCloudRunner":false,"assignedStartRequest":{"carbonOriginDeviceID":"origin-device","covalenceOriginDeviceID":"origin-device","message":"run the suite","projectID":"project-peer","requestID":"intent-1-start-abc","useWorktree":true},"auto":true,"createdAt":"2024-01-02T03:04:05Z","effort":"high","id":"intent-1","message":"run the suite","model":"opus","projectID":"project-local"}"#)
    }

    /// `createdAt` is a plain `Date`, and the default strategy renders a whole number differently
    /// on Linux and Darwin, so the pin is taken under ISO-8601 — the shape is what is being
    /// frozen, not the platform's `Double` formatting.
    private func expectRecordCoding(
        _ value: MeshDispatchRecord, pinned: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        #expect(String(decoding: data, as: UTF8.self) == pinned, sourceLocation: sourceLocation)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MeshDispatchRecord.self, from: data)
        #expect(decoded == value, sourceLocation: sourceLocation)
    }
}

/// The same parked intent as `meshDispatchTestRecord`, after a side effect has been sent to one
/// host — every sticky field populated so a round-trip proves none is silently dropped.
func assignedMeshDispatchTestRecord(
    _ id: String, project: String = "project-a", createdAt: TimeInterval = 1_700_000_000
) -> MeshDispatchRecord {
    let legacy = meshDispatchTestRecord(id, project: project, createdAt: createdAt)
    return MeshDispatchRecord(
        id: legacy.id, projectID: legacy.projectID, message: legacy.message, model: legacy.model,
        effort: legacy.effort, auto: legacy.auto, createdAt: legacy.createdAt,
        assignedHostID: "host-1",
        assignedCreateRequest: WireCreateProjectRequest(
            gitURL: "https://example.test/repo.git", branch: "main", name: "Repo",
            requestID: "acq-\(id)"),
        assignedStartRequest: StartChatRequest(
            projectID: legacy.projectID, message: legacy.message, requestID: "start-\(id)"),
        assignedAcquisition: .materialized,
        assignedIsCloudRunner: true)
}
