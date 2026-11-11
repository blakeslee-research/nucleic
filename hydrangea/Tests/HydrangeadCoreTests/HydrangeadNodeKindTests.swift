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

    @Test func defaultKindIsHeadless() throws {
        let (configuration, root) = try Self.configuration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(configuration.node.kind == "headless")
        #expect(!configuration.node.kindIsExplicit)
        let resolution = HydrangeadNodeKindResolution.resolve(configuration)
        #expect(resolution == HydrangeadNodeKindResolution(kind: "headless", source: .defaulted))
        #expect(!resolution.keptFromExistingIdentity)
        #expect(resolution.checkWarning == nil)
    }

    @Test func explicitCloudKept() throws {
        let (configuration, root) = try Self.configuration(
            #"{"version":1,"node":{"kind":"cloud"}}"#)
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(configuration.node.kindIsExplicit)
        let fresh = HydrangeadNodeKindResolution.resolve(configuration)
        #expect(fresh == HydrangeadNodeKindResolution(kind: "cloud", source: .configured))
        // A configured kind wins over whatever an earlier run recorded.
        try Self.plantKind("headless", configuration)
        try Self.plantIdentity(configuration)
        #expect(HydrangeadNodeKindResolution.resolve(configuration) == fresh)
        let headless = try Self.decode(#"{"version":1,"node":{"kind":"headless"}}"#)
        var pinned = headless
        pinned.stateDirectory = configuration.stateDirectory
        #expect(HydrangeadNodeKindResolution.resolve(pinned)
            == HydrangeadNodeKindResolution(kind: "headless", source: .configured))
    }

    @Test func assigningTheKindInCodeCountsAsConfiguring() {
        var configuration = HydrangeadConfiguration()
        #expect(!configuration.node.kindIsExplicit)
        configuration.node.kind = "cloud"
        #expect(configuration.node.kindIsExplicit)
    }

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

    @Test func theStartLogIsOneLineWhenNothingWasKept() {
        #expect(HydrangeadNodeKindResolution(kind: "headless", source: .defaulted).startLogLines
            == ["hydrangead: node kind headless (default)"])
        #expect(HydrangeadNodeKindResolution(kind: "cloud", source: .configured).startLogLines
            == ["hydrangead: node kind cloud (configured)"])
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

    @Test func aFreshStateDirectoryResolvesHeadlessEvenThoughStartCreatesTheIdentity() async throws {
        let (configuration, root) = try Self.configuration()
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: configuration.nodeStoreRoot)
            try? FileManager.default.removeItem(atPath: root)
        }
        let identity = HydrangeadNodeKindResolution.identityFilePath(
            stateDirectory: configuration.stateDirectory)
        #expect(!FileManager.default.fileExists(atPath: identity))
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        try await daemon.start()
        // The start made the identity, and still advertised the default.
        #expect(FileManager.default.fileExists(atPath: identity))
        #expect(daemon.resolvedNodeKind
            == HydrangeadNodeKindResolution(kind: "headless", source: .defaulted))
        #expect(await daemon.controlStatus().node.kind == "headless")
        let recorded = try String(
            contentsOfFile: HydrangeadNodeKindResolution.kindFilePath(
                stateDirectory: configuration.stateDirectory), encoding: .utf8)
        #expect(recorded == "headless\n")
        #expect(await daemon.check().rendered().contains("kind headless (default)"))
        await daemon.stop()

        // The identity now exists with a record of headless beside it: still the default, and a
        // second start of the same install says the same.
        #expect(HydrangeadNodeKindResolution.resolve(configuration)
            == HydrangeadNodeKindResolution(kind: "headless", source: .defaulted))
        let again = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        try await again.start()
        #expect(again.resolvedNodeKind.kind == "headless")
        #expect(!again.resolvedNodeKind.keptFromExistingIdentity)
        await again.stop()
    }

    @Test func aStartedDaemonKeepsAndRecordsCloudWhenTheRecordSaysCloud() async throws {
        let (configuration, root) = try Self.configuration()
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: configuration.nodeStoreRoot)
            try? FileManager.default.removeItem(atPath: root)
        }
        try Self.plantKind("cloud", configuration)
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        try await daemon.start()
        #expect(daemon.resolvedNodeKind
            == HydrangeadNodeKindResolution(kind: "cloud", source: .keptFromExistingIdentity))
        #expect(await daemon.controlStatus().node.kind == "cloud")
        let report = await daemon.check().rendered()
        #expect(report.contains("kind cloud (kept from existing identity)"))
        #expect(report.contains("set node.kind explicitly"))
        await daemon.stop()
        #expect(try String(
            contentsOfFile: HydrangeadNodeKindResolution.kindFilePath(
                stateDirectory: configuration.stateDirectory), encoding: .utf8) == "cloud\n")
    }

    // MARK: --check

    @Test func checkSaysWhereTheKindCameFrom() async throws {
        let (configuration, root) = try Self.configuration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let cases: [(HydrangeadNodeKindResolution, String, Bool)] = [
            (.init(kind: "headless", source: .defaulted), "kind headless (default)", false),
            (.init(kind: "cloud", source: .configured), "kind cloud (configured)", false),
            (.init(kind: "cloud", source: .keptFromExistingIdentity),
             "kind cloud (kept from existing identity)", true),
        ]
        for (resolution, line, warns) in cases {
            let report = await HydrangeadCheckReport.probe(
                configuration: configuration, path: nil, nodeKind: resolution)
            let text = report.rendered()
            #expect(text.contains(line))
            #expect(text.contains("node.kind is not set") == warns)
        }
    }

    @Test func checkResolvesFromTheStateDirectoryWhenNotTold() async throws {
        let (configuration, root) = try Self.configuration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fresh = await HydrangeadCheckReport.probe(configuration: configuration, path: nil)
        #expect(fresh.rendered().contains("kind headless (default)"))
        try Self.plantIdentity(configuration)
        let existing = await HydrangeadCheckReport.probe(configuration: configuration, path: nil)
        #expect(existing.rendered().contains("kind cloud (kept from existing identity)"))
        #expect(existing.rendered().contains("node.kind is not set"))
        // Nothing was written by looking.
        #expect(!FileManager.default.fileExists(
            atPath: HydrangeadNodeKindResolution.kindFilePath(
                stateDirectory: configuration.stateDirectory)))
    }

    // MARK: Guest pairing through the control socket

    @Test func pairCommandParsesRequest() {
        #expect(HydrangeadGrantList.parse("mesh.view,mesh.dispatch")
            == .success([.meshView, .meshDispatch]))
        // Spaces around names are ignored and repeats collapse, in first-seen order.
        #expect(HydrangeadGrantList.parse(" mesh.runner , mesh.view,mesh.runner")
            == .success([.meshRunner, .meshView]))
        #expect(HydrangeadGrantList.parse("credentials.receive") == .success([.credentialsReceive]))
        guard case .failure(let unknown) = HydrangeadGrantList.parse("mesh.view,mesh.teleport") else {
            Issue.record("an unknown grant name must be refused")
            return
        }
        #expect(unknown.message.contains("mesh.teleport"))
        #expect(unknown.message.contains("mesh.view, mesh.dispatch, mesh.runner, credentials.receive"))
        for empty in ["", "mesh.view,", ",mesh.view", "mesh.view,,mesh.runner"] {
            guard case .failure(let invalid) = HydrangeadGrantList.parse(empty) else {
                Issue.record("\"\(empty)\" must be refused")
                continue
            }
            #expect(invalid.message.contains("empty grant name"))
        }
    }

    @Test func pairingJoinPassesRequestedGrants() {
        let guest = HydrangeadJoinPlan(requestedGrants: [.meshView, .meshDispatch])
        #expect(guest.requestedGrants == [.meshView, .meshDispatch])
        #expect(guest.requireGuestHolder)
        // No grants, or an empty list, is the ordinary join: nothing sent, no guest-holder test.
        for none in [nil, []] as [[DeviceGrant]?] {
            let plain = HydrangeadJoinPlan(requestedGrants: none)
            #expect(plain.requestedGrants == nil)
            #expect(!plain.requireGuestHolder)
        }
        // The control body the plan is built from.
        let join = ControlPairingJoin(code: "c", requestedGrants: [.meshView])
        #expect(HydrangeadJoinPlan(requestedGrants: join.requestedGrants).requestedGrants == [.meshView])
    }

    @Test func aHostThatCannotHoldGuestsIsPairingFailedWithTheOperatorsMessage() {
        let refused = HydrangeadJoinPlan.controlError(for: PeerPairError.hostCannotHoldGuests)
        #expect(refused.code == .pairingFailed)
        #expect(refused.message
            == "host does not support guests (update it to a build with canHoldGuests)")
        // The other failures keep their existing codes.
        #expect(HydrangeadJoinPlan.controlError(for: PeerPairError.invalidCode).code == .pairingFailed)
        #expect(HydrangeadJoinPlan.controlError(for: HydrangeaRemoteRequestError.meshOffline).code
            == .nodeUnavailable)
    }

    @Test func theControlBodiesShowKindTrustAndGrants() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let ask = HydrangeaInboundPairingRequest(
            requestID: UUID(), deviceID: "d", label: "box", requestedAt: at, deadline: at,
            kind: .headless, requestedGrants: [.meshView])
        let shown = ControlPairingRequest(ask)
        #expect(shown.kind == .headless)
        #expect(shown.requestedGrants == [.meshView])
        let plain = ControlPairingRequest(HydrangeaInboundPairingRequest(
            requestID: UUID(), deviceID: "d", label: "box", requestedAt: at, deadline: at))
        #expect(plain.kind == .mac)
        #expect(plain.requestedGrants == nil)

        func device(trust: DeviceTrust?) -> HydrangeaPairedDevice {
            HydrangeaPairedDevice(
                deviceID: "d", label: "box", staticPublicKey: Data(repeating: 1, count: 32),
                scope: .view, pairedAt: at, kind: .headless,
                capabilities: PeerCapabilities(canHost: false, canRunAgents: false),
                wireObservation: nil, trust: trust)
        }
        let guest = ControlPairedDevice(device(trust: .guest))
        #expect(guest.trust == .guest)
        #expect(guest.grants == nil)  // a guest still waiting for its grant
        let member = ControlPairedDevice(device(trust: nil))
        #expect(member.trust == nil)
        #expect(member.grants == nil)
    }
}
