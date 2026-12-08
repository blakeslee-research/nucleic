import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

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

@Suite("File mesh dispatch store")
struct MeshDispatchStoreTests {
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
