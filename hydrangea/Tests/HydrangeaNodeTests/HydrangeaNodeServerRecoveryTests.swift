import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaContinuity
@testable import HydrangeaMesh
@testable import HydrangeaNode

/// Atlas 2026-10-28: a live persistence-gate failure tore the whole generation down, published
/// `.off`, logged nothing persisted and never restarted, so a live process stayed dark on the
/// mesh for six hours. These pin the recovery loop, the serving permit and the publication's
/// critical section, the fenced failure cleanup, the preparation flights, `stop()`'s drain, the
/// reported reconcile refusal, attributable teardowns and the run watchdog. Every join and every
/// wait is bounded (`bounded`), so a broken handshake fails its test instead of hanging the run.
@Suite("HydrangeaNode server recovery", .serialized)
struct HydrangeaNodeServerRecoveryTests {
    private static let liveFailure = "dual write did not verify from raw media"
    fileprivate static let unreadable = Data("not a paired-device document".utf8)

    // MARK: - Recovery from a live persistence failure

    @Test("A pairedDevices live failure tears down, publishes .off with the source, and the server runs again once the gate verifies")
    func pairedDevicesFailureRecovers() async throws {
        let harness = try await RecoveryHarness()
        defer { harness.fixture.remove() }
        let node = harness.node

        // Re-verification fails while the rollback copy is unreadable.
        await harness.fixture.legacyPort.replaceExternally(Self.unreadable, for: .pairedDevices)
        await bounded("the live failure") {
            await node.persistenceCoordinator.pairedDevicesMutationFailed(Self.liveFailure)
        }

        // `.off` is published first; the teardown that follows republishes with its reason.
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().lastTeardownReason
                == "persistenceFailure(source=pairedDevices message=\(Self.liveFailure))"
        })
        let off = await node.diagnostics.serverSnapshot()
        #expect(off.state == .off)
        #expect(off.offReason
            == "persistence gate pairedDevices failed: \(Self.liveFailure); recovering")
        #expect(off.lastError?.message == "Persistence gate "
            + "\(HydrangeaPersistenceSourceID.pairedDevices.rawValue) failed: \(Self.liveFailure)")
        #expect(off.lastTeardownReason
            == "persistenceFailure(source=pairedDevices message=\(Self.liveFailure))")
        #expect(off.lastTeardownAt != nil)
        #expect(off.recoveringSources == [.pairedDevices])
        let tornDown = harness.runtime.snapshot()
        #expect(tornDown.hosts.count == 1)
        #expect(tornDown.hosts[0].stopCalls == 1)
        #expect(tornDown.clients.first?.stopCalls == 1)

        // Attempt 1 after 5 s: still unreadable.
        await harness.sleeper.waitUntilSleeping(1)
        await harness.sleeper.releaseNext()
        await harness.sleeper.waitUntilSleeping(2)
        #expect(await node.diagnostics.serverSnapshot().recoveryAttempts == 1)
        #expect(await node.persistenceCoordinator.status(for: .pairedDevices)?.state == .failed)
        #expect(harness.runtime.snapshot().hosts.count == 1)

        // Attempt 2 after 10 s: the gate verifies and a fresh generation commits.
        await harness.fixture.legacyPort.replaceExternally(nil, for: .pairedDevices)
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 2)

        let running = await node.diagnostics.serverSnapshot()
        #expect(running.state == .running)
        #expect(running.offReason == nil)
        #expect(running.lastError == nil)
        #expect(running.recoveryAttempts == 0)
        #expect(running.recoveringSources.isEmpty)
        #expect(running.lastTeardownReason
            == "persistenceFailure(source=pairedDevices message=\(Self.liveFailure))")
        #expect(await node.persistenceCoordinator.status(for: .pairedDevices)?.state == .verified)
        let recovered = harness.runtime.snapshot()
        #expect(recovered.committedGenerationIDs.count == 2)
        #expect(recovered.committedClientGenerationIDs.count == 2)
        // Peers can connect again: the new generation's listener is accepting, and its peer
        // client is dialing.
        #expect(recovered.listeners.filter { $0.generation == 2 && $0.isLive }.count == 1)
        #expect(recovered.clients.last?.stopCalls == 0)
        #expect(await harness.sleeper.durations == [.seconds(5), .seconds(10)])

        let lines = harness.log.lines
        #expect(lines.contains("error: persistence gate pairedDevices failed: \(Self.liveFailure)"))
        #expect(lines.contains { $0.hasPrefix(
            "notice: generation 1 torn down reason=persistenceFailure(source=pairedDevices "
                + "message=\(Self.liveFailure)) caller=HydrangeaNode/HydrangeaServerLifecycle.swift:")
        })
        #expect(lines.contains(
            "notice: server recovery started after persistence gate pairedDevices failed: "
                + "\(Self.liveFailure); first attempt in 5s"))
        #expect(lines.contains(
            "notice: server recovery attempt 1: re-verifying persistence gate pairedDevices"))
        #expect(lines.contains(
            "error: server recovery attempt 1 failed: persistence gate still does not verify: "
                + "pairedDevices(startup persistence preparation did not verify); "
                + "next attempt in 10s failures=1"))
        #expect(lines.contains(
            "notice: server recovery attempt 2: persistence gate pairedDevices verified; "
                + "restarting the server"))
        #expect(lines.contains { $0.hasPrefix("notice: generation ")
            && $0.hasSuffix(" committed; server recovery ended attempts=2") })
        await bounded("stop()") { await node.stop() }
    }

    // MARK: - Fencing: no generation past a newer failure

    @Test("A live failure handled after the commit and before publication leaves .off published, with no .running in between")
    func failureAfterCommitNeverPublishesRunning() async {
        let hold = OneShotHold()
        let harness = await HeldRecoveryHarness(afterCommit: { await hold.arrive($0) })
        let node = harness.node
        let publications = ServerPublications(node)
        let start = Task { await node.start() }
        // Generation 1 committed with a permit and is parked before anything is published.
        #expect(await hold.waitUntilHeld() == 1)
        #expect(await node.diagnostics.serverSnapshot().state == .starting)

        await bounded("the live failure") {
            await node.persistenceCoordinator.liveMutationFailed(
                .meshDispatch, message: "failed after the permit was read")
        }
        await harness.sleeper.waitUntilSleeping(1)  // the node handled it: recovery waits
        await hold.release()
        await bounded("start()") { await start.value }

        // The handler's first turn published .off; its teardown then republished the reason.
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().lastTeardownReason
                == "persistenceFailure(source=meshDispatch message=failed after the permit was read)"
        })
        let reason = "persistence gate meshDispatch failed: failed after the permit was read; "
            + "recovering"
        #expect(await recoveryEventually { publications.last?.offReason == reason })
        #expect(publications.states.contains(.starting))
        #expect(!publications.states.contains(.running))
        let off = await node.diagnostics.serverSnapshot()
        #expect(off.state == .off)
        #expect(off.desiredRunning)
        let afterStart = harness.runtime.snapshot()
        #expect(afterStart.hosts.count == 1)
        #expect(afterStart.hosts.first?.stopCalls == 1)
        // Nothing was handed out for the revoked generation: no lease, no peer client.
        #expect(afterStart.committedGenerationIDs.isEmpty)
        #expect(afterStart.clients.isEmpty)
        #expect(harness.log.lines.contains { $0.hasPrefix(
            "notice: generation 1 torn down reason=persistenceFailure(source=meshDispatch ")
        })

        // The recovery re-verifies, and only then does a generation run.
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 1)
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        #expect(harness.runtime.snapshot().committedGenerationIDs == [2])
        await bounded("stop()") { await node.stop() }
        #expect(await node.diagnostics.serverSnapshot().desiredRunning == false)
    }

    @Test("A permit revoked while the failure's handler is still on its way fails the final validation: .off goes out in that turn, the reconcile retires the generation, and .running is never published")
    func revocationAheadOfHandlerRetiresAtFinalValidation() async throws {
        let commit = OneShotHold()
        let notification = OneShotHold()
        let harness = await HeldRecoveryHarness(
            afterCommit: { await commit.arrive($0) },
            beforeFailureHandled: { await notification.arrive(0) })
        let node = harness.node
        let publications = ServerPublications(node)
        let start = Task { await node.start() }
        #expect(await commit.waitUntilHeld() == 1)

        // The coordinator records the failure and revokes the permit. Its notification is held
        // before it reaches the node, so the node has not heard of the failure.
        await bounded("the live failure") {
            await node.persistenceCoordinator.liveMutationFailed(
                .meshDispatch, message: "failed ahead of its handler")
        }
        #expect(await notification.waitUntilHeld() == 0)
        await commit.release()
        await bounded("start()") { await start.value }

        // The final validation found the permit revoked: .off in that same turn, and the
        // reconcile retired the generation itself.
        let retiredReason = "persistence gate meshDispatch failed: failed ahead of its handler"
        #expect(await recoveryEventually { publications.last?.offReason == retiredReason })
        #expect(publications.states.contains(.starting))
        #expect(!publications.states.contains(.running))
        let retired = harness.runtime.snapshot()
        #expect(retired.hosts.first?.stopCalls == 1)
        #expect(retired.committedGenerationIDs.isEmpty)
        #expect(retired.clients.isEmpty)
        let teardown = "notice: generation 1 torn down reason=persistenceFailure("
            + "source=meshDispatch message=failed ahead of its handler) "
            + "caller=HydrangeaNode/HydrangeaServerLifecycle.swift:"
        #expect(harness.log.lines.filter { $0.hasPrefix(teardown) }.count == 1)
        #expect(await harness.sleeper.durations.isEmpty)  // no recovery before the handler

        // The handler arrives: .off again, now recovering, and nothing left to tear down.
        await notification.release()
        await harness.sleeper.waitUntilSleeping(1)
        #expect(await recoveryEventually {
            publications.last?.offReason == retiredReason + "; recovering"
        })
        #expect(!publications.states.contains(.running))
        #expect(harness.runtime.snapshot().hosts.first?.stopCalls == 1)
        #expect(harness.log.lines.filter { $0.contains(" torn down reason=") }.count == 1)

        // The recovery restarts the server: every .running is that generation's, after the last
        // .off.
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 1)
        #expect(await recoveryEventually { publications.last?.state == .running })
        let states = publications.states
        let firstRunning = try #require(states.firstIndex(of: .running))
        let lastOff = try #require(states.lastIndex(of: .off))
        #expect(lastOff < firstRunning)
        #expect(harness.runtime.snapshot().committedGenerationIDs == [2])
        await bounded("stop()") { await node.stop() }
    }

    // MARK: - One fenced cleanup per generation

    @Test("An older failure's cleanup that resumes after stop() and start() replaced its generation, and a newer failure recovered a replacement, leaves the replacement committed and running and starts no recovery of its own")
    func olderCleanupIsFencedOffByNewerLifecycle() async throws {
        let projects = HeldProjectInputs()
        let clock = NodeTestClockProbe()
        let harness = await HeldRecoveryHarness(durabilityDataSource: projects, timeoutClock: clock)
        let node = harness.node
        let coordinator = node.persistenceCoordinator
        let publications = ServerPublications(node)
        await harness.startAndCommit()

        // Failure A's cleanup parks in its producer shutdown: a producer pass is held.
        await holdProducerPass(clock, projects)
        await bounded("failure A") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "failure A")
        }
        #expect(await recoveryEventually {
            publications.last?.offReason
                == "persistence gate meshDispatch failed: failure A; recovering"
        })
        #expect(harness.runtime.snapshot().hosts.first?.stopCalls == 0)

        // stop() and start() overlap it: the stop retires generation 1, and the start
        // re-prepares the failed gate and commits generation 2.
        await bounded("stop()") { await node.stop() }
        await bounded("start()") { await node.start() }
        await waitForClientCommits(harness.runtime, 2)
        await waitForProducerSleep(clock)

        // Failure B on generation 2: its own cleanup retires it, and its recovery commits
        // generation 3.
        await bounded("failure B") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "failure B")
        }
        await harness.sleeper.waitUntilSleeping(1)
        #expect(harness.runtime.snapshot().hosts.map(\.stopCalls) == [1, 1])
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 3)
        await waitForProducerSleep(clock)
        #expect(await recoveryEventually { publications.last?.state == .running })

        // Released, A's cleanup finds itself fenced off: it tears nothing down, starts no
        // recovery and publishes nothing.
        await projects.release()
        let superseded = "notice: cleanup after persistence gate meshDispatch failed superseded "
            + "after producer shutdown; committed generation 3"
        #expect(await recoveryEventually { harness.log.lines.contains(superseded) })

        #expect(await node.currentCommittedServer()?.generationID == 3)
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        let afterRelease = harness.runtime.snapshot()
        #expect(afterRelease.committedGenerationIDs == [1, 2, 3])
        #expect(afterRelease.hosts.map(\.stopCalls) == [1, 1, 0])
        // No .off follows the replacement's .running.
        let all = publications.all
        let recovering = try #require(all.lastIndex {
            $0.offReason == "persistence gate meshDispatch failed: failure B; recovering"
        })
        let replacement = try #require(all[recovering...].firstIndex { $0.state == .running })
        #expect(!all[replacement...].contains { $0.state == .off })
        #expect(all.last?.state == .running)
        // Exactly one recovery ran: B's.
        let lines = harness.log.lines
        #expect(lines.filter { $0.hasPrefix("notice: server recovery started ") } == [
            "notice: server recovery started after persistence gate meshDispatch failed: "
                + "failure B; first attempt in 5s",
        ])
        #expect(!lines.contains { $0.hasPrefix("notice: server recovery restarted ") })
        #expect(lines.filter { $0.hasSuffix(" committed; server recovery ended attempts=1") }
            .count == 1)
        #expect(lines.filter { $0.contains(" torn down reason=") }.count == 2)
        // A's late producer shutdown left generation 3's producer and its pump running.
        let producer = await node.activeDurabilityProducerGenerationID
        #expect(producer != nil)
        #expect(await node.durabilityAnnouncementPumpTask != nil)
        let durability = await node.diagnostics.durabilitySnapshot()
        #expect(durability.state == .running)
        #expect(durability.producerGenerationID == producer)
        await bounded("stop()") { await node.stop() }
    }

    // MARK: - Two sources

    // MARK: - stop() drains the recovery

    // MARK: - Every live failure is logged

    // MARK: - The reconcile refusal is reported

    // MARK: - Attributable teardown

    // MARK: - The run watchdog

    // MARK: - Host and peer-client stop notices

    // MARK: - Fixtures

    fileprivate static func policy(
        log: RecoveryLogRecorder,
        clock: ManualRecoveryClock = ManualRecoveryClock(),
        sleeper: RecoverySleeper = RecoverySleeper(),
        watchdog: RecoverySleeper = RecoverySleeper(),
        afterCommit: (@Sendable (UInt64) async -> Void)? = nil,
        beforeFailureHandled: (@Sendable () async -> Void)? = nil,
        beforeRunningPublication: (@Sendable (UInt64) -> Void)? = nil
    ) -> HydrangeaServerRecoveryPolicy {
        var policy = HydrangeaServerRecoveryPolicy()
        policy.sleep = { try await sleeper.sleep($0) }
        policy.watchdogSleep = { try await watchdog.sleep($0) }
        policy.now = { clock.now }
        policy.log = { level, message in
            log.record(level == .notice ? "notice" : "error", message)
        }
        policy.afterCommit = afterCommit
        policy.beforeFailureHandled = beforeFailureHandled
        policy.beforeRunningPublication = beforeRunningPublication
        return policy
    }

    /// Only the dispatch gate is active, and both its preparation and its serving gate are held
    /// on continuations by the test.
    fileprivate static func heldRuntime(
        preparation: HeldPreparation, serving: HeldServing
    ) -> HydrangeaPersistenceRuntime {
        let suite = "HydrangeaNodeServerRecoveryTests.\(UUID().uuidString)"
        return HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: UserDefaults(suiteName: suite)!, domainName: suite),
            legacyPortFactory: { _ in NodeTestPersistenceLegacyPort() },
            dispatchPreparation: HydrangeaPersistencePreparation(
                prepare: { await preparation.prepare() }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: { await serving.enable() },
                disable: { await serving.disable() },
                isEnabled: { await serving.enabled }))
    }

    private static var nodeSourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/HydrangeaNode")
    }

    /// The text between `opening` and the first `closing` after it: a declaration's body when
    /// `closing` is its closing line.
    fileprivate static func body(
        of opening: String, in source: String, closing: String = "\n    }\n"
    ) throws -> String {
        let start = try #require(source.range(of: opening))
        let end = try #require(source.range(
            of: closing, range: start.upperBound..<source.endIndex))
        return String(source[start.upperBound..<end.lowerBound])
    }
}

