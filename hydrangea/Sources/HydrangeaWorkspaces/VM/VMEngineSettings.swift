import Foundation

/// The guest hardware a host's VM settings choose (C1 plan §2.3, D4 groundwork).
public struct VMHardwareSettings: Sendable, Equatable, Codable {
    /// Virtual CPUs a session clone boots with (the user's setting).
    public var cpus: Int
    /// Memory a session clone boots with, in GiB (the user's setting).
    public var memoryGiB: Int
    /// The disk a newly built base is created with, in GiB.
    public var baseDiskGiB: Int
    /// The fixed CPU count of a base install, a Linux provisioning boot and a spec that names none.
    public var defaultCPUs: Int
    /// The fixed memory, in GiB, of a base install, a Linux provisioning boot and a spec that names
    /// none.
    public var defaultMemoryGiB: Int

    public init(cpus: Int, memoryGiB: Int, baseDiskGiB: Int, defaultCPUs: Int, defaultMemoryGiB: Int) {
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.baseDiskGiB = baseDiskGiB
        self.defaultCPUs = defaultCPUs
        self.defaultMemoryGiB = defaultMemoryGiB
    }
}

/// Where a Linux guest base's boot artifacts come from (C1 plan §2.3: `VMBaseImageRef` /
/// `WorkspaceArtifacts`). Strings, as the host stores them: an empty `rootfsURL` means "build the
/// root filesystem from `rootfsImage`".
public struct VMLinuxArtifactSources: Sendable, Equatable, Codable {
    public var kernelURL: String
    public var initrdURL: String
    /// A local or remote root-filesystem tarball; empty to pull ``rootfsImage`` instead.
    public var rootfsURL: String
    /// The OCI reference of the root-filesystem image.
    public var rootfsImage: String
    /// The kernel-module manifest matching ``kernelURL``'s kernel.
    public var modulesManifestURL: String
    /// The OS version a freshly built Linux base records.
    public var osVersion: String

    public init(
        kernelURL: String, initrdURL: String, rootfsURL: String, rootfsImage: String,
        modulesManifestURL: String, osVersion: String
    ) {
        self.kernelURL = kernelURL
        self.initrdURL = initrdURL
        self.rootfsURL = rootfsURL
        self.rootfsImage = rootfsImage
        self.modulesManifestURL = modulesManifestURL
        self.osVersion = osVersion
    }
}

/// The names of the host settings an engine message may tell a person to change ("set <key> to …").
/// Only text: the engine never reads a store by these names.
public struct VMEngineSettingKeys: Sendable, Equatable, Codable {
    /// Chooses the base's policy lane (`MacOSBaseBuildOptions.PolicyLane`).
    public var policyLane: String
    /// Keeps a failed MDM pass's guest running for inspection.
    public var holdBaseOnMDMFailure: String
    /// Turns on the verbose Linux base-build console.
    public var linuxBaseBuildDebug: String
    /// Points the Linux base build at a local root-filesystem tarball.
    public var linuxRootfsURL: String

    public init(
        policyLane: String, holdBaseOnMDMFailure: String, linuxBaseBuildDebug: String,
        linuxRootfsURL: String
    ) {
        self.policyLane = policyLane
        self.holdBaseOnMDMFailure = holdBaseOnMDMFailure
        self.linuxBaseBuildDebug = linuxBaseBuildDebug
        self.linuxRootfsURL = linuxRootfsURL
    }
}

/// The host's live VM settings, as the VM engine and the base pipeline read them (C1 plan §2.3, D4
/// groundwork). Every member is read at the decision that needs it, because a host's settings change
/// while the engine runs; the engine never reads a settings store itself. Hardware, the Linux
/// artifact sources and the key names are required; the rest default to "nothing chosen".
///
/// The guest account is not here: it is ``VMGuestCredentials``, which the engine's configuration
/// supplies. ``storedAgentPassword`` is only the password the host already holds, so a base built
/// before the host generated one can still be primed.
public protocol VMEngineSettings: Sendable {
    var hardware: VMHardwareSettings { get }
    var linuxArtifacts: VMLinuxArtifactSources { get }
    var keys: VMEngineSettingKeys { get }

