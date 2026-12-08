import Foundation
import HydrangeaCore
import HydrangeaNode
import Testing

@testable import HydrangeadCore

/// Node tenancy wave T0, the daemon's side of same-Mac coexistence (§3.11-§3.12): its own strict
/// LAN port and Bonjour name, the socket-path check, the host git cap's configuration, the
/// store-root claim at start, and agent mode's LaunchAgent (renderer, packaged reference, install
/// steps through an injected `launchctl`; nothing is ever loaded).
@Suite("hydrangead same-Mac coexistence", .serialized)
struct HydrangeadSameMacTests {
    static func decode(_ json: String) throws -> HydrangeadConfiguration {
        try JSONDecoder().decode(HydrangeadConfiguration.self, from: Data(json.utf8))
    }

    /// `hydrangea/packaging`, found from this file's location.
    static let packaging: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packaging", isDirectory: true)

    // MARK: Port and instance name

    // MARK: Git cap

    // MARK: Sockets

    // MARK: Store-root claim at start

    @Test func startFailsClosedOnAStoreRootAnotherOpenerHolds() async throws {
        let (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: configuration.nodeStoreRoot)
            try? FileManager.default.removeItem(atPath: root)
        }
        let other = try HydrangeaStoreRootLock.acquire(
            storeRoot: configuration.nodeStoreRoot,
            holder: HydrangeaStoreRootHolder(pid: 4242, program: "Nucleic", version: "0.10.20"))
        defer { other.release() }
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        do {
            try await daemon.start()
            Issue.record("a daemon must not open a store root someone else holds")
        } catch let error as HydrangeaStoreRootLockError {
            guard case .held(_, let holder) = error else {
                Issue.record("expected .held, got \(error)")
                return
            }
            #expect(holder?.program == "Nucleic")
            #expect(holder?.pid == 4242)
        }
        #expect(daemon.startedNode == nil)
        // Nothing below the root was created by the refused start.
        let sessions = configuration.sessionsDirectory.path
        #expect(!FileManager.default.fileExists(atPath: sessions))
    }

    @Test func startRefusesARootLastClaimedByAnotherHostID() async throws {
        var (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        configuration.hostID = "mine"
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: configuration.nodeStoreRoot)
            try? FileManager.default.removeItem(atPath: root)
        }
        let earlier = try HydrangeaStoreRootLock.acquire(storeRoot: configuration.nodeStoreRoot)
        try earlier.recordHostID("someone-else")
        earlier.release()
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        await #expect(throws: HydrangeaStoreRootLockError.foreignHost(
            root: configuration.nodeStoreRoot.path, recorded: "someone-else", expected: "mine")) {
            try await daemon.start()
        }
        #expect(daemon.startedNode == nil)
    }

    // MARK: Agent mode: paths, configuration, plist

    // MARK: install --user / uninstall --user

    // MARK: --check

}
