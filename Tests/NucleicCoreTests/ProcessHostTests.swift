import Foundation
import Testing

@testable import NucleicCore

@Suite struct ProcessHostTests {
    /// `terminateTree` must reap the WHOLE descendant tree, not just the direct child — the
    /// regression behind a hung `host_exec` build/test (a login shell forking make/swift/xctest)
    /// leaving orphans on the host that hold the shared trunk's SwiftPM `.build` lock. Model the
    /// shape with a shell that forks two long-lived grandchildren then waits, and prove every one
    /// is gone after `terminateTree`.
    @Test(.timeLimit(.minutes(1))) func terminateTreeReapsDescendants() async throws {
        let host = ProcessHost()
        let handle = try await host.launch(
            ProcessSpec(
                executable: "/bin/sh",
                // Two backgrounded grandchildren, then block in `wait` like a running build's shell.
                args: ["-c", "sleep 300 & sleep 300 & echo ready; wait"],
                cwd: FileManager.default.temporaryDirectory.path, stdinMode: .closed))

        // Wait until the grandchildren exist (the shell prints "ready" after forking them).
        var ready = false
        for try await line in handle.stdoutLines where String(decoding: line, as: UTF8.self) == "ready" {
            ready = true
            break
        }
        #expect(ready)

        let descendants = hostDescendantPIDs(of: handle.processID)
        #expect(descendants.count >= 2, "expected the two sleep grandchildren, got \(descendants)")

        await handle.terminateTree(graceNanos: 2 * 1_000_000_000)

        // Poll briefly for the OS to finish reaping, then assert every captured descendant is gone
        // (`kill(pid, 0)` returns non-zero / ESRCH for a pid that no longer exists).
        var allGone = false
        for _ in 0..<30 {
            if descendants.allSatisfy({ kill($0, 0) != 0 }) { allGone = true; break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(allGone, "descendants survived terminateTree: \(descendants.filter { kill($0, 0) == 0 })")
    }

    /// A provider-native background completion is injected back into Claude as a synthetic message.
    /// If it arrives after the apparent final answer, Claude runs again and the chat looks like it
    /// restarted itself. Block every native scheduling entry point while leaving ordinary foreground
    /// Bash and non-creating cron operations alone.
    @Test func rejectsNativeBackgroundCallbacksThatCanRestartAnAnsweredSession() {
        let backgroundBash: JSONValue = [
            "command": "sleep 60; echo done",
            "run_in_background": true,
        ]
        #expect(
            ClaudeCodeBackend.nativeBackgroundToolDenial(
                toolName: "Bash", input: backgroundBash) != nil)
        #expect(
            ClaudeCodeBackend.nativeBackgroundToolDenial(
                toolName: "ScheduleWakeup", input: [:]) != nil)
        #expect(
            ClaudeCodeBackend.nativeBackgroundToolDenial(
                toolName: "CronCreate", input: [:]) != nil)

        #expect(
            ClaudeCodeBackend.nativeBackgroundToolDenial(
                toolName: "Bash", input: ["command": "swift test"]) == nil)
        #expect(
            ClaudeCodeBackend.nativeBackgroundToolDenial(
                toolName: "Bash",
                input: ["command": "swift test", "run_in_background": false]) == nil)
        #expect(
            ClaudeCodeBackend.nativeBackgroundToolDenial(
                toolName: "CronList", input: [:]) == nil)
        #expect(
            ClaudeCodeBackend.nativeBackgroundToolDenial(
                toolName: "CronDelete", input: [:]) == nil)
    }

}

/// A `ProcessHandle` whose `wait()` never resolves (unless told to exit on the first signal), used to
/// drive the Stop-escalation paths deterministically. Records the signals it received and whether its
/// streams were force-closed.
