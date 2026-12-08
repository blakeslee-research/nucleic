import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Listener supervision (atlas 2026-10-28): a listener that dies underneath the host (NWListener
/// `.failed` after ENOSPC, a NIO server channel that closes) used to end the accept loop silently
/// and leave the machine refusing every peer until relaunch. The host now logs why, rebinds after
/// a bounded backoff, accepts on the fresh stream and tells the owner to republish addresses.
@Suite("SyncHost listener supervision", .serialized)
struct SyncHostListenerSupervisionTests {
    // MARK: - Policy and bookkeeping (portable, scripted leaf)

    // MARK: - The real NIO listener (Linux)

    #if !canImport(Network) && canImport(NIOCore) && canImport(NIOPosix) && (canImport(Glibc) || canImport(Musl))
    @Test("A server channel closed underneath the host is rebound on the same port and a client connects again")
    func closedServerChannelIsRebound() async throws {
        let log = SupervisionLogRecorder()
        let restarts = RestartRecorder()
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []),
            store: InMemoryPairedDeviceStore())
        await host.setListenerSupervisionPolicy(SyncListenerSupervisionPolicy(
            initialBackoff: .milliseconds(20), log: log.record))
        await host.setListenerRestartHandler { await restarts.record($0) }
        try await host.start(listener: listener)
        let port = try #require(listener.assignedPort)

        let first = try await pairOverTCP(host: host, port: port, deviceID: "mac-first")
        await first.disconnect()

        listener.closeServerChannelUnderneath()
        let restart = try #require(await restarts.waitForCount(1).first)
        #expect(restart.reason == .serverChannelClosed)
        #expect(restart.port == port)  // the port peers know is taken back first
        #expect(listener.assignedPort == port)
        #expect(log.lines.contains {
            $0 == "error: listener terminated port=\(port) reason=serverChannelClosed; rebinding"
        })
        #expect(log.lines.contains {
            $0 == "notice: listener restarted port=\(port) after=serverChannelClosed attempt=1"
        })

        let second = try await pairOverTCP(host: host, port: port, deviceID: "mac-second")
        #expect(await host.connectedDeviceIDs().contains("mac-second"))
        #expect(await host.listenerSupervisionDiagnostics().restarts == 1)
        await second.disconnect()
        await host.stop()
        // Stopped: the port is released and nothing rebinds it.
        await #expect(throws: (any Error).self) {
            _ = try await NIOLANChannel.dial(host: "127.0.0.1", port: port, timeout: .seconds(1))
        }
    }

    private func pairOverTCP(
        host: SyncHost, port: UInt16, deviceID: String
    ) async throws -> SyncClient {
        let channel = try await NIOLANChannel.dial(host: "127.0.0.1", port: port)
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: channel, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: deviceID)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let ready = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = await recorder.waitFor { if case .ready = $0 { true } else { false } }
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(ready, "pairing over the rebound listener did not complete")
        return client
    }
    #endif

    // MARK: - Fixtures

}

private final class SupervisionLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var lines: [String] { lock.withLock { recorded } }

    var record: @Sendable (SyncListenerSupervisionLogLevel, String) -> Void {
        { [self] level, message in
            let prefix = switch level {
            case .notice: "notice"
            case .error: "error"
            }
            lock.withLock { recorded.append("\(prefix): \(message)") }
        }
    }
}

private actor RestartRecorder {
    private var restarts: [SyncListenerRestart] = []

    func record(_ restart: SyncListenerRestart) { restarts.append(restart) }

    func waitForCount(_ count: Int, timeout: Duration = .seconds(5)) async -> [SyncListenerRestart] {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while restarts.count < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return restarts
    }
}
