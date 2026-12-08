import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// B9 W4 (owner decision 2026-11-08): mirror and staged-standby state share one directory per
/// session (`sessions/<id>/`, a role marker saying which), so a switch is a role flip. The layout
/// before it (`mirrors/<id>`, `staged/<id>`, `mirror-backup/<id>`) moves there once, by rename,
/// idempotently, a line per session, and nothing that cannot move is deleted.
@Suite("Lane session directories: one per session, and the migration to it", .serialized)
struct HydrangeaLaneSessionDirectoriesTests {
    typealias Directories = HydrangeaLaneSessionDirectories

    static func scratch() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-sessions-\(UUID().uuidString)")
            .appendingPathComponent("convergence")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    static func json(_ object: [String: Any], _ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    static func text(_ url: URL) -> String? {
        FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The layout before W4: a staged standby, a mirror with backups, and a kept mirror record.
    static func legacy(_ root: URL) throws {
        let staged = root.appendingPathComponent("staged/s1")
        try json(["treePath": "/elsewhere/s1", "workspaceGeneration": 3],
            staged.appendingPathComponent(Directories.stagingRecordFile))
        try write("{}", staged.appendingPathComponent("lane.json"))
        let mirror = root.appendingPathComponent("mirrors/m1")
        try json(["sessionID": "m1", "projectUUID": UUID().uuidString, "treePath": "/elsewhere/m1"],
            mirror.appendingPathComponent(Directories.mirrorRecordFile))
        try write("{}", mirror.appendingPathComponent("lane.json"))
        try json(["sessionID": "m1", "projectUUID": UUID().uuidString, "treePath": "/elsewhere/old"],
            root.appendingPathComponent("mirrors/m1.kept-1700000000000")
                .appendingPathComponent(Directories.mirrorRecordFile))
        try write("mine\n", root.appendingPathComponent("mirror-backup/m1/1700000000000-4-abcd1234/a.txt"))
    }

    @Test func aDirectoryThatCannotMoveStaysWhereItIsAndIsReported() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let directories = Directories(root: root)
        // A slot already taken: the staged lane's state stays where it is.
        try Self.write("{}", directories.state(named: "y").appendingPathComponent("lane.json"))
        let stagedY = root.appendingPathComponent("staged/y")
        try Self.json(["treePath": "/final/y", "workspaceGeneration": 1],
            stagedY.appendingPathComponent(Directories.stagingRecordFile))

        let migrations = directories.migrate(now: Date())
        let y = try #require(migrations.first { $0.name == "y" })
        #expect(y.moved.isEmpty && y.failed.count == 1)
        #expect(y.line.contains("could not move staged/y"))
        #expect(y.line.contains("already exists") && y.line.hasSuffix("left in place"))
        #expect(Self.exists(stagedY.appendingPathComponent(Directories.stagingRecordFile)))
        // A rename that fails (the sessions root is a file): left in place, with the error.
        let other = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: other.deletingLastPathComponent()) }
        try Self.write("not a directory", other.appendingPathComponent("sessions"))
        try Self.json(["sessionID": "z", "projectUUID": UUID().uuidString, "treePath": "/lanes/z"],
            other.appendingPathComponent("mirrors/z").appendingPathComponent(Directories.mirrorRecordFile))
        let failed = Directories(root: other).migrate(now: Date())
        #expect(failed.map(\.name) == ["z"] && failed[0].moved.isEmpty && failed[0].failed.count == 1)
        #expect(Self.exists(other.appendingPathComponent("mirrors/z")
            .appendingPathComponent(Directories.mirrorRecordFile)))
        // Run again: still there, still reported, nothing deleted.
        #expect(Directories(root: other).migrate(now: Date()).map(\.name) == ["z"])
        #expect(Self.exists(other.appendingPathComponent("mirrors/z")))
    }

}
