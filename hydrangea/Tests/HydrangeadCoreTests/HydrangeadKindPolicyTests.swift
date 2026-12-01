import Foundation
import HydrangeaNode
import Testing

@testable import HydrangeadCore

/// Tenancy rule T3-21 for the daemon: a `hydrangead` that is a Mac and auto-approves pairings would
/// hand every device it approved to every Mac as a member Mac, so the configuration refuses the two
/// together. Either alone is fine, and so is every other kind with auto-approve (a runner box).
@Suite("hydrangead node kind and inbound pairing policy")
struct HydrangeadKindPolicyTests {
    static func decode(_ json: String) throws -> HydrangeadConfiguration {
        try JSONDecoder().decode(HydrangeadConfiguration.self, from: Data(json.utf8))
    }

    private static func file(kind: String, policy: String) -> String {
        #"{"version":1,"node":{"kind":"\#(kind)","inboundPairingPolicy":"\#(policy)"}}"#
    }

    /// What `String(describing:)` prints for the refusal (the existing `.invalid` case, whose
    /// value text carries the reason).
    private static let refusalText =
        "invalid node.inboundPairingPolicy: \"autoApprove (not allowed with node.kind 'mac': a Mac "
        + "that approves pairings by itself would make every device it approved a member of every "
        + "Mac; change node.inboundPairingPolicy to 'requireApproval' to keep kind mac, or change "
        + "node.kind to 'cloud' or 'headless' to keep auto-approve)\""

    @Test("kind mac with auto-approve is refused, naming both settings and what to change")
    func macWithAutoApproveIsRefused() throws {
        var thrown: HydrangeadConfigurationError?
        do {
            _ = try Self.decode(Self.file(kind: "mac", policy: "autoApprove"))
        } catch let error as HydrangeadConfigurationError {
            thrown = error
        }
        let error = try #require(thrown)
        guard case .invalid(let field, _) = error else {
            Issue.record("expected .invalid, got \(error)")
            return
        }
        #expect(field == "node.inboundPairingPolicy")
        let text = String(describing: error)
        #expect(text == Self.refusalText)
        #expect(text.contains("node.kind"))
        #expect(text.contains("node.inboundPairingPolicy"))
        #expect(text.contains("requireApproval"))
    }

    @Test("the refusal comes out of `load`, which is what the daemon start and --check read")
    func loadRefusesIt() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangead-kind-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("hydrangead.json").path
        try Data(Self.file(kind: "mac", policy: "autoApprove").utf8)
            .write(to: URL(fileURLWithPath: path))

        var thrown: HydrangeadConfigurationError?
        do {
            _ = try HydrangeadConfiguration.load(from: path)
        } catch let error as HydrangeadConfigurationError {
            thrown = error
        }
        #expect(thrown.map { String(describing: $0) } == Self.refusalText)
    }

    @Test("a configuration built in code is refused by `start()` before anything is created")
    func startRefusesACodeBuiltConfiguration() async throws {
        var (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        configuration.node.kind = "mac"
        configuration.node.inboundPairingPolicy = .autoApprove

        let daemon = HydrangeadDaemon(
            configuration: configuration, plugins: HydrangeadPluginRegistry())
        var thrown: HydrangeadConfigurationError?
        do {
            try await daemon.start()
        } catch let error as HydrangeadConfigurationError {
            thrown = error
        }
        #expect(thrown.map { String(describing: $0) } == Self.refusalText)
        #expect(!FileManager.default.fileExists(atPath: configuration.stateDirectory))
        #expect(daemon.startedNode == nil)
    }

    @Test("kind mac with the asking policy is accepted, and so is mac with the policy absent")
    func macThatAsksIsAccepted() throws {
        let asking = try Self.decode(Self.file(kind: "mac", policy: "requireApproval"))
        #expect(asking.node.kind == "mac")
        #expect(asking.node.inboundPairingPolicy == .requireApproval)
        let implicit = try Self.decode(#"{"version":1,"node":{"kind":"mac"}}"#)
        #expect(implicit.node.inboundPairingPolicy == .requireApproval)
    }

    @Test("a runner box (cloud) or a headless daemon may auto-approve",
          arguments: ["cloud", "headless"])
    func otherKindsMayAutoApprove(kind: String) throws {
        let configuration = try Self.decode(Self.file(kind: kind, policy: "autoApprove"))
        #expect(configuration.node.kind == kind)
        #expect(configuration.node.inboundPairingPolicy == .autoApprove)
    }

    @Test("auto-approve alone, with no kind named, is accepted (the default kind is headless)")
    func autoApproveWithTheDefaultKind() throws {
        let configuration = try Self.decode(
            #"{"version":1,"node":{"inboundPairingPolicy":"autoApprove"}}"#)
        #expect(configuration.node.kind == "headless")
        #expect(configuration.node.inboundPairingPolicy == .autoApprove)
    }
}
