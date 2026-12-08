import Foundation
import Testing

@testable import NucleicCore

@Suite("Backend diagnostics")
struct BackendDiagnosticsTests {

    // MARK: - SIGKILL classification

    @Test func recognizesSIGKILLExitCodes() {
        #expect(BackendDiagnostics.isSIGKILL(137))
        #expect(BackendDiagnostics.isSIGKILL(-9))  // Foundation's signalled-process form
        #expect(!BackendDiagnostics.isSIGKILL(1))
        #expect(!BackendDiagnostics.isSIGKILL(0))
    }

    // MARK: - abnormalExitMessage (fallback, no post-mortem)

    // MARK: - containerKillMessage (evidence-based)

    private func sample(usedGB: Double, totalGB: Double) -> ContainerResourceSample {
        ContainerResourceSample(
            cpuPercent: 0,
            memoryUsedBytes: UInt64(usedGB * 1_073_741_824),
            memoryTotalBytes: UInt64(totalGB * 1_073_741_824))
    }

    @Test func containerDownIsReportedAsNotMemory() {
        let msg = BackendDiagnostics.containerKillMessage(
            tool: "claude",
            diagnosis: ContainerKillDiagnosis(containerRunning: false, oomKills: nil, sample: nil),
            stderrTail: "")
        #expect(msg.localizedCaseInsensitiveContains("no longer running"))
        #expect(msg.localizedCaseInsensitiveContains("every session"))
        // It must steer AWAY from the memory lever — the container went down, not OOM.
        #expect(!msg.contains("Settings → Sandbox"))
    }

    @Test func unansweredProbeIsReportedAsVMCrashNotOOM() {
        // Still registered, but the VM didn't answer even the retried probe — a crash/wedge, which
        // must be distinguished from BOTH "the app stopped it" and a per-process OOM.
        let msg = BackendDiagnostics.containerKillMessage(
            tool: "claude",
            diagnosis: ContainerKillDiagnosis(
                containerRunning: true, probeUnanswered: true, oomKills: nil, sample: nil),
            stderrTail: "")
        #expect(msg.localizedCaseInsensitiveContains("did not answer"))
        #expect(msg.localizedCaseInsensitiveContains("crashed"))
        #expect(!msg.localizedCaseInsensitiveContains("no longer running"))
        #expect(!msg.contains("Settings → Sandbox"))
    }

    @Test func realOOMIsTrustedEvenWhenMemoryReadsLow() {
        // The persistent oom_kill counter is the OOM authority — true even though memory is low
        // now (the kill freed it). This is exactly the user's "OOM error but memory was low" case.
        let msg = BackendDiagnostics.containerKillMessage(
            tool: "claude",
            diagnosis: ContainerKillDiagnosis(
                containerRunning: true, oomKills: 3, sample: sample(usedGB: 1, totalGB: 8)),
            stderrTail: "")
        #expect(msg.localizedCaseInsensitiveContains("oom-killed"))
        #expect(msg.localizedCaseInsensitiveContains("freed"))
        #expect(msg.contains("Settings → Sandbox"))
    }

}