/// A node whose only gate the test holds, with recovery sleeps, clock and log captured. Not
/// started: a test that suspends the first generation starts it itself.
private struct HeldRecoveryHarness {
    let preparation = HeldPreparation()
    let serving = HeldServing()
    let runtime: NodeTestRuntime
    let node: HydrangeaNode
    let log = RecoveryLogRecorder()
    let clock = ManualRecoveryClock()
    let sleeper = RecoverySleeper()

    /// With `timeoutClock`, only the durability producer's 10 s sleeps go to it.
    init(
        suspension: NodeTestSuspension? = nil,
        afterCommit: (@Sendable (UInt64) async -> Void)? = nil,
        beforeFailureHandled: (@Sendable () async -> Void)? = nil,
        beforeRunningPublication: (@Sendable (UInt64) -> Void)? = nil,
        durabilityDataSource: any HydrangeaDurabilityDataSource =
            NodeTestEmptyDurabilityDataSource(),
        timeoutClock: NodeTestClockProbe? = nil
    ) async {
        runtime = NodeTestRuntime(
            suspension: suspension,
            durabilityDataSource: durabilityDataSource,
            persistenceRuntime: HydrangeaNodeServerRecoveryTests.heldRuntime(
                preparation: preparation, serving: serving),
            timeoutClock: timeoutClock,
            probedSleepDurations: timeoutClock == nil ? nil : [.seconds(10)])
        RecoveryHeldGates.shared.register(runtime.gate)
        if let timeoutClock { RecoveryHeldGates.shared.register(timeoutClock) }
        node = runtime.makeNode(enabled: [.lan])
        await node.setServerRecoveryPolicy(HydrangeaNodeServerRecoveryTests.policy(
            log: log, clock: clock, sleeper: sleeper, afterCommit: afterCommit,
            beforeFailureHandled: beforeFailureHandled,
            beforeRunningPublication: beforeRunningPublication))
    }

