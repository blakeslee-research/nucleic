import Foundation

extension MacVMEngine {
    /// Surface/VM label for the mandatory Mode A enrollment and policy-maintenance boot.
    public static let baseMDMPolicySurfaceName = "base-mdm-policy"

    /// Mode A must reach its staged artifacts through Apple's safe automount. A direct/custom mount
    /// would touch the Network Volumes TCC service before the very policy intended to grant it lands.
    static func mdmPolicyPassMount(hostDirectory: String) -> MacVMSpec.Mount {
        MacVMSpec.Mount(
            host: hostDirectory, name: "nucleic-provision", readOnly: false,
            recreateHostPath: false)
    }

    /// Fold a fully verified MDM result into base metadata. Returning nil for partial results keeps
    /// the caller from accidentally publishing optimistic status bits or stamping a broken recipe.
    static func baseStatus(
        byApplying outcome: MDMOutcome, to status: MacVMBaseStatus
    ) -> MacVMBaseStatus? {
        guard outcome.enrolled,
              outcome.profilesInstalled == builtInMDMPolicyProfileNames.count
        else { return nil }
        var verified = status
        verified.mdmEnrolled = true
        verified.profilesInstalled = true
        return verified
    }

    /// Metadata half of the recipe gate. The following production-shaped probe supplies the
    /// functional half; both must pass before a base can be marked current.
    static func baseStatusReadyForRecipe(_ status: MacVMBaseStatus) -> Bool {
        status.installed && status.accountProvisioned && status.provisioned
            && status.agentInstalled && status.mdmEnrolled && status.profilesInstalled
    }
}

#if arch(arm64)
extension MacVMEngine {
    /// Boot the writable golden base once, enroll-or-update through the direct maintenance instance,
    /// verify acknowledgements and exact guest inventory, then shut down cleanly. The surrounding
    /// build owns the base-busy guard and cannot proceed to full provisioning until this succeeds.
    func mdmPolicyPass(bundle: MacVMBundle) async throws -> MDMOutcome {
        guard let surface = surfaceHost else {
            throw MacVMError.provisionFailed(
                "the MDM validation pass needs the app's display surface for User-Approved enrollment")
        }

        baseMaintenance = MacVMMaintenanceInfo(
            name: Self.baseMDMPolicySurfaceName, os: .macOS,
            activity: "Starting MDM policy validation…", booting: true)
        defer { baseMaintenance = nil }

        let fm = FileManager.default
        let shareDir = fm.temporaryDirectory
            .appendingPathComponent("nucleic-mdm-policy-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: shareDir) }

        let profiles = try resolveBuiltInMDMPolicyProfiles()
        let mount = Self.mdmPolicyPassMount(hostDirectory: shareDir.path)
        let config = try Self.makeConfiguration(
            bundle: bundle, cpus: MacVMSettings.vmCPUs, memoryGiB: MacVMSettings.vmMemoryGiB,
            mac: Self.randomMAC(), mounts: [mount])
        let instance = MacVMInstance(configuration: config, label: Self.baseMDMPolicySurfaceName)
        do {
            try await instance.start()
        } catch {
            throw MacVMError.provisionFailed(
                "could not boot the base for MDM policy validation: \(error)")
        }

        await surface.attach(
            name: Self.baseMDMPolicySurfaceName,
            virtualMachine: UncheckedSendableBox(value: instance.vm as AnyObject))
        do {
            try await awaitAgentReady(onInstance: instance)
            baseMaintenance = MacVMMaintenanceInfo(
                name: Self.baseMDMPolicySurfaceName, os: .macOS,
                activity: "Enrolling and verifying MDM policies…", booting: false)
            let outcome = try await applyBaseMDMPolicies(
                instance: instance, name: Self.baseMDMPolicySurfaceName, bundle: bundle,
                shareDir: shareDir, profiles: profiles, surface: surface)
            await surface.detach(name: Self.baseMDMPolicySurfaceName)
            await shutdownBaseGuest(instance)
            return outcome
        } catch {
            await surface.detach(name: Self.baseMDMPolicySurfaceName)
            await instance.stop()
            throw error
        }
    }
}
#endif
