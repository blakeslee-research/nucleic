import Foundation
import HydrangeaPluginKit
import HydrangeaRuntime
import Testing

/// The log seam a plugin writes its diagnostics through (platform plan A2, the P9d prerequisite for
/// moving the Claude token proxy): the host injects a `HydrangeaLogSink`, and plugin code calls the
/// level helpers on it without naming the host's logger.
@Suite struct LogSinkTests {
    private final class Recorder: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append("\(level.rawValue): \(message)") }
        }
    }

    @Test func theLevelHelpersForwardTheirLevelThroughTheExistential() {
        let recorder = Recorder()
        let sink: any HydrangeaLogSink = recorder
        sink.debug("d")
        sink.info("i")
        sink.notice("health_event=x result=rejected status=503")
        sink.error("upstream failed: timeout")
        #expect(recorder.lines == [
            "debug: d", "info: i", "notice: health_event=x result=rejected status=503",
            "error: upstream failed: timeout",
        ])
    }

    @Test func theLevelsAreTheOnesAHostMaps() {
        #expect(HydrangeaLogLevel.allCases.map(\.rawValue) == ["debug", "info", "notice", "error"])
    }

    @Test func theDiscardingSinkAcceptsEveryLevel() {
        let sink: any HydrangeaLogSink = HydrangeaDiscardingLogSink()
        for level in HydrangeaLogLevel.allCases { sink.log(level, "dropped") }
    }
}