    func startAndCommit(sourceLocation: SourceLocation = #_sourceLocation) async {
        let node = node
        await bounded("start()", sourceLocation: sourceLocation) { await node.start() }
        await waitForClientCommits(runtime, 1, sourceLocation: sourceLocation)
    }

    var failureLines: [String] {
        log.lines.filter { $0.hasPrefix("error: server recovery attempt ") }
    }
}

/// A gate preparation: every call is counted and records its write as it returns. While a hold
/// is armed, the next call parks until `release` answers it.
actor HeldPreparation: RecoveryHeldGate {
    nonisolated let events = RecoveryLogRecorder()
    private(set) var calls = 0
    private(set) var heldCount = 0
    private var result = true
    private var holdsNext = false
    private var held: [CheckedContinuation<Bool, Never>] = []
    private var heldWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init() {
        RecoveryHeldGates.shared.register(self)
    }

    func prepare() async -> Bool {
        calls += 1
        let call = calls
        var answer = result
        if holdsNext {
            holdsNext = false
            heldCount += 1
            let ready = heldWaiters.filter { heldCount >= $0.0 }
            heldWaiters.removeAll { heldCount >= $0.0 }
            for (_, waiter) in ready { waiter.resume() }
            answer = await withCheckedContinuation { held.append($0) }
        }
        events.record("preparation", "wrote call=\(call)")
        return answer
    }

    func holdNext() { holdsNext = true }

    func setResult(_ value: Bool) { result = value }

    func waitUntilHeld(
        _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        guard heldCount < count else { return }
        await bounded("\(count) held preparations", sourceLocation: sourceLocation) {
            await self.parkUntilHeld(count)
        }
    }

    private func parkUntilHeld(_ count: Int) async {
        guard heldCount < count else { return }
        await withCheckedContinuation { heldWaiters.append((count, $0)) }
    }

    func release(_ answer: Bool) {
        guard !held.isEmpty else { return }
        held.removeFirst().resume(returning: answer)
    }

    func openForTimeout() {
        holdsNext = false
        let parked = held
        held.removeAll()
        for continuation in parked { continuation.resume(returning: result) }
        let waiting = heldWaiters
        heldWaiters.removeAll()
        for (_, waiter) in waiting { waiter.resume() }
    }
}

