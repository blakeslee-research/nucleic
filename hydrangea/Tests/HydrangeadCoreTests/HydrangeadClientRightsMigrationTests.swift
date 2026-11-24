import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Node tenancy T4, owner decision ae: `mesh.view` left `defaultApprovedRights`, and a record the
/// operator approved with no rights named (so `approve` wrote the former default set into
/// `clients.json`) loses `mesh.view` once, when the registry loads a file below version 2. Nothing
/// else changes: legacy and bootstrap records, and any rights the operator named as a different
/// set, keep what they hold; a grant of `mesh.view` made after the migration is kept.
@Suite(.serialized) struct HydrangeadClientRightsMigrationTests {
    typealias Harness = HydrangeadMultiClientTests
    typealias Registry = HydrangeadClientRegistry

    static let former: [ControlClientRight] = [.sessionsOwn, .meshView, .meshDispatch]
    static let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    static func record(
        _ id: String, name: String, uid: UInt32 = 4242, rights: [ControlClientRight],
        decidedBy: String?, state: ControlClientState = .approved
    ) -> HydrangeadClientRecord {
        HydrangeadClientRecord(
            id: id, name: name, uid: uid, gid: uid, state: state, rights: rights, firstSeenAt: epoch,
            lastSeenAt: epoch, decidedBy: decidedBy)
    }

    /// The records of a file written by a daemon from before the change: version 1.
    static var oldFile: Registry.Stored {
        var stored = Registry.Stored()
        stored.version = 1
        stored.operatorBootstrapped = true
        stored.clients = [
            record("c-default", name: "com.example.default", rights: former, decidedBy: "c-operator"),
            record(
                "c-shuffled", name: "com.example.shuffled", rights: [.meshDispatch, .meshView, .sessionsOwn],
                decidedBy: "c-operator"),
            record(
                "c-named", name: "com.example.named", rights: [.sessionsOwn, .meshView],
                decidedBy: "c-operator"),
            record(
                "c-wider", name: "com.example.wider", rights: former + [.sessionsAll],
                decidedBy: "c-operator"),
            record(
                "c-narrow", name: "com.example.narrow", rights: [.sessionsOwn, .meshDispatch],
                decidedBy: "c-operator"),
            record("c-legacy", name: "legacy.script", uid: 1000, rights: former, decidedBy: "legacy"),
            record("c-boot", name: "org.example.operator", uid: 1000, rights: former, decidedBy: "bootstrap"),
            record(
                "c-operator2", name: "org.example.operator2", uid: 1000, rights: Registry.operatorRights,
                decidedBy: "c-boot"),
            record(
                "c-pending", name: "com.example.pending", rights: [.sessionsOwn], decidedBy: nil,
                state: .pending),
        ]
        return stored
    }

    static func write(_ stored: Registry.Stored, to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(stored).write(to: URL(fileURLWithPath: path))
    }

