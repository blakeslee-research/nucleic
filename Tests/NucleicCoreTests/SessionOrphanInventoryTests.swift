import Foundation
import Testing

@testable import NucleicCore

@Suite("SessionOrphanInventory")
struct SessionOrphanInventoryTests {
    private let header = "{\"header\":true}\n"

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-orphans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private func makeSession(
        _ root: URL, id: String = UUID().uuidString, transcript: String? = nil, extra: [String: String] = [:]
    ) throws -> String {
        let dir = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let transcript {
            try transcript.write(to: dir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        }
        for (relative, body) in extra {
            let url = dir.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        return id
    }

    private func entry(_ report: SessionOrphanInventory.Report, _ id: String) -> SessionOrphanInventory.Entry? {
        report.entries.first { $0.sessionID == id }
    }

    @Test func quarantineMovesWithManifestAndNeverDeletes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try makeSession(root, transcript: header)
        let report = SessionOrphanInventory.scan(roots: [root], ownership: .init())
        let outcome = SessionOrphanInventory.quarantine(
            report: report, roots: [root], fresh: .init(), now: Date())
        #expect(outcome.moved.count == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(id).path))
        let manifest = try #require(outcome.moved.first)
        #expect(FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: manifest.quarantinePath).appendingPathComponent("transcript.jsonl").path))
        let manifestFile = URL(fileURLWithPath: manifest.quarantinePath + ".manifest.json")
        let text = try String(contentsOf: manifestFile, encoding: .utf8)
        #expect(text.contains(id))
        #expect(!text.contains("\"header\""), "manifest must not carry transcript contents")
        // The holding directory is not itself an orphan.
        #expect(SessionOrphanInventory.scan(roots: [root], ownership: .init()).entries.isEmpty)
    }

    @Test func changedStorageSinceScanAndStagingBlockTheMove() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let grown = try makeSession(root, transcript: header)
        let staged = try makeSession(root, transcript: header)
        let report = SessionOrphanInventory.scan(roots: [root], ownership: .init())
        try (header + "{\"seq\":1}\n").write(
            to: root.appendingPathComponent(grown).appendingPathComponent("transcript.jsonl"),
            atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".\(staged).restore"), withIntermediateDirectories: true)
        let outcome = SessionOrphanInventory.quarantine(report: report, roots: [root], fresh: .init(), now: Date())
        #expect(outcome.moved.isEmpty)
        #expect(outcome.skipped.count == 2)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(grown).path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(staged).path))
    }

}