/// A serving gate whose next enable can be held until released. With `events`, each completed
/// enable is recorded there.
actor HeldServing: RecoveryHeldGate {
    nonisolated let events: RecoveryLogRecorder?
    private(set) var enabled = false
    private var holdsNextEnable = false
    private var heldEnable: CheckedContinuation<Void, Never>?
    private var enableWaiter: CheckedContinuation<Void, Never>?

    init(events: RecoveryLogRecorder? = nil) {
        self.events = events
        RecoveryHeldGates.shared.register(self)
    }

    func enable() async {
        if holdsNextEnable {
            holdsNextEnable = false
            await withCheckedContinuation { continuation in
                heldEnable = continuation
                enableWaiter?.resume()
                enableWaiter = nil
            }
        }
        enabled = true
        events?.record("serving", "enabled")
    }

    func disable() { enabled = false }

    func holdNextEnable() { holdsNextEnable = true }

    func waitUntilEnableHeld(sourceLocation: SourceLocation = #_sourceLocation) async {
        guard heldEnable == nil else { return }
        await bounded("the held enable", sourceLocation: sourceLocation) {
            await self.parkUntilEnableHeld()
        }
    }

    private func parkUntilEnableHeld() async {
        guard heldEnable == nil else { return }
        await withCheckedContinuation { enableWaiter = $0 }
    }

    func releaseEnable() {
        heldEnable?.resume()
        heldEnable = nil
    }

    func openForTimeout() {
        holdsNextEnable = false
        releaseEnable()
        enableWaiter?.resume()
        enableWaiter = nil
    }
}

