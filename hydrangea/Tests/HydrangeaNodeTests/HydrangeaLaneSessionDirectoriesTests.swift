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

    @Test func bothOldLayoutsMoveIntoOneDirectoryPerSessionWithTheirRoles() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try Self.legacy(root)
        let directories = Directories(root: root)

        let migrations = directories.migrate(now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(migrations.map(\.name) == ["m1", "m1.kept-1700000000000", "s1"])
        #expect(migrations.allSatisfy { $0.failed.isEmpty && !$0.moved.isEmpty })
        // One line per session, naming what moved.
        let m1 = try #require(migrations.first { $0.name == "m1" })
        #expect(m1.moved.count == 2)
        #expect(m1.line.contains("mirrors/m1 -> sessions/m1/state"))
        #expect(m1.line.contains("mirror-backup/m1 -> sessions/m1/backups"))

        let s1 = directories.state(named: "s1")
        #expect(Self.exists(s1.appendingPathComponent(Directories.stagingRecordFile)))
        #expect(Self.exists(s1.appendingPathComponent("lane.json")))
        #expect(Directories.role(atState: s1) == .standby)
        #expect(Self.exists(s1.appendingPathComponent(Directories.roleFile)))
        let mirror = directories.state(named: "m1")
        #expect(Directories.role(atState: mirror) == .mirror)
        #expect(Self.text(directories.backups(named: "m1")
            .appendingPathComponent("1700000000000-4-abcd1234/a.txt")) == "mine\n")
        #expect(Directories.role(atState: directories.state(named: "m1.kept-1700000000000")) == .mirror)
        // The old roots are gone, emptied by the moves.
        for old in ["staged", "mirrors", "mirror-backup"] {
            #expect(!Self.exists(root.appendingPathComponent(old)))
        }
        // Readers by role see only their own.
        #expect(directories.states(.mirror).map(\.name) == ["m1", "m1.kept-1700000000000"])
        #expect(directories.states(.standby).map(\.name) == ["s1"])
        #expect(Directories.session(atState: directories.state(named: "m1.kept-1700000000000"))
            == SessionID(rawValue: "m1"))
    }

    @Test func theMigrationIsIdempotent() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try Self.legacy(root)
        let directories = Directories(root: root)
        #expect(!directories.migrate(now: Date()).isEmpty)
        let before = try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
        #expect(directories.migrate(now: Date()).isEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted() == before)
    }

    @Test func aMirrorAndAStagedLaneOfOneSessionBothSurviveTheStagedOneTakingTheSlot() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try Self.json(["treePath": "/final/x", "workspaceGeneration": 1],
            root.appendingPathComponent("staged/x").appendingPathComponent(Directories.stagingRecordFile))
        try Self.json(["sessionID": "x", "projectUUID": UUID().uuidString, "treePath": "/lanes/x"],
            root.appendingPathComponent("mirrors/x").appendingPathComponent(Directories.mirrorRecordFile))
        let directories = Directories(root: root)

        let migrations = directories.migrate(now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(migrations.flatMap(\.failed).isEmpty)
        #expect(Directories.role(atState: directories.state(named: "x")) == .standby)
        let kept = try #require(directories.states(.mirror).first)
        #expect(kept.name == "x.kept-1800000000000")
        #expect(Self.exists(kept.state.appendingPathComponent(Directories.mirrorRecordFile)))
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

    @Test func aTreeInsideAMovedStateKeepsItsRecordAndItsGitLink() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let old = root.appendingPathComponent("mirrors/t")
        let admin = root.deletingLastPathComponent().appendingPathComponent("repo/.git/worktrees/t")
        try Self.write("\(old.path)/tree/.git\n", admin.appendingPathComponent("gitdir"))
        try Self.write("gitdir: \(admin.path)\n", old.appendingPathComponent("tree/.git"))
        try Self.write("x\n", old.appendingPathComponent("tree/README.md"))
        try Self.json(["sessionID": "t", "projectUUID": UUID().uuidString,
            "treePath": old.appendingPathComponent("tree").path],
            old.appendingPathComponent(Directories.mirrorRecordFile))
        let directories = Directories(root: root)

        _ = directories.migrate(now: Date())
        let state = directories.state(named: "t")
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf:
            state.appendingPathComponent(Directories.mirrorRecordFile))) as? [String: Any]
        #expect(record?["treePath"] as? String == state.appendingPathComponent("tree").standardizedFileURL.path)
        #expect(Self.text(admin.appendingPathComponent("gitdir"))
            == state.appendingPathComponent("tree/.git").standardizedFileURL.path + "\n")
        #expect(Self.text(state.appendingPathComponent("tree/README.md")) == "x\n")
    }

    @Test func theRoleMarkerDecidesWhoReadsADirectory() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let directories = Directories(root: root)
        let state = directories.state(SessionID(rawValue: "r"))
        try Self.json(["sessionID": "r", "projectUUID": UUID().uuidString, "treePath": "/t"],
            state.appendingPathComponent(Directories.mirrorRecordFile))
        // Unmarked, one record: inferred.
        #expect(Directories.role(atState: state) == .mirror)
        // Both records, unmarked: neither reader trusts it.
        try Self.json(["treePath": "/t", "workspaceGeneration": 1],
            state.appendingPathComponent(Directories.stagingRecordFile))
        #expect(Directories.role(atState: state) == nil)
        #expect(directories.states(.mirror).isEmpty && directories.states(.standby).isEmpty)
        // Marked: a flip, no move.
        Directories.writeRole(.standby, atState: state)
        #expect(directories.states(.standby).map(\.state.standardizedFileURL.path)
            == [state.standardizedFileURL.path])
        Directories.writeRole(.mirror, atState: state)
        #expect(directories.states(.mirror).count == 1 && directories.states(.standby).isEmpty)
        #expect(Directories.name(ofState: state) == "r")
        #expect(directories.keptState(SessionID(rawValue: "r"), at: Date(timeIntervalSince1970: 1))
            .deletingLastPathComponent().lastPathComponent == "r.kept-1000")
    }

    @Test func heldBackupsAreLeftOutOfThePoolUntilReleased() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let directories = Directories(root: root)
        let session = SessionID(rawValue: "h")
        let old = "1700000000000-1-aaaaaaaa"
        let new = "1800000000000-2-bbbbbbbb"
        for call in [old, new] {
            try Self.write("v\n", directories.backups(session).appendingPathComponent("\(call)/a.txt"))
        }
        #expect(directories.backupCalls().allSatisfy { !$0.held })
        let hold = HydrangeaLaneBackupHold(
            reason: "uncommitted work of this Mac's former session",
            since: Date(timeIntervalSince1970: 1_750_000_000),
            through: Date(timeIntervalSince1970: 1_750_000_000), formerOwnerDeviceID: "atlas")
        #expect(directories.holdBackups(session, hold))
        #expect(directories.backupHold(session) == hold)
        let calls = directories.backupCalls()
        #expect(calls.map(\.call.lastPathComponent) == [old, new])
        #expect(calls.map(\.held) == [true, false])
        // Every backup, with no `through`.
        #expect(directories.holdBackups(session, HydrangeaLaneBackupHold(reason: "all", since: Date())))
        #expect(directories.backupCalls().allSatisfy { $0.held })
        // A hold keeps its directory from being emptied away.
        for call in [old, new] {
            try FileManager.default.removeItem(at: directories.backups(session).appendingPathComponent(call))
        }
        directories.removeEmptyDirectories()
        #expect(Self.exists(directories.backups(session).appendingPathComponent(Directories.holdFile)))
        directories.releaseBackups(session)
        directories.removeEmptyDirectories()
        #expect(!Self.exists(directories.directory(session)))
    }

    @Test func theLanesMigrateOnceAndLogALinePerSession() async throws {
        let mesh = try await HydrangeaLaneMirrorTests.Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        let root = mesh.mirrorRoot
        let tree = URL(fileURLWithPath: mesh.path("mirror-base/beta-lead"))
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try Self.json(["treePath": tree.standardizedFileURL.path, "workspaceGeneration": 1],
            root.appendingPathComponent("staged/beta-lead")
                .appendingPathComponent(Directories.stagingRecordFile))
        // Before the lanes run, the sweepers' query reads the old layout too.
        #expect(HydrangeaNodeLanes.recordedTreeOwner(tree.path, root: root) == SessionID(rawValue: "beta-lead"))

        let fresh = HydrangeaNodeLanes(environment: mesh.services.environment)
        await fresh.migrateSessionDirectories()
        await fresh.migrateSessionDirectories()
        let lines = mesh.mirrorLog.starting("lanes: session state beta-lead: ")
        #expect(lines == ["lanes: session state beta-lead: moved staged/beta-lead -> sessions/beta-lead/state"])
        #expect(Directories.role(atState: Directories(root: root).state(named: "beta-lead")) == .standby)
        #expect(HydrangeaNodeLanes.recordedTreeOwner(tree.path, root: root) == SessionID(rawValue: "beta-lead"))
    }
}
