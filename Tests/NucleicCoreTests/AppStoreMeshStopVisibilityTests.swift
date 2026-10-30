import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaCore
@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// The atlas incident (2026-10-28): a live persistence-gate failure tore the mesh down and left
/// one red bubble and an unpersisted `.info` ring entry. These pin the app side of the fix: the
/// failure is logged at `.error` in the persisted `mesh-lifecycle` category, "mesh service
/// stopped" is a persisted `.notice` carrying the node's teardown reason, the store publishes the
/// off/recovering state Settings renders, and a later running snapshot clears it.
@MainActor
@Suite(
    "AppStore mesh stop visibility", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreMeshStopVisibilityTests {
    /// Captures what `AppStore.logMeshLifecycle` writes while a test runs.
    @MainActor
    final class LogCapture {
        private(set) var lines: [(level: MeshLifecycleLogLevel, message: String)] = []

        init() {
            AppStore.meshLifecycleLogSink = { [self] level, message in
                lines.append((level, message))
            }
        }

        func stop() { AppStore.meshLifecycleLogSink = nil }

        func messages(_ level: MeshLifecycleLogLevel) -> [String] {
            lines.filter { $0.level == level }.map(\.message)
        }
    }

    private static let source = HydrangeaPersistenceSourceID.pairedDevices
    private static let gateMessage = "paired-device marker verification failed"
    private static var bubble: String {
        "Persistence gate \(source.rawValue) failed: \(gateMessage)"
    }
    private static var teardown: String {
        "persistenceFailure(source=pairedDevices message=\(gateMessage))"
    }

    private func running() -> HydrangeaServerDiagnostics {
        HydrangeaServerDiagnostics(
            state: .running, enabledTransports: [], activeTransports: [], transportRows: [],
            pairedDevices: [])
    }

    /// What the node publishes from `persistenceServingFailed` while it recovers.
    private func gateFailedRecovering(attempts: Int = 0) -> HydrangeaServerDiagnostics {
        HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .identityUnavailable, message: Self.bubble),
            pairedDevices: [],
            offReason: "persistence gate pairedDevices failed: \(Self.gateMessage); recovering",
            lastTeardownReason: Self.teardown,
            lastTeardownAt: Date(timeIntervalSince1970: 1_700_000_000),
            recoveryAttempts: attempts,
            recoveringSources: [Self.source],
            desiredRunning: true)
    }

    /// What the node publishes once `stop()` has run: off by choice (`desiredRunning == false`).
    private func stopped(teardown: String) -> HydrangeaServerDiagnostics {
        HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            pairedDevices: [],
            offReason: "torn down reason=\(teardown)",
            lastTeardownReason: teardown,
            desiredRunning: false)
    }

    @Test func gateFailureKeepsTheBubbleLogsAnErrorAndPublishesTheRecoveringState() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        #expect(store.syncRunning)
        #expect(store.hydrangeaMeshOffState == nil)

        await store.foldHydrangeaNode(snapshot: gateFailedRecovering())

        // The bubble keeps its text.
        #expect(store.lastError == Self.bubble)
        // Persisted `.error` with the source and the message.
        let errors = capture.messages(.error)
        #expect(errors.count == 1)
        let error = try #require(errors.first)
        #expect(error.contains("persistence gate failed"))
        #expect(error.contains("source=\(Self.source.rawValue)"))
        #expect(error.contains("message=\(Self.gateMessage)"))
        #expect(error.contains("recovering=\(Self.source.rawValue)"))
        // "mesh service stopped" is a persisted `.notice` with the node's teardown reason...
        let notice = try #require(
            capture.messages(.notice).first { $0.hasPrefix("mesh service stopped") })
        #expect(notice.contains("reason=\(Self.teardown)"))
        #expect(notice.contains("recovering=\(Self.source.rawValue)"))
        // ...and a ring warning, no longer `.info`.
        let stoppedEvent = try #require(
            store.meshDiagnostics.events.last { $0.message == "mesh service stopped" })
        #expect(stoppedEvent.level == .warning)
        #expect(stoppedEvent.detail?.contains(Self.teardown) == true)

        // The state Settings renders.
        let state = try #require(store.hydrangeaMeshOffState)
        #expect(state.kind == .recovering)
        #expect(state.recoveringSources == [Self.source.rawValue])
        #expect(state.teardownReason == Self.teardown)
        #expect(state.reason == "persistence gate pairedDevices failed: \(Self.gateMessage)")
        #expect(state.summary.hasPrefix("Remote access stopped: persistence gate pairedDevices failed"))
        #expect(state.summary.contains("retrying"))
        #expect(!store.syncRunning)
    }

    @Test func repeatedDiagnosticsOfTheSameFailureLogOnce() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering(attempts: 0))
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering(attempts: 0))
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering(attempts: 3))

        #expect(capture.messages(.error).count == 1)
        #expect(capture.messages(.notice).filter { $0.hasPrefix("mesh service stopped") }.count == 1)
        #expect(store.hydrangeaMeshOffState?.recoveryAttempts == 3)
        #expect(store.hydrangeaMeshOffState?.summary.contains("attempt 4") == true)
    }

    @Test func aLaterRunningSnapshotClearsTheStateAndTheBubble() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering(attempts: 2))
        #expect(store.hydrangeaMeshOffState != nil)
        #expect(store.lastError == Self.bubble)

        await store.foldHydrangeaNode(snapshot: running())

        #expect(store.hydrangeaMeshOffState == nil)
        #expect(store.syncRunning)
        #expect(store.lastError == nil)
        let recovered = try #require(
            capture.messages(.notice).first { $0.hasPrefix("mesh service recovered") })
        #expect(recovered.contains("persistence failure"))
        #expect(recovered.contains("attempts=2"))
    }

    @Test func recoveryLeavesAnUnrelatedErrorAlone() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering())
        store.lastError = "Something else broke"
        await store.foldHydrangeaNode(snapshot: running())

        #expect(store.hydrangeaMeshOffState == nil)
        #expect(store.lastError == "Something else broke")
    }

    @Test func aStartingSnapshotKeepsTheRecoveringState() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering())
        await store.foldHydrangeaNode(snapshot: HydrangeaServerDiagnostics(
            state: .starting, enabledTransports: [], activeTransports: [], transportRows: [],
            pairedDevices: []))

        #expect(store.hydrangeaMeshOffState?.kind == .recovering)
    }

    @Test func aDeliberateStopIsNotAWantedOffState() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: stopped(teardown: "stop"))

        // Off by choice: no state, so the Remote Access toggles keep their running-only guard.
        #expect(store.hydrangeaMeshOffState == nil)
        #expect(capture.messages(.error).isEmpty)
        // Still persisted, with its reason, but only an `.info` ring entry.
        let notice = try #require(
            capture.messages(.notice).first { $0.hasPrefix("mesh service stopped") })
        #expect(notice.contains("reason=stop"))
        let event = try #require(
            store.meshDiagnostics.events.last { $0.message == "mesh service stopped" })
        #expect(event.level == .info)
    }

    @Test func anOffWithAnErrorAndNoTeardownReasonIsAWantedOffState() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .noViableListener, message: "No usable listener"),
            pairedDevices: [], desiredRunning: true))

        let state = try #require(store.hydrangeaMeshOffState)
        #expect(state.kind == .stopped)
        #expect(state.summary == "Remote access stopped: No usable listener")
        #expect(capture.messages(.error).contains { $0.contains("mesh service off: No usable listener") })
    }

    @Test func startSyncServerLogsItsBailOutAndPublishesTheStartFailedState() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer {
            capture.stop()
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }
        struct IdentityUnavailable: Error {}
        let store = fixture.store
        // Only this store: the override is process-global.
        AppStore.hydrangeaNodeServerDependenciesOverride = { candidate, dependencies in
            guard candidate === store else { return dependencies }
            var updated = runtime.replaceDependencies(appStore: candidate, live: dependencies)
            updated.identityLoader = HydrangeaNodeIdentityLoader(load: { throw IdentityUnavailable() })
            return updated
        }
        runtime.bind(store)

        await store.startSyncServer()

        // `startSyncServer` bails out at the durability install (or, if the persistence gates
        // refuse first, at the prerequisites). Either way `lastError` and the log agree.
        let bubble = try #require(store.lastError)
        #expect(
            bubble.hasPrefix("Hydrangea latched durability startup failed:")
                || bubble == "Hydrangea persistence prerequisites could not be verified.")
        #expect(capture.messages(.error).contains("startSyncServer bailed out: \(bubble)"))
        let state = try #require(store.hydrangeaMeshOffState)
        #expect(state.kind == .startFailed)
        #expect(state.reason == bubble)
        #expect(state.summary == "Remote access couldn't start: \(bubble)")
        #expect(store.meshDiagnostics.events.contains {
            $0.message == "mesh service did not start" && $0.level == .error
        })
        #expect(!store.syncRunning)
    }

    @Test func theStopStartSyncServerTookDoesNotClearTheStartFailedState() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        store.noteSyncServerBailout("Hydrangea persistence prerequisites could not be verified.")
        #expect(capture.messages(.error) == [
            "startSyncServer bailed out: Hydrangea persistence prerequisites could not be verified.",
        ])
        #expect(store.hydrangeaMeshOffState?.kind == .startFailed)

        // The node reports the stop that preceded the bail-out, with or without a reason.
        await store.foldHydrangeaNode(snapshot: stopped(teardown: "stop"))
        #expect(store.hydrangeaMeshOffState?.kind == .startFailed)
        await store.foldHydrangeaNode(snapshot: HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            pairedDevices: []))
        #expect(store.hydrangeaMeshOffState?.kind == .startFailed)

        // A successful start clears it.
        await store.foldHydrangeaNode(snapshot: running())
        #expect(store.hydrangeaMeshOffState == nil)
    }

    // MARK: - Current run intent, not teardown history

    private static let restartTeardown = "restartTransports(connection method change)"

    /// What the node publishes when a deliberate teardown has been taken (the restart's first half).
    private func teardownNote(
        _ teardown: String, desiredRunning: Bool = true
    ) -> HydrangeaServerDiagnostics {
        HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            pairedDevices: [],
            offReason: "torn down reason=\(teardown)",
            lastTeardownReason: teardown,
            lastTeardownAt: Date(timeIntervalSince1970: 1_700_000_000),
            desiredRunning: desiredRunning)
    }

    /// The replacement start failing after that teardown: the stale `lastTeardownReason` is still
    /// there, the current error is not.
    private func replacementStartFailed(
        teardown: String, error: String, desiredRunning: Bool = true
    ) -> HydrangeaServerDiagnostics {
        HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .noViableListener, message: error),
            pairedDevices: [],
            offReason: error,
            lastTeardownReason: teardown,
            lastTeardownAt: Date(timeIntervalSince1970: 1_700_000_000),
            desiredRunning: desiredRunning)
    }

    @Test func aReplacementStartFailureAfterARestartTeardownIsStartFailed() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        // The deliberate teardown alone is not a failure.
        await store.foldHydrangeaNode(snapshot: teardownNote(Self.restartTeardown))
        #expect(store.hydrangeaMeshOffState == nil)

        await store.foldHydrangeaNode(
            snapshot: replacementStartFailed(teardown: Self.restartTeardown, error: "No usable listener"))
        await store.foldHydrangeaNode(
            snapshot: replacementStartFailed(teardown: Self.restartTeardown, error: "No usable listener"))

        let state = try #require(store.hydrangeaMeshOffState)
        #expect(state.kind == .startFailed)
        #expect(state.reason == "No usable listener")
        #expect(state.teardownReason == Self.restartTeardown)
        #expect(state.summary == "Remote access couldn't start: No usable listener")
        #expect(store.lastError == "No usable listener")
        // Logged once, however often the node republishes it.
        let errors = capture.messages(.error)
        #expect(errors.count == 1)
        #expect(errors.first?.contains("mesh service off: No usable listener") == true)
        #expect(!store.syncRunning)

        // The next running snapshot clears it.
        await store.foldHydrangeaNode(snapshot: running())
        #expect(store.hydrangeaMeshOffState == nil)
        #expect(store.lastError == nil)
    }

    @Test func anExplicitStopClearsStartFailedAndStopped() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        store.noteSyncServerBailout("Hydrangea persistence prerequisites could not be verified.")
        #expect(store.hydrangeaMeshOffState?.kind == .startFailed)
        await store.stopSyncServer(reason: "remote access off")
        #expect(store.hydrangeaMeshOffState == nil)
        // The node's own off snapshots after the stop do not bring it back, failure or not.
        await store.foldHydrangeaNode(snapshot: teardownNote("stop", desiredRunning: false))
        #expect(store.hydrangeaMeshOffState == nil)
        await store.foldHydrangeaNode(
            snapshot: replacementStartFailed(
                teardown: "stop", error: "No usable listener", desiredRunning: false))
        #expect(store.hydrangeaMeshOffState == nil)

        // A server that runs again ends the choice, so a later failure is wanted-off again.
        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .noViableListener, message: "No usable listener"),
            pairedDevices: [], desiredRunning: true))
        #expect(store.hydrangeaMeshOffState?.kind == .stopped)

        await store.stopSyncServer(reason: "remote access off")
        #expect(store.hydrangeaMeshOffState == nil)
        #expect(!store.syncRunning)
    }

    @Test func aRecoveryInFlightIsClearedByAnExplicitStop() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering())
        #expect(store.hydrangeaMeshOffState?.kind == .recovering)

        await store.stopSyncServer(reason: "remote access off")
        #expect(store.hydrangeaMeshOffState == nil)
        // The node's stop still carries the stale failure and its recovery state, but it is off by
        // choice (`desiredRunning == false`), so nothing is wanted.
        await store.foldHydrangeaNode(snapshot: HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .identityUnavailable, message: Self.bubble),
            pairedDevices: [],
            offReason: "persistence gate pairedDevices failed: \(Self.gateMessage); recovering",
            lastTeardownReason: "stop",
            lastTeardownAt: Date(timeIntervalSince1970: 1_700_000_000),
            recoveryAttempts: 1,
            recoveringSources: [Self.source],
            desiredRunning: false))
        #expect(store.hydrangeaMeshOffState == nil)
    }

    @Test func theRelocationQuiesceDoesNotPublishAWantedOffState() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        // `quiesceForStorageRelocation` stops the server with this reason before anything else.
        await store.stopSyncServer(reason: "storage relocation")
        await store.foldHydrangeaNode(snapshot: teardownNote("stop", desiredRunning: false))

        #expect(store.hydrangeaMeshOffState == nil)
        #expect(capture.messages(.error).isEmpty)
        #expect(capture.messages(.notice).contains("stopSyncServer reason=storage relocation"))
        // The stop is deliberate, so no ring warning either.
        let event = try #require(
            store.meshDiagnostics.events.last { $0.message == "mesh service stopped" })
        #expect(event.level == .info)
    }

    @Test func stopSyncServerLogsItsReasonAsAPersistedNotice() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.stopSyncServer(reason: "remote access off")
        await store.stopSyncServer()

        let notices = capture.messages(.notice).filter { $0.hasPrefix("stopSyncServer") }
        #expect(notices == [
            "stopSyncServer reason=remote access off",
            "stopSyncServer reason=unspecified",
        ])
        #expect(capture.messages(.error).isEmpty)
    }

    // MARK: - The node's run intent, not an app-side flag

    @Test func aDirectNodeStartThatFailsAfterAStopShowsStartFailed() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.stopSyncServer(reason: "remote access off")
        await store.foldHydrangeaNode(snapshot: stopped(teardown: "stop"))
        #expect(store.hydrangeaMeshOffState == nil)

        // `applyHydrangeaSettings` / the credential worker call `node.start()` directly: the app's
        // stop has not been undone by `startSyncServer`, but the node now wants to run, and its
        // start fails before any running snapshot.
        await store.foldHydrangeaNode(snapshot: HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .noViableListener, message: "No usable listener"),
            pairedDevices: [],
            offReason: "No usable listener",
            lastTeardownReason: "stop",
            lastTeardownAt: Date(timeIntervalSince1970: 1_700_000_000),
            desiredRunning: true))

        let state = try #require(store.hydrangeaMeshOffState)
        #expect(state.kind == .startFailed)
        #expect(state.reason == "No usable listener")
        #expect(state.summary == "Remote access couldn't start: No usable listener")
        #expect(capture.messages(.error).contains { $0.contains("mesh service off: No usable listener") })
        #expect(!store.syncRunning)
    }

    @Test func anOffSnapshotWithoutRunIntentPublishesNoStateEvenWithAStaleReason() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .noViableListener, message: "No usable listener"),
            pairedDevices: [],
            offReason: "No usable listener",
            lastTeardownReason: "persistenceFailure(source=pairedDevices message=old)",
            recoveryAttempts: 2,
            recoveringSources: [Self.source],
            desiredRunning: false))

        #expect(store.hydrangeaMeshOffState == nil)
        #expect(capture.messages(.error).isEmpty)
    }

    @Test func claudeStaysAuthenticatedByAPIKeyDespiteTheLoginLatch() {
        let latch = "Claude login expired: refresh token rejected — sign in again"

        // OAuth is the credential path: the latch signs Claude out.
        let oauth = AppStore.claudeAuthState(
            probedAuthenticated: true, loginNeeded: latch, apiKeyOutranksLogin: false,
            method: "oauth")
        #expect(!oauth.authenticated)
        #expect(oauth.method == nil)

        // An API key outranks the subscription: the latch is irrelevant, the method is the key.
        let key = AppStore.claudeAuthState(
            probedAuthenticated: true, loginNeeded: latch, apiKeyOutranksLogin: true,
            method: "oauth")
        #expect(key.authenticated)
        #expect(key.method == "apiKey")

        // No latch: unchanged either way; an unauthenticated probe is never upgraded.
        let clear = AppStore.claudeAuthState(
            probedAuthenticated: true, loginNeeded: nil, apiKeyOutranksLogin: true, method: "oauth")
        #expect(clear.authenticated)
        #expect(clear.method == "oauth")
        let absent = AppStore.claudeAuthState(
            probedAuthenticated: false, loginNeeded: latch, apiKeyOutranksLogin: true, method: nil)
        #expect(!absent.authenticated)
        #expect(absent.method == nil)
    }

    @Test func gateFailureTextSplitsIntoSourceAndMessage() {
        let parsed = HydrangeaMeshOffState.gateFailure(in: Self.bubble)
        #expect(parsed?.source == Self.source.rawValue)
        #expect(parsed?.message == Self.gateMessage)
        #expect(HydrangeaMeshOffState.gateFailure(in: "New chat failed: x") == nil)
    }

    /// The node's first publication of a live failure: recovery has not begun (no sources, no
    /// attempts) and `lastTeardownReason` is stale history, but the off-reason already says it
    /// is recovering.
    private func gateFailedFirstTurn() -> HydrangeaServerDiagnostics {
        HydrangeaServerDiagnostics(
            state: .off, enabledTransports: [], activeTransports: [], transportRows: [],
            lastError: HydrangeaNodeFailure(code: .identityUnavailable, message: Self.bubble),
            pairedDevices: [],
            offReason: "persistence gate pairedDevices failed: \(Self.gateMessage); recovering",
            lastTeardownReason: "restartTransports([lan] -> [lan])",
            lastTeardownAt: Date(timeIntervalSince1970: 1_700_000_000),
            recoveryAttempts: 0,
            recoveringSources: [],
            desiredRunning: true)
    }

    @Test func theFirstTurnSnapshotWithNoSourcesIsRecoveringAndLogsOnce() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let capture = LogCapture()
        defer { capture.stop() }
        let store = fixture.store

        await store.foldHydrangeaNode(snapshot: running())
        await store.foldHydrangeaNode(snapshot: gateFailedFirstTurn())

        let first = try #require(store.hydrangeaMeshOffState)
        #expect(first.kind == .recovering)
        #expect(first.summary.hasPrefix("Remote access stopped: persistence gate pairedDevices failed"))
        #expect(first.summary.contains("retrying"))
        #expect(!first.summary.contains("couldn't start"))

        // The final snapshot of the same failure names the sources.
        await store.foldHydrangeaNode(snapshot: gateFailedRecovering())

        let final = try #require(store.hydrangeaMeshOffState)
        #expect(final.kind == .recovering)
        #expect(final.recoveringSources == [Self.source.rawValue])

        // One persisted error for the one failure, and it never says it is not recovering.
        let errors = capture.messages(.error)
        #expect(errors.count == 1)
        let error = try #require(errors.first)
        #expect(error.contains("persistence gate failed"))
        #expect(error.contains("source=\(Self.source.rawValue)"))
        #expect(error.contains("message=\(Self.gateMessage)"))
        #expect(error.contains("recovering=\(Self.source.rawValue)"))
        #expect(!error.contains("not recovering"))
        #expect(!capture.lines.contains { $0.message.contains("not recovering") })
    }
}