/// A running node on the full persistence runtime, with recovery sleeps, clock and log captured.
private struct RecoveryHarness {
    let fixture: NodeTestPersistenceImportFixture
    let runtime: NodeTestRuntime
    let node: HydrangeaNode
    let log = RecoveryLogRecorder()
    let clock = ManualRecoveryClock()
    let sleeper = RecoverySleeper()

    init() async throws {
        fixture = try makeNodeTestPersistenceImportFixture()
        runtime = NodeTestRuntime(persistenceRuntime: fixture.runtime)
        RecoveryHeldGates.shared.register(runtime.gate)
        let node = runtime.makeNode(enabled: [.lan])
        self.node = node
        await node.setServerRecoveryPolicy(HydrangeaNodeServerRecoveryTests.policy(
            log: log, clock: clock, sleeper: sleeper))
        await bounded("start()") { await node.start() }
        await waitForClientCommits(runtime, 1)
    }

    var failureLines: [String] {
        log.lines.filter { $0.hasPrefix("error: server recovery attempt ") }
    }
}

/// Parks the first caller that arrives (a commit with its generation, or a failure's
/// notification) until released; later arrivals pass straight through.
actor OneShotHold: RecoveryHeldGate {
    private var armed = true
    private var heldValue: UInt64?
    private var held: CheckedContinuation<Void, Never>?
    private var arrivalWaiter: CheckedContinuation<UInt64, Never>?

    init() {
        RecoveryHeldGates.shared.register(self)
    }

    func arrive(_ value: UInt64) async {
        guard armed else { return }
        armed = false
        heldValue = value
        arrivalWaiter?.resume(returning: value)
        arrivalWaiter = nil
        await withCheckedContinuation { held = $0 }
    }

    /// The parked arrival's value; nil (with an issue recorded) if none arrives within 30 s.
    func waitUntilHeld(sourceLocation: SourceLocation = #_sourceLocation) async -> UInt64? {
        if let heldValue { return heldValue }
        return await bounded("an arrival to park", sourceLocation: sourceLocation) {
            await self.parkUntilHeld()
        }
    }

    private func parkUntilHeld() async -> UInt64 {
        if let heldValue { return heldValue }
        return await withCheckedContinuation { arrivalWaiter = $0 }
    }

    func release() {
        held?.resume()
        held = nil
    }

    func openForTimeout() {
        armed = false
        release()
        arrivalWaiter?.resume(returning: heldValue ?? 0)
        arrivalWaiter = nil
    }
}

