#if os(macOS)
import Foundation
import Testing

@testable import NucleicCore
// The VM engine and its base pipeline (the D4+M3 move): their internal helpers under test.
@testable import HydrangeaWorkspacesDarwin

/// Pins every VM name the app produces, byte for byte, across the C1 D3 seams: the manager now
/// derives its names from an injected `WorkspaceNaming` (the app's is `.nucleic`), and launch-time
/// reconcile deletes every clone it does not recognize, so a single changed byte would delete a
/// user's VM disks. The expectations are the literal shapes the pre-seam statics produced, never
/// re-derived from the naming value under test. Also pins the settings-to-policy mapping, the engine
/// configuration, and that the maintenance conformance forwards to the pipeline's own primitives.
@Suite("MacVM naming golden (C1 D3)")
struct MacVMNamingGoldenTests {
    private static let channels = ["", "-local", "-canary", "-beta", "-rc"]
    private static let sessions = [
        SessionID(rawValue: "ABCDEF12-3456-7890-AAAA-BBBBBBBBBBBB"),
        SessionID(rawValue: "e621e1f8-c36c-495a-93fc-0c247a3e6e5f"),
        SessionID(rawValue: "0123abcd"),
    ]
    private static let shorts = ["abcdef12", "e621e1f8", "0123abcd"]

    private static func scratchRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macvm-golden-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// This build's names: `nucleic-mac-<short>` and `nucleic-lin-<short>` plus the channel suffix.
    @Test func thisBuildsVMNamesAreByteIdentical() {
        let s = ContainerManager.channelSuffix
        #expect(Self.channels.contains(s))
        for (session, short) in zip(Self.sessions, Self.shorts) {
            #expect(MacVMManager.vmName(for: session) == "nucleic-mac-\(short)" + s)
            #expect(MacVMManager.linuxVMName(for: session) == "nucleic-lin-\(short)" + s)
            #expect(WorkspaceNaming.nucleic.owns(MacVMManager.vmName(for: session)))
            #expect(WorkspaceNaming.nucleic.owns(MacVMManager.linuxVMName(for: session)))
        }
    }

    /// The same shapes under every build channel.
    @Test func everyChannelsVMNamesAreByteIdentical() {
        for s in Self.channels {
            let naming = WorkspaceNaming(
                prefix: "nucleic", channelSuffix: s,
                nonReleaseSuffixes: ContainerManager.nonReleaseSuffixes)
            for (session, short) in zip(Self.sessions, Self.shorts) {
                #expect(naming.vm(for: session, os: .macOS) == "nucleic-mac-\(short)" + s)
                #expect(naming.vm(for: session, os: .linux) == "nucleic-lin-\(short)" + s)
            }
        }
    }

    // MARK: - C1 D4

    /// Every path the engine reads under its store, as literals: the layout now comes from the SDK's
    /// `VMStorageLayout`, and a renamed leaf would orphan every clone, base and cached download.
    @Test func engineStoreLayoutIsByteIdentical() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let r = root.path
        #expect(await engine.instancesDir.path == r + "/instances")
        #expect(await engine.builtBaseDir.path == r + "/base")
        #expect(await engine.builtLinuxBaseDir.path == r + "/linux-base")
        #expect(await engine.linuxArtifactsDir.path == r + "/linux-artifacts")
        #expect(await engine.restoreDir.path == r + "/restore")
        #expect(await engine.credentialsDir.path == r + "/credentials")
        #expect(await engine.instanceBundle(for: "nucleic-mac-abcdef12").root.path
            == r + "/instances/nucleic-mac-abcdef12")
        #expect(await engine.instanceBundle(for: "nucleic-lin-abcdef12-beta").root.path
            == r + "/instances/nucleic-lin-abcdef12-beta")

        // The same store through a host's artifacts.
        let artifacts = WorkspaceArtifacts(
            defaultImage: "image", kernel: "kernel", initfs: "initfs",
            storageRoot: root.appendingPathComponent("containers", isDirectory: true),
            vmStorageRoot: root)
        let configuration = MacVMEngine.Configuration.nucleic(artifacts: artifacts)
        #expect(configuration.storageRoot == root)
        #expect(configuration.layout == artifacts.vmLayout)
        #expect(configuration.activityReason == "Nucleic macOS VM running")
    }

}

extension MacVMEngine.Configuration {
    /// A configuration with the app's product values for everything these tests don't set (the
    /// engine's pre-D4+M3 defaults): its settings, branding, package catalog, assets, artifact
    /// credential and base-image host, and its queue prefix unless one is given.
    init(
        storageRoot: URL, policy: @escaping @Sendable () -> WorkspacePolicy,
        guestCredentials: @escaping @Sendable () -> VMGuestCredentials, activityReason: String,
        queueLabelPrefix: String = Self.productQueueLabelPrefix,
        baseImageProvisioner: (@Sendable (MacVMEngine) -> any VMBaseImageProvisioner)? = nil
    ) {
        self.init(
            storageRoot: storageRoot, policy: policy, guestCredentials: guestCredentials,
            activityReason: activityReason, queueLabelPrefix: queueLabelPrefix,
            baseImageProvisioner: baseImageProvisioner, settings: Self.productSettings,
            guestBranding: Self.productGuestBranding,
            baseImageBranding: Self.productBaseImageBranding,
            basePackages: Self.productBasePackages, assetLocator: MacVMEngine.nucleicAssetLocator,
            artifactCredentials: NucleicArtifactCredentials(),
            baseImageHost: { MacVMEngine.nucleicBaseImageHost(engine: $0) })
    }
}
#endif
