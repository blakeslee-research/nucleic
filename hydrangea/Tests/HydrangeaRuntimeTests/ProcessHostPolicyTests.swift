import Foundation
import HydrangeaRuntime
import Testing

@Suite struct ProcessHostPolicyTests {
    #if !os(Windows)
    @Test(.timeLimit(.minutes(1))) func environmentPolicyRemovalsCwdAndStdio() async throws {
        let host = AgentProcessHost { environment in
            environment.merging(["PROCESS_HOST_REMOVED": "secret", "PROCESS_HOST_ADDED": "value"]) { _, new in new }
        }
        let process = try await host.launch(ProcessSpec(
            executable: "/bin/sh",
            args: ["-c", "read line; printf '%s\\n' \"$line:$PROCESS_HOST_ADDED:${PROCESS_HOST_REMOVED-unset}\"; pwd >&2"],
            cwd: "/tmp", stdinMode: .pipe, removeFromEnvironment: ["PROCESS_HOST_REMOVED"]))
        try process.writeLine(Data("input".utf8))
        process.closeStdin()
        var output: [String] = []
        for try await line in process.stdoutLines { output.append(String(decoding: line, as: UTF8.self)) }
        var errors: [String] = []
        for try await line in process.stderrLines { errors.append(String(decoding: line, as: UTF8.self)) }
        #expect(output == ["input:value:unset"])
        #expect(errors == ["/tmp"] || errors == ["/private/tmp"])
        #expect(await process.wait() == 0)
        #expect(process.lastActivityNanos > 0)
    }
    #endif

    @Test(.timeLimit(.minutes(1))) func abandoningTimeoutAndNoTimeout() async {
        let late: Int? = await withTimeout(0.01) {
            try? await Task.sleep(nanoseconds: 100_000_000)
            return 1
        }
        #expect(late == nil)
        let immediate: Int? = await withTimeout(0) { 2 }
        #expect(immediate == 2)
        let fast: Int? = await withTimeout(10) { 3 }
        #expect(fast == 3)
    }
}
