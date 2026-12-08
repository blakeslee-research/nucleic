import Foundation
import HydrangeaCore
import HydrangeaMesh
import HydrangeaNode
import HydrangeaProtocol
import HydrangeadControl
import Testing

@testable import HydrangeadCore

/// Node tenancy wave T2, the daemon's side: the default kind is `headless`, an install that
/// already has an identity and no `node.kind` keeps `cloud` (the sticky kind), `--check` says
/// which, and a control `pairingJoin` carries the grants it asks for.
@Suite("hydrangead node kind and guest pairing", .serialized)
struct HydrangeadNodeKindTests {
    static func decode(_ json: String) throws -> HydrangeadConfiguration {
        try JSONDecoder().decode(HydrangeadConfiguration.self, from: Data(json.utf8))
    }

    /// A configuration over a state directory that exists only for this test.
    static func configuration(_ json: String = #"{"version":1}"#) throws
        -> (HydrangeadConfiguration, String)
    {
        let root = "/tmp/hyd-kind-\(UUID().uuidString.prefix(8).lowercased())"
        var configuration = try decode(json)
        configuration.stateDirectory = root + "/state"
        configuration.runtimeDirectory = root + "/run"
        configuration.workdir = root + "/work"
        configuration.hostName = "test-host"
        configuration.naming = .init(prefix: "hydtest")
        try FileManager.default.createDirectory(
            atPath: configuration.stateDirectory, withIntermediateDirectories: true)
        return (configuration, root)
    }

    /// What an earlier build left: the identity secret, with no `node-kind` beside it.
    static func plantIdentity(_ configuration: HydrangeadConfiguration) throws {
        let path = HydrangeadNodeKindResolution.identityFilePath(
            stateDirectory: configuration.stateDirectory)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 32).write(to: URL(fileURLWithPath: path))
    }

    static func plantKind(_ kind: String, _ configuration: HydrangeadConfiguration) throws {
        try Data((kind + "\n").utf8).write(
            to: URL(fileURLWithPath: HydrangeadNodeKindResolution.kindFilePath(
                stateDirectory: configuration.stateDirectory)))
    }

    // MARK: The default and the sticky rule

    @Test func stickyCloudKeptForExistingIdentity() throws {
        // No record yet, an identity from before the record existed: cloud, kept.
        var (configuration, root) = try Self.configuration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Self.plantIdentity(configuration)
        let kept = HydrangeadNodeKindResolution.resolve(configuration)
        #expect(kept == HydrangeadNodeKindResolution(
            kind: "cloud", source: .keptFromExistingIdentity))
        #expect(kept.keptFromExistingIdentity)
        #expect(kept.startLogLines == [
            "hydrangead: node kind cloud (kept from existing identity)",
            "hydrangead: node.kind absent; keeping cloud from an existing identity "
                + "(set node.kind explicitly)",
        ])
        #expect(kept.checkWarning?.contains("set node.kind explicitly") == true)

        // A record of cloud keeps it (even if the identity were somehow gone).
        configuration.stateDirectory = root + "/other-state"
        try FileManager.default.createDirectory(
            atPath: configuration.stateDirectory, withIntermediateDirectories: true)
        try Self.plantKind("cloud", configuration)
        #expect(HydrangeadNodeKindResolution.resolve(configuration) == kept)

        // A record of headless wins over an identity: the daemon advertised headless before.
        try Self.plantKind("headless", configuration)
        try Self.plantIdentity(configuration)
        #expect(HydrangeadNodeKindResolution.resolve(configuration)
            == HydrangeadNodeKindResolution(kind: "headless", source: .defaulted))
    }

    @Test func theKindRecordIsAtomicAndOwnerOnly() throws {
        let (configuration, root) = try Self.configuration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = HydrangeadNodeKindResolution.kindFilePath(stateDirectory: configuration.stateDirectory)
        try HydrangeadNodeKindResolution(kind: "headless", source: .defaulted)
            .record(stateDirectory: configuration.stateDirectory)
        try HydrangeadNodeKindResolution(kind: "cloud", source: .configured)
            .record(stateDirectory: configuration.stateDirectory)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "cloud\n")
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o600)
        // No temporary file is left beside it.
        let names = try FileManager.default.contentsOfDirectory(atPath: configuration.stateDirectory)
        #expect(names.filter { $0.hasPrefix("node-kind") } == ["node-kind"])
    }

    // MARK: At start

    // MARK: --check

    // MARK: Guest pairing through the control socket
}