/// A durability data source whose project reads park while a hold is on: the producer pass
/// reads projects first, so a held read keeps the producer, and its shutdown, from finishing.
actor HeldProjectInputs: HydrangeaDurabilityDataSource, RecoveryHeldGate {
    private let empty = NodeTestEmptyDurabilityDataSource()
    private var holding = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var parkWaiter: CheckedContinuation<Void, Never>?

    init() {
        RecoveryHeldGates.shared.register(self)
    }

    var isHeld: Bool { !parked.isEmpty }

    func hold() { holding = true }

    func release() {
        holding = false
        let waiting = parked
        parked.removeAll()
        for continuation in waiting { continuation.resume() }
    }

    func waitUntilHeld(sourceLocation: SourceLocation = #_sourceLocation) async {
        guard parked.isEmpty else { return }
        await bounded("a parked project read", sourceLocation: sourceLocation) {
            await self.parkUntilHeld()
        }
    }

    private func parkUntilHeld() async {
        guard parked.isEmpty else { return }
        await withCheckedContinuation { parkWaiter = $0 }
    }

    func openForTimeout() {
        release()
        parkWaiter?.resume()
        parkWaiter = nil
    }

    func projectInputs() async -> [HydrangeaService.ProjectInput] {
        if holding {
            await withCheckedContinuation { continuation in
                parked.append(continuation)
                parkWaiter?.resume()
                parkWaiter = nil
            }
        }
        return await empty.projectInputs()
    }

    func capturableSessions() async -> [HydrangeaService.SessionInput] {
        await empty.capturableSessions()
    }

    func storageInventory() async -> HydrangeaStorageInventorySnapshot? {
        await empty.storageInventory()
    }

    func retentionInventory() async -> [HydrangeaRetentionProjectInventory] {
        await empty.retentionInventory()
    }

    func lockContexts() async -> [HydrangeaLockContext] {
        await empty.lockContexts()
    }

    func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        await empty.prepareWorktreesForLockGrant(batch)
    }
}

