import Foundation
import HydrangeaRuntime
import Testing

@Suite struct ProcessSpecTests {
    @Test func defaultsPipeStdinWithNoEnvironmentChanges() {
        let spec = ProcessSpec(executable: "/bin/echo", args: ["hi"], cwd: "/tmp")
        #expect(spec.executable == "/bin/echo")
        #expect(spec.args == ["hi"])
        #expect(spec.cwd == "/tmp")
        #expect(spec.env.isEmpty)
        #expect(spec.stdinMode == .pipe)
        #expect(spec.removeFromEnvironment.isEmpty)
    }

    @Test func carriesEnvironmentRemovalsAlongsideOverrides() {
        let spec = ProcessSpec(
            executable: "/usr/bin/env", args: [], cwd: "/",
            env: ["A": "1"], stdinMode: .closed,
            removeFromEnvironment: ["ANTHROPIC_API_KEY"])
        #expect(spec.env == ["A": "1"])
        #expect(spec.stdinMode == .closed)
        #expect(spec.removeFromEnvironment == ["ANTHROPIC_API_KEY"])
    }
}

@Suite struct ProcessStallConfigTests {
    /// The hang detector's defaults are user-visible behaviour (how long before "looks hung"),
    /// so they are pinned here rather than left implicit.
    @Test func defaultValuesArePinned() {
        let config = ProcessStallConfig.default
        #expect(config.sampleIntervalNanos == 5_000_000_000)
        #expect(config.idleThresholdNanos == 300_000_000_000)
        #expect(config.cpuFractionThreshold == 0.02)
        #expect(config.ioByteThreshold == 65_536)
        #expect(config.lowCPUSustainNanos == 60_000_000_000)
    }

    @Test func fieldsAreMutable() {
        var config = ProcessStallConfig()
        config.idleThresholdNanos = 1
        #expect(config.idleThresholdNanos == 1)
        #expect(ProcessStallConfig.default.idleThresholdNanos == 300_000_000_000)
    }
}

/// A minimal conformer takes the protocol's defaults: never stalled, not host-samplable, and a
/// no-op stream force-close.
@Suite struct ProcessHandleDefaultsTests {
    private struct Bare: ProcessHandle {
        var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var processID: Int32 { 42 }
        func writeLine(_ data: Data) throws {}
        func closeStdin() {}
        func sendSignal(_ sig: Int32) {}
        func wait() async -> Int32 { 0 }
    }

    @Test func defaultsReadAsActiveAndUnsampled() async {
        let handle = Bare()
        let before = DispatchTime.now().uptimeNanoseconds
        #expect(handle.lastActivityNanos >= before)
        #expect(handle.supportsHostCPUSampling == false)
        handle.forceCloseStreams()
        #expect(await handle.wait() == 0)
    }
}
