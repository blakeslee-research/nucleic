import Foundation
import Testing

@testable import HydrangeaCore

@Suite("Hydrangea holding ledger")
struct HydrangeaHoldingLedgerTests {
    private let project = UUID(uuidString: "16D57FA1-A060-4117-8A5F-B09F421BA497")!

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-holding-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func store(_ root: URL) -> HydrangeaShardStore {
        HydrangeaShardStore(root: root, keyProvider: { _ in nil })
    }

    private func ledgerURL(_ root: URL, project: UUID) -> URL {
        root.appendingPathComponent(project.uuidString)
            .appendingPathComponent("holding-ledger.json")
    }

    @Test func missingIsAbsentAndInvalidInputsAreUnreadable() async throws {
        let root = try tempRoot()
        let store = store(root)
        guard case .absent = await store.holdingLedger(project: project) else {
            Issue.record("missing ledger was not absent")
            return
        }

        let dir = ledgerURL(root, project: project).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let valid = HydrangeaHoldingLedger(
            projectUUID: project, holdingReason: .owner,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(valid)) as? [String: Any])
        object["v"] = 99
        try JSONSerialization.data(withJSONObject: object).write(
            to: ledgerURL(root, project: project))
        guard case .unreadable = await store.holdingLedger(project: project) else {
            Issue.record("unknown version was accepted")
            return
        }

        let foreign = HydrangeaHoldingLedger(
            projectUUID: UUID(), holdingReason: .owner,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100))
        try encoder.encode(foreign).write(to: ledgerURL(root, project: project))
        guard case .unreadable = await store.holdingLedger(project: project) else {
            Issue.record("foreign project UUID was accepted")
            return
        }

        object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(valid)) as? [String: Any])
        object["holdingReason"] = HydrangeaHoldingReason.unassigned.rawValue
        object.removeValue(forKey: "unassignedSince")
        try JSONSerialization.data(withJSONObject: object).write(
            to: ledgerURL(root, project: project))
        guard case .unreadable = await store.holdingLedger(project: project) else {
            Issue.record("inconsistent assignment timestamps were accepted")
            return
        }
    }

    // MARK: - Materialized tenancy (§7.2)

}
