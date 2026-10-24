// Nucleic's values for the VM policy actor and the generic VM engine (C1 D3,
// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3): the session VM names, the settings-backed
// construction shims (over `NucleicWorkspaceHost`, D5), the storage root, the App Nap reason, and
// (D4+M3) every product value the engine's configuration requires: the queue prefix, the settings,
// the guest and base-image branding, the package catalog, the host assets, the artifact credential
// and the base-image host port. MacVMManager.swift and MacVMEngine.swift read none of these
// directly — they take a `WorkspaceNaming`, a policy, a delegate and an engine configuration — so
// this file stays in the app when the engine moves into the SDK.
//
// Compiled only where MacVMManager.swift and MacVMEngine.swift are (Package.swift excludes both on
// Linux and Windows, where LinuxSupport.swift's stub keeps its own statics).
#if os(macOS)
import Foundation
import HydrangeaCore
#if arch(arm64)
import Virtualization
#endif

/// The base port over the engine, under its pre-move name (the SDK names it for the engine it
/// resolves through, `VZBaseImageProvisioner`).
public typealias NucleicVMBaseImageProvisioner = VZBaseImageProvisioner

extension MacVMEngine.Configuration {
    /// The app's VZ queue-label prefix (C1 D4/D6): every guest's serial queue is
    /// `xyz.blakeslee.nucleic.macvm.<label>`, the label every earlier build used, so a sample or a
    /// crash report still names the queue the same way.
    public static let productQueueLabelPrefix = "xyz.blakeslee.nucleic.macvm."

    /// The app's live VM settings (C1 D4 groundwork): every read is the `MacVMSettings` read the
    /// engine made directly before.
    public static var productSettings: any VMEngineSettings { NucleicVMEngineSettings() }

    /// The app's guest strings (C1 D4 groundwork).
    public static let productGuestBranding = VMGuestBranding.nucleic

    /// The app's base-image strings (``MacVMEngine/baseImageBranding``).
    public static let productBaseImageBranding = MacVMEngine.baseImageBranding

    /// Settings → "Common packages": the catalog's installable entries.
    public static let productBasePackages: @Sendable () -> [MacOSBasePackage] = {
        MacVMPackage.catalog.compactMap { package in
            guard package.isInstallable, let script = package.installScript else { return nil }
            return MacOSBasePackage(id: package.id, name: package.name, installScript: script)
        }
    }

    /// The app's engine configuration: clones under `storageRoot`, the host's settings-backed policy
    /// (C1 D5; the same ``MacVMSettings/workspacePolicy()`` as before) and the guest account (both
    /// read live), the App Nap reason the app has always used, (D6) the app's queue-label prefix and
    /// base port (``NucleicVMBaseImageProvisioner``), and (D4+M3) the app's settings, branding,
    /// package catalog, bundled assets, artifact credential and base-image host.
    public static func nucleic(
        storageRoot: URL, host: NucleicWorkspaceHost = NucleicWorkspaceHost()
    ) -> MacVMEngine.Configuration {
        MacVMEngine.Configuration(
            storageRoot: storageRoot, policy: host.policyProvider,
            guestCredentials: { MacVMSettings.guestCredentials() },
            activityReason: "Nucleic macOS VM running",
            queueLabelPrefix: productQueueLabelPrefix,
            baseImageProvisioner: { NucleicVMBaseImageProvisioner(engine: $0) },
            settings: productSettings, guestBranding: productGuestBranding,
            baseImageBranding: productBaseImageBranding, basePackages: productBasePackages,
            assetLocator: MacVMEngine.nucleicAssetLocator,
            artifactCredentials: NucleicArtifactCredentials(),
            baseImageHost: { MacVMEngine.nucleicBaseImageHost(engine: $0) })
    }

    /// The app's engine configuration over a host's artifacts (C1 D4): the VM store is
    /// ``WorkspaceArtifacts/vmStorageRoot``, laid out by its ``WorkspaceArtifacts/vmLayout``.
    public static func nucleic(
        artifacts: WorkspaceArtifacts, host: NucleicWorkspaceHost = NucleicWorkspaceHost()
    ) -> MacVMEngine.Configuration {
        nucleic(storageRoot: artifacts.vmStorageRoot, host: host)
    }
}

#if arch(arm64)
extension MacVMInstance {
    /// The app's VZ queue-label prefix (C1 D4); the same bytes as
    /// ``MacVMEngine/Configuration/productQueueLabelPrefix``.
    static let productQueueLabelPrefix = MacVMEngine.Configuration.productQueueLabelPrefix
}

extension MacVMEngine {
    /// ``makeConfiguration(bundle:os:cpus:memoryGiB:mac:mounts:guest:)`` with the app's guest
    /// branding (the call shape `macvm-spike` and the tests use).
    public nonisolated static func makeConfiguration(
        bundle: MacVMBundle, os: GuestOS = .macOS, cpus: Int, memoryGiB: Int, mac: String,
        mounts: [MacVMSpec.Mount]
    ) throws -> VZVirtualMachineConfiguration {
        try makeConfiguration(
            bundle: bundle, os: os, cpus: cpus, memoryGiB: memoryGiB, mac: mac, mounts: mounts,
            guest: .nucleic)
    }
}
#endif

extension MacVMEngine {
    /// The MDM bring-up's error taxonomy under its pre-move name (C1 D4+M3; renamed because the SDK
    /// may not spell the product's orchestration vocabulary).
    public typealias MDMOrchestrationError = MDMBringUpError

    /// The app's engine (unchanged call sites: the app entry, headless, `macvm-spike`, tests). A
    /// `nil` root uses ``defaultStorageRoot()``.
    public init(storageRoot: URL? = nil) {
        self.init(configuration: .nucleic(storageRoot: storageRoot ?? Self.defaultStorageRoot()))
    }

    /// `~/Library/Application Support/Nucleic/macvms`, the store every earlier build used.
    static func defaultStorageRoot() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Nucleic/macvms", isDirectory: true)
    }
}

extension MacVMManager {
    /// The app's manager built by a fresh ``NucleicWorkspaceHost`` (C1 D5): Nucleic's naming, the
    /// settings-backed policy read live, and a host delegate on which `AppStore` binds the eviction
    /// ranking once it exists (``workspaceHostDelegate``). For call sites that build no host
    /// themselves (tests, `macvm-spike`); the app, headless and hostd build through their host.
    public init(engine: MacVMEngine = MacVMEngine()) {
        let host = NucleicWorkspaceHost()
        self.init(
            engine: engine, naming: host.naming, policy: host.policyProvider,
            delegate: host.hostDelegate)
    }

    // MARK: - Names (app shims over `WorkspaceNaming.nucleic`)

    /// Stable macOS-VM name for a session — the `nucleic-mac-<short>` sibling of a container's
    /// `nucleic-<short>`. Lowercased (matches the container/disk-GC convention) and carrying the same
    /// per-channel suffix as containers so several installed Nucleic builds don't collide on the shared
    /// on-disk clone store.
    public nonisolated static func vmName(for session: SessionID) -> String {
        WorkspaceNaming.nucleic.vm(for: session, os: .macOS)
    }

    /// Stable **Linux**-VM name for a session — the `nucleic-lin-<short>` sibling of ``vmName(for:)``.
    /// A distinct prefix so a session's Linux and macOS clones never collide on the shared clone store.
    public nonisolated static func linuxVMName(for session: SessionID) -> String {
        WorkspaceNaming.nucleic.vm(for: session, os: .linux)
    }
}
#endif