/// Every server and durability diagnostics publication, and every head announced, in the
/// order the node made them, read from its event stream.
final class ServerPublications: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [HydrangeaServerDiagnostics] = []
    private var recordedDurability: [HydrangeaDurabilityDiagnostics] = []
    private var recordedHeads: [HydrangeaHead] = []

    init(_ node: HydrangeaNode) {
        let events = node.events
        Task { [self] in
            for await event in events { record(event) }
        }
    }

    private func record(_ event: HydrangeaNode.Event) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .serverDiagnosticsChanged(let snapshot): recorded.append(snapshot)
        case .durabilityDiagnosticsChanged(let snapshot): recordedDurability.append(snapshot)
        case .headAdvanced(let head): recordedHeads.append(head)
        default: break
        }
    }

    var all: [HydrangeaServerDiagnostics] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    var states: [HydrangeaServerState] { all.map(\.state) }
    var last: HydrangeaServerDiagnostics? { all.last }

    var durability: [HydrangeaDurabilityDiagnostics] {
        lock.lock(); defer { lock.unlock() }
        return recordedDurability
    }

    var heads: [HydrangeaHead] {
        lock.lock(); defer { lock.unlock() }
        return recordedHeads
    }
}

/// Parks the running producer's next pass in its data source, so a producer shutdown waits on
/// it until `projects.release()`.
private func holdProducerPass(
    _ clock: NodeTestClockProbe, _ projects: HeldProjectInputs,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    await waitForProducerSleep(clock, sourceLocation: sourceLocation)
    await projects.hold()
    await clock.releaseOne(duration: .seconds(10))
    await projects.waitUntilHeld(sourceLocation: sourceLocation)
}

/// Waits until a producer is parked in its 10 s sleep, so cancelling it cannot race its start.
private func waitForProducerSleep(
    _ clock: NodeTestClockProbe, sourceLocation: SourceLocation = #_sourceLocation
) async {
    await bounded("a producer's 10 s sleep", sourceLocation: sourceLocation) {
        await clock.waitUntilSleeping(duration: .seconds(10))
    }
}

/// Waits on `operation` for at most 30 s. The deadline is a timer task of its own, so an
/// operation that never returns still ends the wait: the timeout records an issue at the caller,
/// cancels the operation, opens every gate the suite holds (so whatever parked behind one
/// finishes and later joins return), and resumes the caller with nil. Every join and every
/// continuation wait in this suite goes through here.
@discardableResult
private func bounded<T: Sendable>(
    _ what: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: @escaping @Sendable () async -> T
) async -> T? {
    let race = BoundedWaitRace<T>()
    let work = Task { race.finish(.finished(await operation())) }
    let timer = Task {
        try? await Task.sleep(for: .seconds(30))
        race.finish(.timedOut)
    }
    let outcome = await race.outcome()
    timer.cancel()
    guard case .finished(let value) = outcome else {
        Issue.record("timed out after 30 s waiting for \(what)", sourceLocation: sourceLocation)
        work.cancel()
        await RecoveryHeldGates.shared.openAll()
        return nil
    }
    return value
}

/// The first of an operation and its timeout to finish.
private final class BoundedWaitRace<T: Sendable>: @unchecked Sendable {
    enum Outcome: Sendable {
        case finished(T)
        case timedOut
    }

    private let lock = NSLock()
    private var settled: Outcome?
    private var waiter: CheckedContinuation<Outcome, Never>?

