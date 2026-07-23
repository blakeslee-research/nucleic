import Foundation

extension MacVMEngine {
    /// Explicit kill-switch boundary for the live macOS 27 Mode A spike. The default base build stays
    /// on the proven consent path until enrollment UI, TLS binding, and no-APNs drain have succeeded
    /// on a real guest; setting this exact value inserts the MDM maintenance boot before readiness.
    static let mdmPolicyValidationEnvironmentKey = "NUCLEIC_MACVM_VALIDATE_MDM"
    public static let baseMDMPolicySurfaceName = "base-mdm-policy"

    static func mdmPolicyValidationEnabled(environment: [String: String]) -> Bool {
        environment[mdmPolicyValidationEnvironmentKey] == "1"
    }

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
}

#if arch(arm64)
extension MacVMEngine {
    /// Boot the writable golden base once, enroll-or-update through the direct maintenance instance,
    /// verify acknowledgements and exact guest inventory, then shut down cleanly. This pass is called
    /// only behind ``mdmPolicyValidationEnabled(environment:)`` while the surrounding build already
    /// owns the base-busy guard.
    func mdmPolicyValidationPass(bundle: MacVMBundle) async throws -> MDMOutcome {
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
