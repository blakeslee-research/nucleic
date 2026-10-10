import Foundation
import HydrangeaContinuity
import HydrangeaProtocol

// Moved verbatim (access level aside) from HydrangeaContinuityTests' MeshDispatchStoreTests.swift
// at the Phase 8 cutover, so the dispatch store suites and the embedding app's GRDB round-trip
// suite share one copy.

public func meshDispatchTestRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("hydrangea-dispatch-\(UUID().uuidString)", isDirectory: true)
}

public func meshDispatchTestRecord(
    _ id: String, project: String = "project-a", message: String? = nil,
    createdAt: TimeInterval = 1_700_000_000
) -> MeshDispatchRecord {
    MeshDispatchRecord(
        id: id, projectID: ProjectID(rawValue: project), message: message ?? "message-\(id)",
        model: "model-\(id)", effort: "high", auto: true,
        createdAt: Date(timeIntervalSince1970: createdAt))
}
