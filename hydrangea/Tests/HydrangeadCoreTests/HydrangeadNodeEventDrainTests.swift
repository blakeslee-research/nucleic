import Foundation
import Testing

@testable import HydrangeadCore

/// The node's event stream is unbounded and its one reader is the macOS app; the daemon drains
/// and discards it so the buffer cannot grow for the life of the process.
@Suite("hydrangead node event drain")
struct HydrangeadNodeEventDrainTests {
    /// Poll `condition` for at most `seconds`; never waits unbounded.
    private static func eventually(
        seconds: Double = 10, _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await condition()
    }

    @Test("the daemon drains node events, and the drain ends with stop")
    func drainsAndStops() async throws {
        let (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        let daemon = HydrangeadDaemon(
            configuration: configuration, plugins: HydrangeadPluginRegistry())
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(!daemon.nodeEventDrainRunning)
        try await daemon.start()
        #expect(daemon.nodeEventDrainRunning)

        // Starting the node publishes its server diagnostics, so the counter rises on its own.
        // (No listener is configured, so a pairing window cannot be opened to cause a later event.)
        #expect(await Self.eventually { daemon.nodeEventsDrained > 0 })

        await daemon.stop()
        #expect(!daemon.nodeEventDrainRunning)
    }
}
