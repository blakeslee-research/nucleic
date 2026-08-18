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
}