    func finish(_ outcome: Outcome) {
        lock.lock()
        guard settled == nil else {
            lock.unlock()
            return
        }
        settled = outcome
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: outcome)
    }

    func outcome() async -> Outcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let settled {
                lock.unlock()
                continuation.resume(returning: settled)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

private func waitForClientCommits(
    _ runtime: NodeTestRuntime, _ count: Int,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    await bounded("\(count) client commits", sourceLocation: sourceLocation) {
        await runtime.clientCommitSignal.waitUntilCount(count)
    }
}

/// Polls `predicate` every 5 ms until it holds. The polling runs inside `bounded`, racing the
/// 30 s deadline, so even a predicate that never returns ends the wait: recorded, with the held
/// gates opened, and reported false.
private func recoveryEventually(
    _ what: String = "a condition to hold",
    sourceLocation: SourceLocation = #_sourceLocation,
    _ predicate: @escaping @Sendable () async -> Bool
) async -> Bool {
    await bounded(what, sourceLocation: sourceLocation) {
        while !Task.isCancelled {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    } ?? false
}

/// A gate a test holds: a preparation, a serving enable, a one-shot hold, parked sleeps, a held
/// project read, the runtime's suspension gate or the producer's clock.
protocol RecoveryHeldGate: AnyObject, Sendable {
    /// Lets everything parked on the gate go, and disarms any hold not yet taken.
    func openForTimeout() async
}

/// Every gate this suite holds, weakly. A bounded wait that times out opens them all, so the work
/// parked behind one finishes and the test's later joins return instead of hanging the run.
final class RecoveryHeldGates: @unchecked Sendable {
    static let shared = RecoveryHeldGates()

    private struct Entry {
        weak var gate: (any RecoveryHeldGate)?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func register(_ gate: any RecoveryHeldGate) {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll { $0.gate == nil }
        entries.append(Entry(gate: gate))
    }

    func openAll() async {
        for gate in live() { await gate.openForTimeout() }
    }

    private func live() -> [any RecoveryHeldGate] {
        lock.lock(); defer { lock.unlock() }
        return entries.compactMap(\.gate)
    }
}

extension NodeTestClockProbe: RecoveryHeldGate {
    func openForTimeout() { releaseAll() }
}

extension NodeTestSuspensionGate: RecoveryHeldGate {
    func openForTimeout() { release() }
}

final class RecoveryLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func record(_ level: String, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        recorded.append("\(level): \(message)")
    }

    var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }
}

final class ManualRecoveryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now

    var now: ContinuousClock.Instant {
        lock.lock(); defer { lock.unlock() }
        return instant
    }

    func advance(by duration: Duration) {
        lock.lock(); defer { lock.unlock() }
        instant = instant.advanced(by: duration)
    }
}

/// Parks every sleep until released, in order, and records each requested duration.
actor RecoverySleeper: RecoveryHeldGate {
    private(set) var durations: [Duration] = []
    private(set) var cancelled = 0
    private var pending: [(UUID, CheckedContinuation<Void, Error>)] = []
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init() {
        RecoveryHeldGates.shared.register(self)
    }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                // Cancelled before parking: the cancel handler has already run and found nothing.
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                durations.append(duration)
                pending.append((id, continuation))
                let ready = arrivalWaiters.filter { durations.count >= $0.0 }
                arrivalWaiters.removeAll { durations.count >= $0.0 }
                for (_, waiter) in ready { waiter.resume() }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func waitUntilSleeping(
        _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        guard durations.count < count else { return }
        await bounded("\(count) sleeps", sourceLocation: sourceLocation) {
            await self.parkUntilSleeping(count)
        }
    }

    private func parkUntilSleeping(_ count: Int) async {
        guard durations.count < count else { return }
        await withCheckedContinuation { arrivalWaiters.append((count, $0)) }
    }

    func releaseNext() {
        guard !pending.isEmpty else { return }
        pending.removeFirst().1.resume()
    }

    /// Ends every parked sleep as cancelled, so the loop sleeping in it stops.
    func openForTimeout() {
        let parked = pending
        pending.removeAll()
        for (_, continuation) in parked { continuation.resume(throwing: CancellationError()) }
        let waiting = arrivalWaiters
        arrivalWaiters.removeAll()
        for (_, waiter) in waiting { waiter.resume() }
    }

    private func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.0 == id }) else { return }
        cancelled += 1
        pending.remove(at: index).1.resume(throwing: CancellationError())
    }
}

