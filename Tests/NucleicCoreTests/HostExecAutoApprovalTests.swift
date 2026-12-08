import Foundation
import Testing

@testable import NucleicCore

/// Extending **Auto** over `host_exec` (Settings ▸ Sandbox ▸ Host access). Two pieces have to agree:
/// the stored setting that says Auto covers host execution, and the build guidance that tells the
/// agent who authorizes its calls. The gate's own decision table lives in `HostExecPolicyTests`.
@Suite("host_exec auto-approval", .isolatedContainerSettings)
struct HostExecAutoApprovalTests {

    /// The suite pins the test-only service override so nothing touches the real container service;
    /// these settings all read through `serviceEnabled`, so lift it inside the test's own task.
    private func withServiceEnabled(_ body: () -> Void) {
        ContainerServiceSettings.defaults.removeObject(
            forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        body()
    }

    /// The app-wide `host_exec` kill switch stays above this: with the tool turned off there is
    /// nothing to auto-approve, and a stale `true` from before it was switched off must not read as
    /// an opt-in if the tool is ever re-enabled by a different path.
    @Test func theKillSwitchOutranksTheOptIn() {
        withServiceEnabled {
            ContainerServiceSettings.defaults.set(
                true, forKey: ContainerServiceSettings.hostExecAutoApproveKey)
            ContainerServiceSettings.defaults.set(
                false, forKey: ContainerServiceSettings.hostExecEnabledKey)
            #expect(!ContainerServiceSettings.hostExecAutoApprove)
        }
    }

}