    /// A base bundle the host supplies for `guestOS` instead of building one, or `nil`.
    func prebuiltBasePath(for guestOS: WorkspaceGuestOS) -> String?
    /// A local `.ipsw` that pins the macOS base's version, or `nil`.
    var restoreImagePath: String? { get }
    /// A remote `.ipsw` that pins the macOS base's version, or `nil`.
    var restoreImageURL: String? { get }
    /// Retire a legacy restore-image choice the host may still hold (read once per build).
    func retireRestoreImagePicker()
    /// Whether the Linux base build boots with a verbose console and keeps its debug markers.
    var linuxBaseBuildDebug: Bool { get }
    /// The switches the next macOS base build runs with, including the carry lists recorded by the
    /// last delete (``recordBaseCarry(apps:packages:)``).
    var baseBuildOptions: MacOSBaseBuildOptions { get }
    /// App bundles copied into every macOS base.
    var bundledAppPaths: [String] { get }
    /// Record a deleted base's apps and packages so its replacement re-installs them.
    func recordBaseCarry(apps: [String], packages: [String])
    /// Forget the carry lists once a replacement base has taken them.
    func clearBaseCarry()
    /// The guest-account password the host already holds, or `nil`.
    var storedAgentPassword: String? { get }
}

extension VMEngineSettings {
    public func prebuiltBasePath(for guestOS: WorkspaceGuestOS) -> String? { nil }
    public var restoreImagePath: String? { nil }
    public var restoreImageURL: String? { nil }
    public func retireRestoreImagePicker() {}
    public var linuxBaseBuildDebug: Bool { false }
    public var baseBuildOptions: MacOSBaseBuildOptions { MacOSBaseBuildOptions() }
    public var bundledAppPaths: [String] { [] }
    public func recordBaseCarry(apps: [String], packages: [String]) {}
    public func clearBaseCarry() {}
    public var storedAgentPassword: String? { nil }
}

/// A fixed ``VMEngineSettings`` value: for a host whose settings do not change while it runs
/// (hydrangead reads its once at start) and for tests. Recording a carry list is a no-op, because a
/// value has nowhere to keep it; a host that deletes and rebuilds bases implements the port itself.
public struct FixedVMEngineSettings: VMEngineSettings, Equatable {
    public var hardware: VMHardwareSettings
    public var linuxArtifacts: VMLinuxArtifactSources
    public var keys: VMEngineSettingKeys
    public var prebuiltBasePaths: [WorkspaceGuestOS: String]
    public var restoreImagePath: String?
    public var restoreImageURL: String?
    public var linuxBaseBuildDebug: Bool
    public var baseBuildOptions: MacOSBaseBuildOptions
    public var bundledAppPaths: [String]
    public var storedAgentPassword: String?

    public init(
        hardware: VMHardwareSettings, linuxArtifacts: VMLinuxArtifactSources,
        keys: VMEngineSettingKeys, prebuiltBasePaths: [WorkspaceGuestOS: String] = [:],
        restoreImagePath: String? = nil, restoreImageURL: String? = nil,
        linuxBaseBuildDebug: Bool = false, baseBuildOptions: MacOSBaseBuildOptions = .init(),
        bundledAppPaths: [String] = [], storedAgentPassword: String? = nil
    ) {
        self.hardware = hardware
        self.linuxArtifacts = linuxArtifacts
        self.keys = keys
        self.prebuiltBasePaths = prebuiltBasePaths
        self.restoreImagePath = restoreImagePath
        self.restoreImageURL = restoreImageURL
        self.linuxBaseBuildDebug = linuxBaseBuildDebug
        self.baseBuildOptions = baseBuildOptions
        self.bundledAppPaths = bundledAppPaths
        self.storedAgentPassword = storedAgentPassword
    }

    public func prebuiltBasePath(for guestOS: WorkspaceGuestOS) -> String? {
        prebuiltBasePaths[guestOS]
    }
}
