import Foundation
import HydrangeaWorkspaces
import Testing

/// The VM host-data ports D4's groundwork added: the guest branding's derived names (each one is a
/// byte a guest script or launch agent depends on, so they are pinned as literals over a neutral
/// value) and the settings port's defaults and fixed value.
@Suite("Workspace VM host data (D4)")
struct WorkspaceVMHostDataTests {
    private static let branding = VMGuestBranding(
        productName: "Acme", logSubsystem: "com.acme", fileStem: "acme", markerPrefix: "ACME",
        agent: .init(
            appName: "AcmeVMAgent", bundleIdentifier: "com.acme.vmagent",
            logPath: "/tmp/acme-vmagent.log", accountFullName: "Acme Agent",
            sudoersFileName: "acme-agent"),
        guestPaths: .init(
            linuxShareRoot: "/mnt/acme", linuxStateDirectory: "/var/lib/acme",
            gitHome: "/tmp/.acme-git", linuxDesktopUser: "acme"),
        shareTags: .init(linuxShare: "acmeshare", linuxProvision: "acmeprov"))

    private static let hardware = VMHardwareSettings(
        cpus: 6, memoryGiB: 12, baseDiskGiB: 64, defaultCPUs: 4, defaultMemoryGiB: 8)
    private static let linux = VMLinuxArtifactSources(
        kernelURL: "https://example.test/Image", initrdURL: "https://example.test/initrd",
        rootfsURL: "", rootfsImage: "registry.example.test/rootfs:1",
        modulesManifestURL: "https://example.test/modules.manifest", osVersion: "1.0")
    private static let keys = VMEngineSettingKeys(
        policyLane: "acme.vm.policyLane", holdBaseOnMDMFailure: "acme.vm.hold",
        linuxBaseBuildDebug: "acme.vm.debug", linuxRootfsURL: "acme.vm.rootfsURL")

    @Test("the agent's guest paths derive from its app name and bundle identifier")
    func agentPathsDerive() {
        let agent = Self.branding.agent
        #expect(agent.appBundleName == "AcmeVMAgent.app")
        #expect(agent.installedAppPath == "/Applications/AcmeVMAgent.app")
        #expect(agent.executablePath == "/Applications/AcmeVMAgent.app/Contents/MacOS/AcmeVMAgent")
        #expect(agent.launchAgentPlistName == "com.acme.vmagent.plist")
        #expect(agent.launchAgentPlistPath == "/Library/LaunchAgents/com.acme.vmagent.plist")
    }

    @Test("generated names and markers take the stem and the prefix")
    func stemAndPrefixDerive() {
        let b = Self.branding
        #expect(b.fileName("bootstrap.sh") == "acme-bootstrap.sh")
        #expect(b.fileName("mdm-trust-admin.plist") == "acme-mdm-trust-admin.plist")
        #expect(b.macOSMountTag(index: 0) == "acme-mount-0")
        #expect(b.macOSMountTag(index: 11) == "acme-mount-11")
        #expect(b.provisionShareName == "acme-provision")
        #expect(b.provisionMountPoint == "/Volumes/acme-provision")
        #expect(b.marker("READY_EXEC") == "ACME_READY_EXEC")
        #expect(b.marker("AGENT_USER") == "ACME_AGENT_USER")
    }

    @Test("the branding round-trips through JSON unchanged")
    func brandingCodable() throws {
        let data = try JSONEncoder().encode(Self.branding)
        #expect(try JSONDecoder().decode(VMGuestBranding.self, from: data) == Self.branding)
    }

    /// A host that implements only the required members: nothing chosen, nothing recorded.
    private struct MinimalSettings: VMEngineSettings {
        var hardware: VMHardwareSettings { WorkspaceVMHostDataTests.hardware }
        var linuxArtifacts: VMLinuxArtifactSources { WorkspaceVMHostDataTests.linux }
        var keys: VMEngineSettingKeys { WorkspaceVMHostDataTests.keys }
    }

    @Test("the settings port's optional members default to nothing chosen")
    func settingsDefaults() {
        let settings = MinimalSettings()
        for os in WorkspaceGuestOS.allCases { #expect(settings.prebuiltBasePath(for: os) == nil) }
        #expect(settings.restoreImagePath == nil)
        #expect(settings.restoreImageURL == nil)
        #expect(!settings.linuxBaseBuildDebug)
        #expect(settings.baseBuildOptions == MacOSBaseBuildOptions())
        #expect(settings.bundledAppPaths.isEmpty)
        #expect(settings.storedAgentPassword == nil)
        settings.retireRestoreImagePicker()
        settings.recordBaseCarry(apps: ["/Applications/X.app"], packages: ["p"])
        settings.clearBaseCarry()
        #expect(settings.baseBuildOptions.carryForwardAppPaths.isEmpty)
    }

    @Test("a fixed value answers per guest OS and keeps what it was given")
    func fixedSettings() {
        var options = MacOSBaseBuildOptions(policyLane: .mdm)
        options.carryForwardPackageIDs = ["p"]
        let fixed = FixedVMEngineSettings(
            hardware: Self.hardware, linuxArtifacts: Self.linux, keys: Self.keys,
            prebuiltBasePaths: [.linux: "/bases/linux"], restoreImageURL: "https://example.test/r.ipsw",
            linuxBaseBuildDebug: true, baseBuildOptions: options, bundledAppPaths: ["/Applications/A.app"],
            storedAgentPassword: "pw")
        #expect(fixed.prebuiltBasePath(for: .linux) == "/bases/linux")
        #expect(fixed.prebuiltBasePath(for: .macOS) == nil)
        #expect(fixed.restoreImagePath == nil)
        #expect(fixed.restoreImageURL == "https://example.test/r.ipsw")
        #expect(fixed.linuxBaseBuildDebug)
        #expect(fixed.baseBuildOptions.policyLane == .mdm)
        #expect(fixed.baseBuildOptions.carryForwardPackageIDs == ["p"])
        #expect(fixed.hardware.baseDiskGiB == 64)
        #expect(fixed.linuxArtifacts.rootfsURL.isEmpty)
        #expect(fixed.keys.linuxRootfsURL == "acme.vm.rootfsURL")
        #expect(fixed.storedAgentPassword == "pw")
        let erased: any VMEngineSettings = fixed
        fixed.recordBaseCarry(apps: ["/x"], packages: [])
        #expect(erased.baseBuildOptions.carryForwardAppPaths.isEmpty)
    }
}
