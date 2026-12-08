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

    static func write(_ stored: Registry.Stored, to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(stored).write(to: URL(fileURLWithPath: path))
    }

    static func read(_ path: String) throws -> Registry.Stored {
        try JSONDecoder().decode(Registry.Stored.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    static func rights(_ registry: Registry, _ id: String) -> [ControlClientRight]? {
        registry.list().first { $0.clientID == id }?.rights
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
