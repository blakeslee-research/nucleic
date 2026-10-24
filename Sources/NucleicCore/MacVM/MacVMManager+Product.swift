// Nucleic's values for the VM policy actor and the generic VM engine (C1 D3,
// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3): the session VM names, the settings-backed
// construction shims (over `NucleicWorkspaceHost`, D5), the storage root, the App Nap reason and the
// logger. MacVMManager.swift and the
// generic half of MacVMEngine.swift read none of these directly — they take a `WorkspaceNaming`, a
// policy, a delegate and an engine configuration — so moving them into the SDK (D4) is a rename, and
// this file stays in the app. The base-image pipeline's product inputs are M2's.
//
// Compiled only where MacVMManager.swift and MacVMEngine.swift are (Package.swift excludes both on
// Linux and Windows, where LinuxSupport.swift's stub keeps its own statics).
#if os(macOS)
import Foundation
import HydrangeaCore
import os

/// Engine diagnostics (`log stream --predicate 'subsystem == "com.nucleic" && category == "macvm"'`).
/// Suspend-to-disk save/restore failures MUST land here: both degrade silently by design (save falls
/// back to a RAM-pause, restore falls back to a cold boot), so without a log record a discarded
/// saved state is indistinguishable from a resume that never ran.
let macvmLog = Logger(subsystem: "com.nucleic", category: "macvm")

extension MacVMEngine.Configuration {
    /// The app's VZ queue-label prefix (C1 D4/D6): every guest's serial queue is
    /// `xyz.blakeslee.nucleic.macvm.<label>`, the label every earlier build used, so a sample or a
    /// crash report still names the queue the same way. The configuration's default.
    public static let productQueueLabelPrefix = "xyz.blakeslee.nucleic.macvm."

    /// The app's live VM settings (C1 D4 groundwork), the configuration's default: every read is the
    /// `MacVMSettings` read the engine made directly before.
    public static var productSettings: any VMEngineSettings { NucleicVMEngineSettings() }

    /// The app's guest strings (C1 D4 groundwork), the configuration's default.
    public static let productGuestBranding = VMGuestBranding.nucleic

    /// The app's base-image strings (``MacVMEngine/baseImageBranding``), the configuration's default.
    public static let productBaseImageBranding = MacVMEngine.baseImageBranding

    /// Settings → "Common packages": the catalog's installable entries, the configuration's default.
    public static let productBasePackages: @Sendable () -> [MacOSBasePackage] = {
        MacVMPackage.catalog.compactMap { package in
            guard package.isInstallable, let script = package.installScript else { return nil }
            return MacOSBasePackage(id: package.id, name: package.name, installScript: script)
        }
    }

    /// The app's engine configuration: clones under `storageRoot`, the host's settings-backed policy
    /// (C1 D5; the same ``MacVMSettings/workspacePolicy()`` as before) and the guest account (both
    /// read live), the App Nap reason the app has always used, and (D6) the app's queue-label prefix
    /// and base port (``NucleicVMBaseImageProvisioner``).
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
            baseImageBranding: productBaseImageBranding, basePackages: productBasePackages)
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
    /// The app's VZ queue-label prefix (C1 D4), the instance initializer's default for the base
    /// pipeline's instances until M3 threads the configuration's through them; the same bytes as
    /// ``MacVMEngine/Configuration/productQueueLabelPrefix``.
    static let productQueueLabelPrefix = MacVMEngine.Configuration.productQueueLabelPrefix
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
