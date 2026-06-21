import Foundation
import Testing

@testable import NucleicCore

@Suite("Backend diagnostics")
struct BackendDiagnosticsTests {

    @Test func status137ContainerizedExplainsOOMAndLever() {
        let msg = BackendDiagnostics.abnormalExitMessage(
            tool: "claude", exitCode: 137, stderrTail: "", containerized: true)
        // Names the kill, the OOM cause, and the lever (the memory setting) — not a bare number.
        #expect(msg.contains("137"))
        #expect(msg.contains("SIGKILL"))
        #expect(msg.localizedCaseInsensitiveContains("out of memory"))
        #expect(msg.contains("Settings → Sandbox"))
    }

    @Test func status137HostSpawnedStillNamesTheSignal() {
        let msg = BackendDiagnostics.abnormalExitMessage(
            tool: "codex exec", exitCode: 137, stderrTail: "", containerized: false)
        #expect(msg.contains("SIGKILL"))
        #expect(msg.localizedCaseInsensitiveContains("memory"))
        // No container, so it must NOT blame a sandbox that wasn't there.
        #expect(!msg.contains("Settings → Sandbox"))
    }

    @Test func negativeNineIsTreatedAsSIGKILLToo() {
        // Foundation reports a process killed by a signal as -signal; -9 is the same OOM kill as 137.
        let msg = BackendDiagnostics.abnormalExitMessage(
            tool: "claude", exitCode: -9, stderrTail: "", containerized: true)
        #expect(msg.localizedCaseInsensitiveContains("out of memory"))
    }

    @Test func ordinaryNonZeroExitKeepsStatusAndStderrTail() {
        let msg = BackendDiagnostics.abnormalExitMessage(
            tool: "claude", exitCode: 1, stderrTail: "boom: bad flag", containerized: true)
        #expect(msg == "claude exited with status 1: boom: bad flag")
    }

    @Test func emptyStderrTailIsOmittedCleanly() {
        let msg = BackendDiagnostics.abnormalExitMessage(
            tool: "claude", exitCode: 2, stderrTail: "   \n", containerized: false)
        // No dangling ": " when there's no stderr to show.
        #expect(msg == "claude exited with status 2")
    }
}
