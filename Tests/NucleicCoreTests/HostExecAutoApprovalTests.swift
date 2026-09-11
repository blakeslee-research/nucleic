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

    /// Off unless the user says otherwise: host execution leaves the sandbox for the user's real
    /// Mac, so an install that never visits Settings keeps asking before every host command.
    @Test func autoApprovalIsOffByDefault() {
        withServiceEnabled {
            #expect(ContainerServiceSettings.hostExecEnabled)  // the tool itself is on by default
            #expect(!ContainerServiceSettings.hostExecAutoApprove)
        }
    }

    /// Turning it on is what the backend reads per call.
    @Test func storedOptInIsReported() {
        withServiceEnabled {
            ContainerServiceSettings.defaults.set(
                true, forKey: ContainerServiceSettings.hostExecAutoApproveKey)
            #expect(ContainerServiceSettings.hostExecAutoApprove)
        }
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

    /// The default briefing promises an approval prompt, which is what makes `host_exec` safe to
    /// call freely — that promise has to hold whenever calls really are gated.
    @Test func ordinaryGuidancePromisesAnApprovalPrompt() {
        let text = SessionController.sandboxBuildGuidance(allowHostExec: true)
        #expect(text.contains("calling host_exec IS how you request permission"))
        #expect(text.contains("nothing runs on the host until they approve"))
    }

    /// …and must NOT hold when the user has extended Auto over host execution: an agent told the
    /// user approves each call reads its own host commands as reviewed when nobody is reviewing
    /// them. The replacement says plainly that the call just runs.
    @Test func autoApprovedGuidanceDropsThePromiseOfAPrompt() {
        let text = SessionController.sandboxBuildGuidance(
            allowHostExec: true, hostExecAutoApproved: true)
        #expect(!text.contains("calling host_exec IS how you request permission"))
        #expect(!text.contains("the user approves each invocation"))
        #expect(text.contains("nothing gates these calls"))
        // Still steered away from the host for work the container can do — the point of the escape
        // hatch doesn't change just because the prompt is gone.
        #expect(text.contains("never reach for the host for work the container can do"))
    }

    /// Both variants keep the rest of the host_exec briefing: the Apple-SDK split, the "just call
    /// it" instruction, and the combined-command advice are about *using* the tool, not about who
    /// authorizes it.
    @Test func bothVariantsKeepTheRestOfTheBriefing() {
        for autoApproved in [false, true] {
            let text = SessionController.sandboxBuildGuidance(
                allowHostExec: true, hostExecAutoApproved: autoApproved)
            #expect(text.contains("the container's Swift is a Linux toolchain with no Apple SDKs"))
            #expect(text.contains("swift build && swift test"))
            #expect(text.contains("`reason`"))
        }
    }

    /// With host execution off for the session there is no host_exec paragraph at all, so the flag
    /// can't leak an authorization claim into a briefing that says the host is unreachable.
    @Test func theFlagSaysNothingWhenHostExecIsNotExposed() {
        let text = SessionController.sandboxBuildGuidance(
            allowHostExec: false, hostExecAutoApproved: true)
        #expect(text.contains("Host execution is disabled for this session"))
        #expect(!text.contains("nothing gates these calls"))
    }
}
