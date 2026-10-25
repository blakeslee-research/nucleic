import Foundation
import HydrangeaCore

// Nucleic's answers to the two VM host-data ports (C1 D4 groundwork,
// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3): the live settings the VM engine reads
// (`VMEngineSettings`, over `MacVMSettings`) and the product strings it writes into guests
// (`VMGuestBranding.nucleic`). The engine reads both through `MacVMEngine.Configuration`, so when it
// moves into the SDK (the D4+M3 move) these values stay here unchanged.
//
// Compiled on every platform (it names no engine type), so the Linux NucleicCore build type-checks it.

/// The app's VM settings as the engine reads them: every member is a live `MacVMSettings` read, the
/// same one the engine made directly before.
public struct NucleicVMEngineSettings: VMEngineSettings {
    public init() {}

    public var hardware: VMHardwareSettings {
        VMHardwareSettings(
            cpus: MacVMSettings.vmCPUs, memoryGiB: MacVMSettings.vmMemoryGiB,
            baseDiskGiB: MacVMSettings.baseDiskGiB, defaultCPUs: MacVMSettings.defaultVMCPUs,
            defaultMemoryGiB: MacVMSettings.defaultVMMemoryGiB)
    }

    public var linuxArtifacts: VMLinuxArtifactSources {
        VMLinuxArtifactSources(
            kernelURL: MacVMSettings.linuxKernelURL, initrdURL: MacVMSettings.linuxInitrdURL,
            rootfsURL: MacVMSettings.linuxRootfsURL, rootfsImage: MacVMSettings.linuxRootfsImage,
            modulesManifestURL: MacVMSettings.linuxModulesManifestURL,
            osVersion: MacVMSettings.defaultLinuxOSVersion)
    }

    public var keys: VMEngineSettingKeys { .nucleic }

    public func prebuiltBasePath(for guestOS: WorkspaceGuestOS) -> String? {
        switch guestOS {
        case .macOS: MacVMSettings.basePrebuiltPath
        case .linux: MacVMSettings.linuxBasePrebuiltPath
        }
    }

    public var restoreImagePath: String? { MacVMSettings.restoreImagePath }
    public var restoreImageURL: String? { MacVMSettings.restoreImageURL }
    public func retireRestoreImagePicker() { MacVMSettings.retireRestoreImagePicker() }
    public var linuxBaseBuildDebug: Bool { MacVMSettings.linuxBaseBuildDebug }

    public var baseBuildOptions: MacOSBaseBuildOptions {
        MacOSBaseBuildOptions(
            policyLane: MacVMSettings.policyLane == .mdm ? .mdm : .datastore,
            holdBaseOnMDMFailure: MacVMSettings.holdBaseOnMDMFailure,
            carryForwardAppPaths: MacVMSettings.pendingBaseCarryApps,
            carryForwardPackageIDs: MacVMSettings.pendingBaseCarryPackages)
    }

    public var bundledAppPaths: [String] { MacVMSettings.bundledAppPaths }

    public func recordBaseCarry(apps: [String], packages: [String]) {
        MacVMSettings.setPendingBaseCarry(apps: apps, packages: packages)
    }

    public func clearBaseCarry() { MacVMSettings.clearPendingBaseCarry() }
    public var storedAgentPassword: String? { MacVMSettings.agentPassword }
}

extension VMEngineSettingKeys {
    /// The app's settings keys, as the engine's hints name them.
    public static let nucleic = VMEngineSettingKeys(
        policyLane: MacVMSettings.policyLaneKey,
        holdBaseOnMDMFailure: MacVMSettings.holdBaseOnMDMFailureKey,
        linuxBaseBuildDebug: MacVMSettings.linuxBaseBuildDebugKey,
        linuxRootfsURL: MacVMSettings.linuxRootfsURLKey)
}

extension VMGuestBranding {
    /// The strings every guest, share and marker the app has ever created uses. Each field is a
    /// literal the engine and the base pipeline wrote directly before D4; the shipped guest assets
    /// (`guest/NucleicVMAgent`, `guest/linux-base/provision/`, the provisioner scripts) name the same
    /// bytes, so changing one here would break every existing base. The one deliberate change since
    /// is the macOS guest agent's identity (D4+M3, owner decision 2026-10-23): HydrangeaVMAgent,
    /// `xyz.blakeslee.hydrangea.vmagent`, with its log beside it, shipped with provisioning recipe 21
    /// so every base is rebuilt (and its TCC grants re-keyed) once, and older clones are re-cut.
    public static let nucleic = VMGuestBranding(
        productName: "Nucleic",
        logSubsystem: "com.nucleic",
        fileStem: "nucleic",
        markerPrefix: "NUCLEIC",
        agent: GuestAgent(
            appName: "HydrangeaVMAgent",
            bundleIdentifier: "xyz.blakeslee.hydrangea.vmagent",
            logPath: "/tmp/hydrangea-vmagent.log",
            accountFullName: "Nucleic Agent",
            sudoersFileName: "nucleic-agent"),
        guestPaths: GuestPaths(
            linuxShareRoot: "/mnt/nucleic",
            linuxStateDirectory: "/var/lib/nucleic",
            gitHome: "/tmp/.nucleic-git",
            linuxDesktopUser: "nucleic"),
        shareTags: ShareTags(linuxShare: "nucleicshare", linuxProvision: "nucleicprov"))
}