    static func read(_ path: String) throws -> Registry.Stored {
        try JSONDecoder().decode(Registry.Stored.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    static func temporaryFile() -> (path: String, root: String) {
        let root = "/tmp/hyd-mig-\(UUID().uuidString.prefix(8).lowercased())"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return (root + "/clients.json", root)
    }

    static func rights(_ registry: Registry, _ id: String) -> [ControlClientRight]? {
        registry.list().first { $0.clientID == id }?.rights
    }

    @Test("the pure migration drops mesh.view from an operator-approved former default and nothing else")
    func pureMigration() {
        var stored = Self.oldFile
        let changed = Registry.migrate(&stored)
        #expect(Set(changed.map(\.id)) == ["c-default", "c-shuffled"])
        #expect(stored.version == Registry.storedVersion)
        func rights(_ id: String) -> [ControlClientRight]? { stored.clients.first { $0.id == id }?.rights }
        #expect(rights("c-default") == [.sessionsOwn, .meshDispatch])
        #expect(rights("c-shuffled") == [.meshDispatch, .sessionsOwn])
        #expect(rights("c-named") == [.sessionsOwn, .meshView])
        #expect(rights("c-wider") == Self.former + [.sessionsAll])
        #expect(rights("c-narrow") == [.sessionsOwn, .meshDispatch])
        #expect(rights("c-legacy") == Self.former)
        #expect(rights("c-boot") == Self.former)
        #expect(rights("c-operator2") == Registry.operatorRights)
        #expect(rights("c-pending") == [.sessionsOwn])
        // Idempotent: a second run is a no-op, and a file already at the version is left alone.
        let before = stored
        #expect(Registry.migrate(&stored).isEmpty)
        #expect(stored.clients == before.clients)
        var current = Registry.Stored()
        current.clients = [
            Self.record("c-fresh", name: "com.example.fresh", rights: Self.former, decidedBy: "c-operator")
        ]
        #expect(current.version == Registry.storedVersion)
        #expect(Registry.migrate(&current).isEmpty)
        #expect(current.clients[0].rights == Self.former)
    }

    @Test("loading migrates once, persists it, and a second load changes nothing more")
    func loadMigratesOnceAndPersists() throws {
        let (path, root) = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Self.write(Self.oldFile, to: path)

        let first = Registry(path: path, daemonUID: 1000)
        #expect(Self.rights(first, "c-default") == [.sessionsOwn, .meshDispatch])
        #expect(Self.rights(first, "c-shuffled") == [.meshDispatch, .sessionsOwn])
        #expect(Self.rights(first, "c-named") == [.sessionsOwn, .meshView])
        #expect(Self.rights(first, "c-wider") == Self.former + [.sessionsAll])
        #expect(Self.rights(first, "c-legacy") == Self.former)
        #expect(Self.rights(first, "c-boot") == Self.former)
        // A client still holds what it was approved with, besides: the rights read at request time.
        let context = try #require(first.context(of: "c-default"))
        #expect(!context.has(.meshView))
        #expect(context.has(.sessionsOwn) && context.has(.meshDispatch))
        #expect(try #require(first.context(of: "c-boot")).has(.meshView))

        // Written back at the new version, the changed rights in it.
        let onDisk = try Self.read(path)
        #expect(onDisk.version == Registry.storedVersion)
        #expect(onDisk.clients.first { $0.id == "c-default" }?.rights == [.sessionsOwn, .meshDispatch])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))

        // Loading again changes nothing: the file is byte for byte what it was.
        let second = Registry(path: path, daemonUID: 1000)
        #expect(second.list() == first.list())
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
    }

    @Test("a client the operator grants mesh.view by name after the migration keeps it across a reload, even with exactly the former three rights")
    func grantAfterMigrationSurvives() throws {
        let (path, root) = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Self.write(Self.oldFile, to: path)

        let first = Registry(path: path, daemonUID: 1000)
        #expect(Self.rights(first, "c-default") == [.sessionsOwn, .meshDispatch])
        // Re-approved by name with exactly the three former rights: it looks like an old default,
        // but the migration has run and is not run again.
        _ = try first.approve("c-default", rights: Self.former, teamID: nil, by: "c-operator")
        _ = try first.approve("c-narrow", rights: [.sessionsOwn, .meshView], teamID: nil, by: "c-operator")
        #expect(Self.rights(first, "c-default") == Self.former)

        let second = Registry(path: path, daemonUID: 1000)
        #expect(Self.rights(second, "c-default") == Self.former)
        #expect(Self.rights(second, "c-narrow") == [.sessionsOwn, .meshView])
        #expect(try #require(second.context(of: "c-default")).has(.meshView))
        let third = Registry(path: path, daemonUID: 1000)
        #expect(Self.rights(third, "c-default") == Self.former)
    }

    @Test("a missing file starts at the current version and migrates nothing; a program approved with no rights named gets the new default")
    func freshRegistryIsCurrent() throws {
        let (path, root) = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fresh = Registry(path: path, daemonUID: 1000)
        #expect(fresh.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path))
        // A pending client approved with no rights named holds the default, which has no mesh.view.
        let connection = FakeClientConnection()
        let info = try fresh.admit(
            peer: HydrangeadPeerCredentials(uid: 4242, gid: 4242), declared: "com.example.program",
            clientVersion: nil, executable: nil, connection: connection)
        #expect(info.state == .pending)
        let approved = try fresh.approve(info.clientID, rights: nil, teamID: nil, by: "c-operator")
        #expect(approved.rights == [.sessionsOwn, .meshDispatch])
        #expect(try Self.read(path).version == Registry.storedVersion)
        // And it keeps that across a reload.
        #expect(Self.rights(Registry(path: path, daemonUID: 1000), info.clientID) == [.sessionsOwn, .meshDispatch])
    }

    @Test("over the socket: a program approved with the former default before the upgrade is refused the mesh verbs and keeps its other rights; legacy and bootstrap keep mesh.view")
    func refusedOverTheSocketAfterLoad() async throws {
        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(
            atPath: configuration.stateDirectory, withIntermediateDirectories: true)
        let me = Harness.me
        var stored = Registry.Stored()
        stored.version = 1
        stored.operatorBootstrapped = true
        stored.clients = [
            Self.record("c-operator", name: "org.example.operator", uid: me.uid, rights: Registry.operatorRights,
                decidedBy: "bootstrap"),
            Self.record(
                "c-program", name: "com.example.program", uid: Harness.guest.uid, rights: Self.former,
                decidedBy: "c-operator"),
            Self.record(
                "c-named", name: "com.example.named", uid: Harness.guest.uid, rights: [.sessionsOwn, .meshView],
                decidedBy: "c-operator"),
        ]
        try Self.write(
            stored, to: (configuration.stateDirectory as NSString).appendingPathComponent("clients.json"))
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let program = try await Harness.connect(
            configuration, peers, as: Harness.guest, name: "com.example.program")
        defer { program.close() }
        #expect(program.welcome.client?.clientID == "c-program")
        #expect(program.welcome.client?.state == .approved)
        #expect(program.welcome.client?.rights == [.sessionsOwn, .meshDispatch])
        try await HydrangeadMeshViewTests.expectRefusedEverywhere(program, "migrated default")

        let named = try await Harness.connect(
            configuration, peers, as: Harness.guest, name: "com.example.named")
        defer { named.close() }
        #expect(named.welcome.client?.rights == [.sessionsOwn, .meshView])
        try await HydrangeadMeshViewTests.expectNotRefusedByRights(named, "named mesh.view")

        let operatorClient = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.operator")
        defer { operatorClient.close() }
        #expect(operatorClient.welcome.client?.clientID == "c-operator")
        try await HydrangeadMeshViewTests.expectNotRefusedByRights(operatorClient, "bootstrap operator")
        let script = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "hydrangead control")
        defer { script.close() }
        try await HydrangeadMeshViewTests.expectNotRefusedByRights(script, "legacy")
    }
}
