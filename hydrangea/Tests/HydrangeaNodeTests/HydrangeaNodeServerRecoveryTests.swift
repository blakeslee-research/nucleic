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

    @Test("Backoff doubles from 5 s and caps at 60 s")
    func backoffDoublesAndCaps() {
        let policy = HydrangeaServerRecoveryPolicy()
        let waits = (1...7).map { policy.backoff(attempt: $0) }
        #expect(waits == [5, 10, 20, 40, 60, 60, 60].map { Duration.seconds($0) })
        #expect(policy.backoff(attempt: 500) == .seconds(60))
    }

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

    @Test("Recovery backs off 5, 10, 20, 40, 60, 60 s and logs an error for the first three failures, then once a minute")
    func backoffCapsAndFailureLogsThrottle() async throws {
        let harness = try await RecoveryHarness()
        defer { harness.fixture.remove() }
        let node = harness.node
        await harness.fixture.legacyPort.replaceExternally(Self.unreadable, for: .pairedDevices)
        await bounded("the live failure") {
            await node.persistenceCoordinator.pairedDevicesMutationFailed(Self.liveFailure)
        }

        // Five failed attempts with the clock standing still: errors for 1–3 only.
        for attempt in 1...5 {
            await harness.sleeper.waitUntilSleeping(attempt)
            await harness.sleeper.releaseNext()
        }
        await harness.sleeper.waitUntilSleeping(6)
        #expect(harness.failureLines.count == 3)
        // A minute later the sixth failure is reported again.
        harness.clock.advance(by: .seconds(61))
        await harness.sleeper.releaseNext()
        await harness.sleeper.waitUntilSleeping(7)

        #expect(await harness.sleeper.durations
            == [5, 10, 20, 40, 60, 60, 60].map { Duration.seconds($0) })
        let failures = harness.failureLines
        #expect(failures.count == 4)
        #expect(failures.last?.hasPrefix("error: server recovery attempt 6 failed: ") == true)
        #expect(failures.last?.hasSuffix("next attempt in 60s failures=6") == true)
        // Every attempt is a notice; the recovery's own re-verifications add no gate errors.
        #expect(harness.log.lines.filter {
            $0.hasPrefix("notice: server recovery attempt ") && $0.contains("re-verifying")
        }.count == 6)
        #expect(harness.log.lines.filter {
            $0.hasPrefix("error: persistence gate pairedDevices failed")
        }.count == 1)
        #expect(await node.diagnostics.serverSnapshot().recoveryAttempts == 6)
        #expect(harness.runtime.snapshot().hosts.count == 1)
        await bounded("stop()") { await node.stop() }
    }

    @Test("A second live failure during recovery restarts the backoff")
    func secondFailureRestartsBackoff() async throws {
        let harness = try await RecoveryHarness()
        defer { harness.fixture.remove() }
        let node = harness.node
        await harness.fixture.legacyPort.replaceExternally(Self.unreadable, for: .pairedDevices)
        await bounded("the first live failure") {
            await node.persistenceCoordinator.pairedDevicesMutationFailed(Self.liveFailure)
        }

        await harness.sleeper.waitUntilSleeping(1)
        await harness.sleeper.releaseNext()
        await harness.sleeper.waitUntilSleeping(2)  // waiting out 10 s before attempt 2
        #expect(await node.diagnostics.serverSnapshot().recoveryAttempts == 1)

        await bounded("the second live failure") {
            await node.persistenceCoordinator.pairedDevicesMutationFailed("second failure")
        }
        await harness.sleeper.waitUntilSleeping(3)

        #expect(await harness.sleeper.durations == [.seconds(5), .seconds(10), .seconds(5)])
        #expect(await recoveryEventually { await harness.sleeper.cancelled == 1 })
        #expect(await node.diagnostics.serverSnapshot().recoveryAttempts == 0)
        #expect(await node.diagnostics.serverSnapshot().offReason
            == "persistence gate pairedDevices failed: second failure; recovering")
        #expect(harness.log.lines.contains(
            "notice: server recovery restarted after persistence gate pairedDevices failed: "
                + "second failure; first attempt in 5s"))

        // The restarted loop still recovers.
        await harness.fixture.legacyPort.replaceExternally(nil, for: .pairedDevices)
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 2)
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        await bounded("stop()") { await node.stop() }
    }

    @Test("stop() cancels the recovery and returns once its loop has ended")
    func stopCancelsRecovery() async throws {
        let harness = try await RecoveryHarness()
        defer { harness.fixture.remove() }
        let node = harness.node
        await harness.fixture.legacyPort.replaceExternally(Self.unreadable, for: .pairedDevices)
        await bounded("the live failure") {
            await node.persistenceCoordinator.pairedDevicesMutationFailed(Self.liveFailure)
        }
        await harness.sleeper.waitUntilSleeping(1)
        #expect(await node.diagnostics.serverSnapshot().recoveringSources == [.pairedDevices])

        await bounded("stop()") { await node.stop() }

        // stop() drained the loop, so its cancelled sleep is the last it will ever take.
        #expect(await harness.sleeper.cancelled == 1)
        let stopped = await node.diagnostics.serverSnapshot()
        #expect(stopped.state == .off)
        #expect(stopped.recoveryAttempts == 0)
        #expect(stopped.recoveringSources.isEmpty)
        await harness.fixture.legacyPort.replaceExternally(nil, for: .pairedDevices)
        #expect(await harness.sleeper.durations == [.seconds(5)])
        #expect(harness.runtime.snapshot().hosts.count == 1)
        #expect(!harness.log.lines.contains { $0.contains("server recovery attempt") })
    }

    // MARK: - Fencing: no generation past a newer failure

    @Test("A second live failure while the recovery re-verifies never commits a server, and the replacement recovery verifies afresh")
    func secondFailureDuringReverifyNeverCommits() async {
        let harness = await HeldRecoveryHarness()
        let node = harness.node
        let coordinator = node.persistenceCoordinator
        await harness.startAndCommit()
        await bounded("the first live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "first failure")
        }
        await harness.sleeper.waitUntilSleeping(1)

        // Attempt 1 of the first recovery parks inside its re-verification.
        await harness.preparation.holdNext()
        await harness.sleeper.releaseNext()
        await harness.preparation.waitUntilHeld(1)

        // The second failure lands mid-verification and replaces the recovery.
        await bounded("the second live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "second failure")
        }
        await harness.sleeper.waitUntilSleeping(2)

        // The obsolete verification now succeeds. The replacement must still prepare afresh —
        // its own preparation parks too, and until it answers nothing may commit.
        await harness.preparation.holdNext()
        await harness.preparation.release(true)
        await harness.sleeper.releaseNext()
        #expect(await recoveryEventually { await harness.preparation.heldCount == 2 })
        #expect(harness.runtime.snapshot().committedGenerationIDs.count == 1)
        #expect(await coordinator.status(for: .meshDispatch)?.state == .preparing)
        #expect(await node.diagnostics.serverSnapshot().state == .off)

        await harness.preparation.release(true)
        await waitForClientCommits(harness.runtime, 2)
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        #expect(harness.runtime.snapshot().committedGenerationIDs.count == 2)
        #expect(await harness.preparation.calls == 3)
        #expect(await coordinator.status(for: .meshDispatch)?.state == .verified)
        let lines = harness.log.lines
        #expect(lines.contains(
            "notice: server recovery restarted after persistence gate meshDispatch failed: "
                + "second failure; first attempt in 5s"))
        // Only the replacement's attempt verified; the superseded one ended silently.
        #expect(lines.filter {
            $0 == "notice: server recovery attempt 1: persistence gate meshDispatch verified; "
                + "restarting the server"
        }.count == 1)
        await bounded("stop()") { await node.stop() }
    }

    @Test("A live failure while a reconcile starts its generation ends that reconcile: nothing commits past the failed gate")
    func liveFailureDuringStartEndsReconcile() async {
        let harness = await HeldRecoveryHarness(suspension: .hostStart)
        let node = harness.node
        let start = Task { await node.start() }
        await bounded("the host start to park") { await harness.runtime.gate.waitUntilReached() }

        await bounded("the live failure") {
            await node.persistenceCoordinator.liveMutationFailed(
                .meshDispatch, message: "failed while starting")
        }
        await harness.sleeper.waitUntilSleeping(1)  // the node handled it: recovery waits
        await harness.runtime.gate.release()
        await bounded("start()") { await start.value }

        // The started host was abandoned and no retry iteration began a generation of its own.
        let afterStart = harness.runtime.snapshot()
        #expect(afterStart.committedGenerationIDs.isEmpty)
        #expect(afterStart.hosts.count == 1)
        #expect(afterStart.hosts.first?.stopCalls == 1)
        #expect(await node.diagnostics.serverSnapshot().state == .off)
        #expect(await node.persistenceCoordinator.status(for: .meshDispatch)?.state == .failed)

        // The recovery re-verifies, and only then is a generation committed.
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 1)
        #expect(await harness.preparation.calls == 2)
        #expect(harness.runtime.snapshot().committedGenerationIDs.count == 1)
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        await bounded("stop()") { await node.stop() }
    }

    @Test("A preparation that started before a newer live failure finishes, but never verifies the source")
    func stalePreparationDoesNotVerify() async {
        let preparation = HeldPreparation()
        let serving = HeldServing()
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: Self.heldRuntime(preparation: preparation, serving: serving))
        let log = RecoveryLogRecorder()
        await coordinator.setGateFailureLog { log.record("error", $0) }

        await preparation.holdNext()
        let stale = Task { await coordinator.prepareAndRequireVerified(.serverPrerequisites) }
        await preparation.waitUntilHeld(1)
        await bounded("the live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "newer failure")
        }
        await preparation.release(true)

        #expect(await bounded("the stale preparation") { await stale.value } == false)
        let status = await coordinator.status(for: .meshDispatch)
        #expect(status?.state == .failed)
        #expect(status?.failure?.message == "newer failure")
        #expect(await serving.enabled == false)
        #expect(log.lines == ["error: persistence gate meshDispatch failed: newer failure"])

        // The next caller verifies with a preparation that started after the failure.
        #expect(await bounded("the re-verification") {
            await coordinator.reverifyFailedSource(.meshDispatch)
        } == true)
        #expect(await preparation.calls == 2)
        #expect(await coordinator.status(for: .meshDispatch)?.state == .verified)
        #expect(await serving.enabled)
    }

    @Test("A live failure that lands while serving is being enabled wins: serving ends disabled and the gate failed")
    func failureDuringServingEnableWins() async {
        let preparation = HeldPreparation()
        let serving = HeldServing()
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: Self.heldRuntime(preparation: preparation, serving: serving))

        await serving.holdNextEnable()
        let stale = Task { await coordinator.prepareAndRequireVerified(.serverPrerequisites) }
        await serving.waitUntilEnableHeld()
        await bounded("the live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "failed while enabling")
        }
        await serving.releaseEnable()

        #expect(await bounded("the stale preparation") { await stale.value } == false)
        #expect(await serving.enabled == false)
        let status = await coordinator.status(for: .meshDispatch)
        #expect(status?.state == .failed)
        #expect(status?.failure?.message == "failed while enabling")
    }

    @Test("An enable that a live failure overtook, completing after a newer preparation verified, leaves that gate verified and serving enabled")
    func overtakenEnableDoesNotDisableNewerGate() async {
        let preparation = HeldPreparation()
        let serving = HeldServing()
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: Self.heldRuntime(preparation: preparation, serving: serving))

        // A parks in its serving enable, and the failure overtakes it.
        await serving.holdNextEnable()
        let overtaken = Task { await coordinator.prepareAndRequireVerified(.serverPrerequisites) }
        await serving.waitUntilEnableHeld()
        await bounded("the live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "failed while A enabled")
        }
        #expect(await serving.enabled == false)

        // B, started after the failure, runs to verified while A is still parked.
        #expect(await bounded("B's re-verification") {
            await coordinator.reverifyFailedSource(.meshDispatch)
        } == true)
        #expect(await coordinator.status(for: .meshDispatch)?.state == .verified)
        #expect(await serving.enabled)

        // A completes: stale, so it changes nothing of B's.
        await serving.releaseEnable()
        #expect(await bounded("the overtaken preparation") { await overtaken.value } == false)
        #expect(await coordinator.status(for: .meshDispatch)?.state == .verified)
        #expect(await serving.enabled)
        #expect(await preparation.calls == 2)
        #expect(await coordinator.admitServing() != nil)
    }

    @Test("A serving permit stays current only until a live failure, a gate leaving .verified or revokeServing(), even once the gate verifies again")
    func servingPermitIsRevoked() async throws {
        let preparation = HeldPreparation()
        let serving = HeldServing()
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: Self.heldRuntime(preparation: preparation, serving: serving))
        #expect(await coordinator.admitServing() == nil)
        #expect(await bounded("the preparation") {
            await coordinator.prepareAndRequireVerified(.serverPrerequisites)
        } == true)
        let permit = try #require(await coordinator.admitServing())
        // Checked without an actor hop.
        #expect(coordinator.permitIsCurrent(permit))

        await bounded("the live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "revokes the permit")
        }
        #expect(await coordinator.admitServing() == nil)
        #expect(coordinator.permitIsCurrent(permit) == false)
        #expect(coordinator.servingRevocation(of: permit)
            == .gate(.meshDispatch, message: "revokes the permit"))
        // The gate verifies again; the permit still predates the failure.
        #expect(await bounded("the re-verification") {
            await coordinator.reverifyFailedSource(.meshDispatch)
        } == true)
        #expect(coordinator.permitIsCurrent(permit) == false)

        // A gate that stops verifying any other way revokes too.
        let fresh = try #require(await coordinator.admitServing())
        await coordinator.transition(.meshDispatch, to: .blocked)
        #expect(coordinator.permitIsCurrent(fresh) == false)
        #expect(await bounded("the re-verification") {
            await coordinator.reverifyFailedSource(.meshDispatch)
        } == true)

        let last = try #require(await coordinator.admitServing())
        #expect(coordinator.permitIsCurrent(last))
        coordinator.revokeServing()
        #expect(coordinator.permitIsCurrent(last) == false)
        #expect(coordinator.servingRevocation(of: last) == .stop)
    }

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

    @Test("Once the coordinator revokes a running generation's permit, any republication shows .off with the reason, never .running, and nothing serves the generation, even before the failure's handler runs")
    func republicationAfterRevocationShowsOff() async throws {
        let notification = OneShotHold()
        let harness = await HeldRecoveryHarness(
            beforeFailureHandled: { await notification.arrive(0) })
        let node = harness.node
        let publications = ServerPublications(node)
        await harness.startAndCommit()
        #expect(await node.diagnostics.serverSnapshot().state == .running)

        await bounded("the live failure") {
            await node.persistenceCoordinator.liveMutationFailed(
                .meshDispatch, message: "failed while running")
        }
        #expect(await notification.waitUntilHeld() == 0)
        // The node has not heard of the failure. A republication now (as a transport status or
        // pairing change makes) already shows .off.
        await node.publishCurrentServerDiagnostics()
        let reason = "persistence gate meshDispatch failed: failed while running"
        let republished = await node.diagnostics.serverSnapshot()
        #expect(republished.state == .off)
        #expect(republished.offReason == reason)
        #expect(harness.runtime.snapshot().hosts.first?.stopCalls == 0)
        // The node still owns the generation, so none of its requests fall back to the host
        // bridge, but nothing is installed for it any more: that gate consults the permit.
        #expect(await node.currentCommittedServer(expectedGenerationID: 1) != nil)
        #expect(await node.clientGenerationIsNodeOwned(1))
        #expect(await node.servingCommittedServer(expectedGenerationID: 1) == nil)

        // The handler then retires the generation; nothing after the revocation was .running.
        await notification.release()
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().lastTeardownReason
                == "persistenceFailure(source=meshDispatch message=failed while running)"
        })
        #expect(await recoveryEventually { publications.all.contains { $0.offReason == reason } })
        let all = publications.all
        let revoked = try #require(all.firstIndex { $0.offReason == reason })
        #expect(!all[revoked...].contains { $0.state == .running })
        #expect(harness.runtime.snapshot().hosts.first?.stopCalls == 1)
        await bounded("stop()") { await node.stop() }
    }

    @Test("The final validation and the .running publication run in one synchronous call, and its verdict is what the publication's critical section published")
    func finalValidationAndPublicationShareOneTurn() throws {
        let source = try Self.nodeSource("Server/HydrangeaServerLifecycle.swift")
        let body = try Self.body(
            of: "    func publishRunningIfServing(\n"
                + "        _ committed: HydrangeaCommittedServer, permit: HydrangeaServingPermit\n"
                + "    ) -> HydrangeaServingPublication {\n",
            in: source)
        // Synchronous, so the compiler admits no await inside it; pinned so it stays that way.
        #expect(!body.contains("await"))
        // The node's own check, then the seam, then the lifecycle's one `.running` publication,
        // whose outcome (decided inside the critical section) is the verdict.
        let ownership = try #require(body.range(
            of: "currentCommittedServer(expectedGenerationID: committed.generationID)"))
        let seam = try #require(body.range(
            of: "serverRecoveryPolicy.beforeRunningPublication?(committed.generationID)"))
        let running = try #require(body.range(of: "state: .running"))
        let verdict = try #require(body.range(
            of: "case .revoked(let revocation): return .revokedByCoordinator(revocation)"))
        #expect(ownership.lowerBound < seam.lowerBound)
        #expect(seam.lowerBound < running.lowerBound)
        #expect(running.lowerBound < verdict.lowerBound)
        #expect(body.contains("let outcome = publishServerDiagnosticsNow("))
        #expect(source.components(separatedBy: "state: .running").count - 1 == 1)
        // The reconcile calls it without an await and retires the generation on the verdict,
        // before any lease is handed out.
        #expect(source.contains(
            "            switch publishRunningIfServing(committed, permit: permit) {"))
        #expect(!source.contains("await publishRunningIfServing("))
        let reconcile = try Self.body(
            of: "    func reconcileServerIfNeeded() async {\n", in: source)
        let decision = try #require(reconcile.range(
            of: "            case .revokedByCoordinator(let revocation):"))
        let retire = try #require(reconcile.range(
            of: "await tearDownCommittedServer(\n"
                + "                    reason: Self.teardownReason(for: revocation), "
                + "publishOff: false)\n                return"))
        // The lease's fold is a detached follow-up now (the reconcile only launches it), so it
        // is launched after the verdict, never before a revoked generation is retired.
        let lease = try #require(reconcile.range(
            of: "launchServerCommitFollowUp(generationID: generationID, lease: lease)"))
        let client = try #require(reconcile.range(of: "await self.startCommittedClient("))
        #expect(decision.lowerBound < retire.lowerBound)
        #expect(retire.lowerBound < lease.lowerBound)
        #expect(!reconcile.contains("migrationHook.nodeServerDidCommit"))
        #expect(!reconcile.contains("await refreshPairedDevices()"))
        // The peer client is installed only right after a check that consults the permit as
        // well as the node's own ownership.
        let gate = "guard servingCommittedServer(expectedGenerationID: generationID) != nil else"
        let gates = reconcile.ranges(of: gate)
        #expect(gates.count == 1)
        if gates.count == 1 {
            #expect(lease.upperBound < gates[0].lowerBound)
            #expect(gates[0].lowerBound < client.lowerBound)
        }
        // The follow-up refreshes the paired devices, then hands the app its lease only while the
        // generation is still serving (the check after the refresh), and marks the fold landed
        // in the turn the hook returns.
        let followUp = try Self.body(
            of: "    private func runServerCommitFollowUp(\n", in: source)
        let refresh = try #require(followUp.range(of: "await refreshPairedDevices()"))
        let followUpGate = try #require(followUp.range(of: gate))
        let hook = try #require(followUp.range(
            of: "await serverDependencies.migrationHook.nodeServerDidCommit(lease)"))
        let folded = try #require(followUp.range(
            of: "serverCommitFoldedGeneration = generationID"))
        #expect(refresh.upperBound < followUpGate.lowerBound)
        #expect(followUpGate.upperBound < hook.lowerBound)
        #expect(hook.upperBound < folded.lowerBound)
        let serving = try Self.body(
            of: "    func servingCommittedServer(expectedGenerationID: UInt64) "
                + "-> HydrangeaCommittedServer? {\n",
            in: source)
        #expect(serving.contains("currentCommittedServer(expectedGenerationID: expectedGenerationID)"))
        #expect(serving.contains("persistenceCoordinator.permitIsCurrent(committed.permit)"))
    }

    @Test("The permit check, the snapshot store and the event yield are one critical section under the lock every revocation takes, with no await, seam or task inside, so nothing can hold a publication between the check and the store")
    func publicationCriticalSectionCannotBeHeld() throws {
        let diagnosticsSource = try Self.nodeSource("HydrangeaNodeDiagnostics.swift")
        let choke = try Self.body(
            of: "    func publishCurrentServerDiagnosticsNow() -> HydrangeaServerPublicationOutcome {\n",
            in: diagnosticsSource)
        // The whole choke point is the section: nothing runs before it.
        let opening = "persistenceCoordinator.servingRevision.withCurrent { current in\n"
        let section = try #require(choke.range(of: opening))
        let preamble = choke[..<section.lowerBound]
        #expect(preamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let inside = String(choke[section.upperBound...])
        #expect(!choke.contains("await"))
        #expect(!choke.contains("serverRecoveryPolicy"))
        #expect(!choke.contains("Task"))
        #expect(!choke.contains("servingCommittedServer"))
        #expect(!choke.contains("permitIsCurrent"))
        let check = try #require(inside.range(of: "current.revocation(of: committed.permit)"))
        let store = try #require(inside.range(of: "diagnostics.replaceServerSnapshot(snapshot)"))
        let yield = try #require(inside.range(
            of: "eventsContinuation.yield(.serverDiagnosticsChanged(snapshot))"))
        let outcome = try #require(inside.range(of: "return outcome"))
        #expect(check.lowerBound < store.lowerBound)
        #expect(store.lowerBound < yield.lowerBound)
        #expect(yield.lowerBound < outcome.lowerBound)

        // It is the node's only server snapshot store and its only server event yield.
        var stores = 0
        var yields = 0
        for file in try Self.nodeSourceFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            stores += text.components(separatedBy: "diagnostics.replaceServerSnapshot(").count - 1
            yields += text.components(separatedBy: ".yield(.serverDiagnosticsChanged(").count - 1
        }
        #expect(stores == 1)
        #expect(yields == 1)

        // The section holds the very lock every revocation takes, and there is only that one.
        let coordinatorSource = try Self.nodeSource(
            "Persistence/HydrangeaPersistenceCoordinator.swift")
        let revision = try Self.body(
            of: "final class HydrangeaServingRevision: @unchecked Sendable {\n",
            in: coordinatorSource, closing: "\n}\n")
        #expect(revision.components(separatedBy: "NSLock()").count - 1 == 1)
        let revoke = try Self.body(
            of: "    func revoke(_ cause: HydrangeaServingRevocation) {\n", in: revision)
        let withCurrent = try Self.body(
            of: "    func withCurrent<Result>(_ body: (Current) throws -> Result) rethrows "
                + "-> Result {\n",
            in: revision)
        #expect(revoke.contains("lock.lock()"))
        #expect(withCurrent.contains("lock.lock()"))
        #expect(withCurrent.contains("try body(Current(revision: revision, latest: latest))"))
    }

    @Test("A revocation that lands after the final validation's checks and before the publication's critical section is caught inside it: no .running is ever stored or yielded, and the reconcile tears the generation down before any lease or client")
    func revocationBeforeCriticalSectionIsCaught() async {
        let revoker = PublicationRevoker()
        let harness = await HeldRecoveryHarness(beforeRunningPublication: { revoker.fire($0) })
        let node = harness.node
        revoker.arm(
            node.persistenceCoordinator, .gate(.meshDispatch, message: "revoked before the store"))
        let publications = ServerPublications(node)

        await bounded("start()") { await node.start() }

        // The seam ran for generation 1, after the validation found the generation current.
        #expect(revoker.revokedGenerations == [1])
        let reason = "persistence gate meshDispatch failed: revoked before the store"
        #expect(await recoveryEventually { publications.last?.offReason == reason })
        // The section stores and yields the same snapshot: none was ever .running.
        #expect(publications.states.contains(.starting))
        #expect(!publications.states.contains(.running))
        let stored = await node.diagnostics.serverSnapshot()
        #expect(stored.state == .off)
        #expect(stored.offReason == reason)
        // The reconcile retired the generation itself, before any lease or peer client.
        let retired = harness.runtime.snapshot()
        #expect(retired.hosts.count == 1)
        #expect(retired.hosts.first?.stopCalls == 1)
        #expect(retired.committedGenerationIDs.isEmpty)
        #expect(retired.clients.isEmpty)
        #expect(await node.committedServer == nil)
        let teardown = "notice: generation 1 torn down reason=persistenceFailure("
            + "source=meshDispatch message=revoked before the store) "
            + "caller=HydrangeaNode/HydrangeaServerLifecycle.swift:"
        #expect(harness.log.lines.filter { $0.hasPrefix(teardown) }.count == 1)
        await bounded("stop()") { await node.stop() }
        #expect(!publications.states.contains(.running))
    }

    @Test("A live failure while the producer shutdown is held still publishes .off before the shutdown completes")
    func failureDuringProducerShutdownPublishesOffFirst() async {
        let projects = HeldProjectInputs()
        let clock = NodeTestClockProbe()
        let harness = await HeldRecoveryHarness(durabilityDataSource: projects, timeoutClock: clock)
        let node = harness.node
        await harness.startAndCommit()

        // A producer pass parks in the data source, so the producer cannot stop until released.
        await holdProducerPass(clock, projects)

        await bounded("the live failure") {
            await node.persistenceCoordinator.liveMutationFailed(
                .meshDispatch, message: "failed during producer shutdown")
        }
        // .off is out while the shutdown is still held; the teardown, which follows the
        // shutdown, has not run.
        let reason = "persistence gate meshDispatch failed: failed during producer shutdown; "
            + "recovering"
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().offReason == reason
        })
        #expect(await node.diagnostics.serverSnapshot().state == .off)
        #expect(await projects.isHeld)
        #expect(harness.runtime.snapshot().hosts.first?.stopCalls == 0)

        // Released, the shutdown completes and the generation is torn down after it.
        await projects.release()
        #expect(await recoveryEventually {
            harness.runtime.snapshot().hosts.first?.stopCalls == 1
        })
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().lastTeardownReason
                == "persistenceFailure(source=meshDispatch message=failed during producer shutdown)"
        })
        await bounded("stop()") { await node.stop() }
    }

    @Test("The first .off of a live failure, and a republication while the producer shutdown is held, already name the failed source in recoveringSources")
    func firstOffNamesTheFailedSourceInRecoveringSources() async {
        let projects = HeldProjectInputs()
        let clock = NodeTestClockProbe()
        let harness = await HeldRecoveryHarness(durabilityDataSource: projects, timeoutClock: clock)
        let node = harness.node
        let publications = ServerPublications(node)
        await harness.startAndCommit()
        await holdProducerPass(clock, projects)

        await bounded("the live failure") {
            await node.persistenceCoordinator.liveMutationFailed(
                .meshDispatch, message: "failed during producer shutdown")
        }
        let reason = "persistence gate meshDispatch failed: failed during producer shutdown; "
            + "recovering"
        #expect(await recoveryEventually { publications.last?.offReason == reason })
        #expect(await projects.isHeld)

        // The recovery has not started, yet the very first .off names its source.
        let firstOff = publications.all.first { $0.state == .off }
        #expect(firstOff?.offReason == reason)
        #expect(firstOff?.recoveringSources == [.meshDispatch])
        #expect(harness.runtime.snapshot().hosts.first?.stopCalls == 0)

        // A republication during the held shutdown names it too, once.
        let before = publications.all.count
        await node.publishCurrentServerDiagnostics()
        #expect(await recoveryEventually { publications.all.count > before })
        let republished = publications.all.dropFirst(before)
        #expect(republished.allSatisfy {
            $0.state == .off && $0.recoveringSources == [.meshDispatch]
        })

        await projects.release()
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().recoveringSources == [.meshDispatch]
        })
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

    @Test("A second failure for the generation whose cleanup is in flight joins that cleanup: one teardown, and one recovery covering both sources")
    func secondFailureForSameGenerationJoinsCleanup() async {
        let projects = HeldProjectInputs()
        let clock = NodeTestClockProbe()
        let harness = await MultiSourceRecoveryHarness(
            durabilityDataSource: projects, timeoutClock: clock)
        defer { harness.remove() }
        let node = harness.node
        let coordinator = node.persistenceCoordinator
        let publications = ServerPublications(node)
        await harness.startAndCommit()

        // Failure A's cleanup of generation 1 parks in its producer shutdown.
        await holdProducerPass(clock, projects)
        await bounded("failure A") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "failure A")
        }
        #expect(await recoveryEventually {
            publications.last?.offReason
                == "persistence gate meshDispatch failed: failure A; recovering"
        })

        // Failure B, for the same generation, joins it: .off with its reason, and nothing more
        // runs beside the parked cleanup.
        await bounded("failure B") {
            await coordinator.pairedDevicesMutationFailed("failure B")
        }
        let joined = "notice: persistence gate pairedDevices failed: failure B; "
            + "joined the cleanup of generation 1"
        #expect(await recoveryEventually { harness.log.lines.contains(joined) })
        #expect(await recoveryEventually {
            publications.last?.offReason
                == "persistence gate pairedDevices failed: failure B; recovering"
        })
        #expect(harness.runtime.snapshot().hosts.first?.stopCalls == 0)
        #expect(await harness.sleeper.durations.isEmpty)

        // Released, the one cleanup tears generation 1 down once and starts one recovery for
        // both sources.
        await projects.release()
        await harness.sleeper.waitUntilSleeping(1)
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().recoveringSources
                == [.meshDispatch, .pairedDevices]
        })
        let recovering = await node.diagnostics.serverSnapshot()
        #expect(recovering.state == .off)
        #expect(recovering.offReason
            == "persistence gate pairedDevices failed: failure B; recovering")
        #expect(harness.runtime.snapshot().hosts.map(\.stopCalls) == [1])
        let lines = harness.log.lines
        #expect(lines.filter { $0.contains(" torn down reason=") }.count == 1)
        #expect(lines.contains { $0.hasPrefix(
            "notice: generation 1 torn down reason=persistenceFailure(source=meshDispatch "
                + "message=failure A) caller=HydrangeaNode/HydrangeaServerLifecycle.swift:")
        })
        #expect(lines.filter {
            $0.hasPrefix("notice: server recovery started ")
                || $0.hasPrefix("notice: server recovery restarted ")
        } == [
            "notice: server recovery started after persistence gate meshDispatch failed: "
                + "failure A; persistence gate pairedDevices failed: failure B; "
                + "first attempt in 5s",
        ])
        #expect(!lines.contains { $0.contains(" superseded after ") })

        // Both verify: that one recovery restarts the server.
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 2)
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        #expect(harness.runtime.snapshot().committedGenerationIDs == [1, 2])
        #expect(harness.log.lines.contains(
            "notice: server recovery attempt 1: re-verifying persistence gate "
                + "meshDispatch,pairedDevices"))
        #expect(harness.log.lines.contains { $0.hasPrefix("notice: generation ")
            && $0.hasSuffix(" committed; server recovery ended attempts=1") })
        await waitForProducerSleep(clock)
        await bounded("stop()") { await node.stop() }
    }

    @Test("A producer shutdown that resumes after a newer producer started stops neither that producer nor its announcement pump, and publishes no durability .off over it")
    func parkedProducerShutdownSparesNewerProducer() async throws {
        let projects = HeldProjectInputs()
        let clock = NodeTestClockProbe()
        let harness = await HeldRecoveryHarness(durabilityDataSource: projects, timeoutClock: clock)
        let node = harness.node
        let publications = ServerPublications(node)
        await harness.startAndCommit()
        await holdProducerPass(clock, projects)
        let first = try #require(await node.activeDurabilityProducerGenerationID)

        // The shutdown takes the first producer and its pump, closes production, and parks on
        // the held pass.
        let shutdown = Task { await node.stopDurabilityProducer() }
        #expect(await recoveryEventually {
            let taken = await node.durabilityProducerTask == nil
            let closed = await !node.durabilityRuntimeBox.producerIsRunning()
            return taken && closed
        })
        // A newer producer starts while it is parked.
        await bounded("the newer producer's start") {
            await node.startDurabilityProducerIfNeeded()
        }
        let second = try #require(await node.activeDurabilityProducerGenerationID)
        #expect(second != first)
        await waitForProducerSleep(clock)
        #expect(await recoveryEventually {
            publications.durability.contains {
                $0.state == .running && $0.producerGenerationID == second
            }
        })
        let newerRunning = try #require(publications.durability.lastIndex {
            $0.state == .running && $0.producerGenerationID == second
        })

        // Released, the parked shutdown finishes...
        await projects.release()
        await bounded("the parked shutdown") { await shutdown.value }

        // ...and the newer producer, its pump, production and the diagnostics are untouched.
        #expect(await node.activeDurabilityProducerGenerationID == second)
        #expect(await node.durabilityProducerTask != nil)
        #expect(await node.durabilityAnnouncementPumpTask != nil)
        #expect(await node.durabilityRuntimeBox.producerIsRunning())
        let durability = await node.diagnostics.durabilitySnapshot()
        #expect(durability.state == .running)
        #expect(durability.producerGenerationID == second)
        #expect(!publications.durability[newerRunning...].contains { $0.state == .off })
        // The newer pump still delivers what the runtime announces.
        let head = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: UUID(), stream: .history),
            manifestID: "manifest-after-parked-shutdown",
            ownerGeneration: 1,
            snapshotSeq: 1)
        let ingress = await node.durabilityAnnouncementIngress
        ingress.yield(.head, head: head)
        #expect(await recoveryEventually { publications.heads.contains(head) })
        await bounded("stop()") { await node.stop() }
    }

    // MARK: - Two sources

    @Test(
        "Two sources failing live, in either order, recover to running once both verify",
        arguments: [
            [HydrangeaPersistenceSourceID.pairedDevices, .meshDispatch],
            [HydrangeaPersistenceSourceID.meshDispatch, .pairedDevices],
        ])
    func twoSourcesRecoverInEitherOrder(order: [HydrangeaPersistenceSourceID]) async {
        let harness = await MultiSourceRecoveryHarness()
        defer { harness.remove() }
        let node = harness.node
        let coordinator = node.persistenceCoordinator
        await harness.startAndCommit()
        await harness.setVerifies(.meshDispatch, false)
        await harness.setVerifies(.pairedDevices, false)

        await bounded("the first live failure") {
            await coordinator.liveMutationFailed(order[0], message: "first failure")
        }
        await harness.sleeper.waitUntilSleeping(1)
        await bounded("the second live failure") {
            await coordinator.liveMutationFailed(order[1], message: "second failure")
        }
        await harness.sleeper.waitUntilSleeping(2)
        #expect(await recoveryEventually { await harness.sleeper.cancelled == 1 })
        #expect(await node.diagnostics.serverSnapshot().recoveringSources == order)

        // Attempt 1: neither verifies.
        await harness.sleeper.releaseNext()
        await harness.sleeper.waitUntilSleeping(3)
        // Attempt 2: only the first verifies, and nothing starts.
        await harness.setVerifies(order[0], true)
        await harness.sleeper.releaseNext()
        await harness.sleeper.waitUntilSleeping(4)
        #expect(await coordinator.status(for: order[0])?.state == .verified)
        #expect(await coordinator.status(for: order[1])?.state == .failed)
        #expect(await node.diagnostics.serverSnapshot().state == .off)
        #expect(harness.runtime.snapshot().committedGenerationIDs == [1])

        // Attempt 3: both verify, and a fresh generation runs.
        await harness.setVerifies(order[1], true)
        await harness.sleeper.releaseNext()
        await waitForClientCommits(harness.runtime, 2)
        let running = await node.diagnostics.serverSnapshot()
        #expect(running.state == .running)
        #expect(running.recoveringSources.isEmpty)
        #expect(await coordinator.status(for: .meshDispatch)?.state == .verified)
        #expect(await coordinator.status(for: .pairedDevices)?.state == .verified)
        #expect(harness.runtime.snapshot().committedGenerationIDs.count == 2)
        #expect(await harness.sleeper.durations
            == [5, 5, 10, 20].map { Duration.seconds($0) })
        let lines = harness.log.lines
        #expect(lines.contains(
            "notice: server recovery restarted after persistence gate \(order[1]) failed: "
                + "second failure; first attempt in 5s"))
        #expect(lines.contains { $0.hasPrefix("notice: generation ")
            && $0.hasSuffix(" committed; server recovery ended attempts=3") })
        await bounded("stop()") { await node.stop() }
    }

    // MARK: - stop() drains the recovery

    @Test("stop() during an in-flight re-verification returns only after that preparation finished, and nothing writes afterwards")
    func stopDrainsInFlightReverification() async {
        let harness = await HeldRecoveryHarness()
        let node = harness.node
        await harness.startAndCommit()
        await bounded("the live failure") {
            await node.persistenceCoordinator.liveMutationFailed(
                .meshDispatch, message: "failed before relocation")
        }
        await harness.sleeper.waitUntilSleeping(1)
        await harness.preparation.holdNext()
        await harness.sleeper.releaseNext()
        await harness.preparation.waitUntilHeld(1)

        let events = harness.preparation.events
        let stopped = Task {
            await node.stop()
            events.record("stop", "returned")
        }
        // stop() has torn down and is now draining: it must still be waiting.
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().offReason == "torn down reason=stop"
        })
        #expect(!events.lines.contains("stop: returned"))

        await harness.preparation.release(true)
        await bounded("stop()") { await stopped.value }

        // The parked preparation wrote before stop() returned, and nothing started after it.
        #expect(events.lines == [
            "preparation: wrote call=1",
            "preparation: wrote call=2",
            "stop: returned",
        ])
        #expect(await harness.preparation.calls == 2)
        #expect(await harness.sleeper.durations == [.seconds(5)])
        #expect(!harness.log.lines.contains { $0.contains("verified; restarting the server") })
        #expect(harness.runtime.snapshot().committedGenerationIDs.count == 1)
    }

    @Test("stop() during a two-source re-verification returns only after the in-flight transaction finished, and no further source is prepared")
    func stopDuringMultiSourceReverification() async {
        let harness = await MultiSourceRecoveryHarness()
        defer { harness.remove() }
        let node = harness.node
        let coordinator = node.persistenceCoordinator
        await harness.startAndCommit()
        await bounded("the first live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "first failure")
        }
        await harness.sleeper.waitUntilSleeping(1)
        await bounded("the second live failure") {
            await coordinator.liveMutationFailed(.pairedDevices, message: "second failure")
        }
        await harness.sleeper.waitUntilSleeping(2)
        #expect(await recoveryEventually { await harness.sleeper.cancelled == 1 })
        #expect(await node.diagnostics.serverSnapshot().recoveringSources
            == [.meshDispatch, .pairedDevices])

        // meshDispatch re-verifies first; its transaction parks in the serving enable, after its
        // writes and before the gate is published.
        let pairedReads = await harness.legacyPort.readCount(.pairedDevices)
        await harness.serving.holdNextEnable()
        await harness.sleeper.releaseNext()
        await harness.serving.waitUntilEnableHeld()

        let events = harness.preparation.events
        let stopped = Task {
            await node.stop()
            events.record("stop", "returned")
        }
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().offReason == "torn down reason=stop"
        })
        #expect(!events.lines.contains("stop: returned"))
        await harness.serving.releaseEnable()
        await bounded("stop()") { await stopped.value }

        // The whole transaction finished before stop() returned...
        #expect(events.lines == [
            "preparation: wrote call=1",
            "serving: enabled",
            "preparation: wrote call=2",
            "serving: enabled",
            "stop: returned",
        ])
        #expect(await coordinator.status(for: .meshDispatch)?.state == .verified)
        // ...and the loop, which stop() awaited, prepared no further source.
        #expect(await harness.legacyPort.readCount(.pairedDevices) == pairedReads)
        #expect(await coordinator.status(for: .pairedDevices)?.state == .failed)
        #expect(!harness.log.lines.contains { $0.contains("verified; restarting the server") })
        #expect(harness.runtime.snapshot().committedGenerationIDs == [1])
    }

    @Test("stop() while the recovery's reconcile prepares a gate drains that preparation, and the reconcile prepares no further source")
    func recoveryReconcileStopsPreparingAtStop() async {
        let harness = await MultiSourceRecoveryHarness()
        defer { harness.remove() }
        let node = harness.node
        let coordinator = node.persistenceCoordinator
        await harness.startAndCommit()
        await bounded("the live failure") {
            await coordinator.pairedDevicesMutationFailed(Self.liveFailure)
        }
        await harness.sleeper.waitUntilSleeping(1)
        // Two more gates for the recovery's reconcile to prepare once pairedDevices verifies, in
        // its sorted order: meshDispatch, then sessionAttribution.
        await coordinator.transition(.meshDispatch, to: .blocked)
        await coordinator.transition(.sessionAttribution, to: .blocked)
        let attributionReads = await harness.legacyPort.readCount(.sessionAttribution)
        let loop = await node.serverRecovery?.task

        await harness.preparation.holdNext()
        await harness.sleeper.releaseNext()
        await harness.preparation.waitUntilHeld(1)
        #expect(harness.log.lines.contains(
            "notice: server recovery attempt 1: persistence gate pairedDevices verified; "
                + "restarting the server"))

        let events = harness.preparation.events
        let stopped = Task {
            await node.stop()
            events.record("stop", "returned")
        }
        #expect(await recoveryEventually {
            await node.diagnostics.serverSnapshot().offReason == "torn down reason=stop"
        })
        #expect(!events.lines.contains("stop: returned"))
        await harness.preparation.release(true)
        await bounded("stop()") { await stopped.value }
        // stop() does not await a loop inside its reconcile; this test does, to see where the
        // cancelled reconcile stopped.
        await bounded("the cancelled recovery loop") { await loop?.value }

        #expect(events.lines == [
            "preparation: wrote call=1",
            "serving: enabled",
            "preparation: wrote call=2",
            "serving: enabled",
            "stop: returned",
        ])
        #expect(await coordinator.status(for: .meshDispatch)?.state == .verified)
        #expect(await harness.legacyPort.readCount(.sessionAttribution) == attributionReads)
        #expect(await coordinator.status(for: .sessionAttribution)?.state == .blocked)
        let afterStop = await node.diagnostics.serverSnapshot()
        #expect(afterStop.state == .off)
        #expect(afterStop.desiredRunning == false)
        #expect(harness.runtime.snapshot().committedGenerationIDs == [1])
    }

    // MARK: - Every live failure is logged

    @Test("A separate live failure during a re-verification logs its own error; the re-verification's own failure stays in the throttled summary")
    func liveFailureDuringReverifyIsLogged() async {
        let harness = await HeldRecoveryHarness()
        let node = harness.node
        let coordinator = node.persistenceCoordinator
        await harness.startAndCommit()
        await bounded("the first live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "first failure")
        }
        await harness.sleeper.waitUntilSleeping(1)
        await harness.preparation.holdNext()
        await harness.sleeper.releaseNext()
        await harness.preparation.waitUntilHeld(1)

        await bounded("the separate live failure") {
            await coordinator.liveMutationFailed(.meshDispatch, message: "separate failure")
        }
        #expect(harness.log.lines.contains(
            "error: persistence gate meshDispatch failed: separate failure"))
        // The node has handled it, so the parked attempt is no longer current when it resumes.
        #expect(await recoveryEventually {
            harness.log.lines.contains(
                "notice: server recovery restarted after persistence gate meshDispatch failed: "
                    + "separate failure; first attempt in 5s")
        })

        // The replacement's re-verification fails: summarised by the loop, not logged as a gate.
        await harness.preparation.setResult(false)
        await harness.preparation.release(false)
        await harness.sleeper.waitUntilSleeping(2)
        await harness.sleeper.releaseNext()
        await harness.sleeper.waitUntilSleeping(3)

        #expect(harness.log.lines.filter { $0.hasPrefix("error: persistence gate ") } == [
            "error: persistence gate meshDispatch failed: first failure",
            "error: persistence gate meshDispatch failed: separate failure",
        ])
        #expect(harness.failureLines == [
            "error: server recovery attempt 1 failed: persistence gate still does not verify: "
                + "meshDispatch(startup persistence preparation did not verify); "
                + "next attempt in 10s failures=1",
        ])
        await bounded("stop()") { await node.stop() }
    }

    // MARK: - The reconcile refusal is reported

    @Test("A reconcile refused by an unverified gate publishes .off with a reason and logs it")
    func refusedReconcilePublishesReason() async {
        let suite = "HydrangeaNodeServerRecoveryTests.\(UUID().uuidString)"
        let runtime = HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: UserDefaults(suiteName: suite)!, domainName: suite),
            legacyPortFactory: { _ in NodeTestPersistenceLegacyPort() },
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: { false }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: {}, disable: {}, isEnabled: { false }))
        let harness = NodeTestRuntime(persistenceRuntime: runtime)
        let node = harness.makeNode(enabled: [.lan])
        let log = RecoveryLogRecorder()
        await node.setServerRecoveryPolicy(Self.policy(log: log))

        await bounded("start()") { await node.start() }

        let snapshot = await node.diagnostics.serverSnapshot()
        let reason = "persistence gates not verified: "
            + "meshDispatch(failed: startup persistence preparation did not verify)"
        #expect(snapshot.state == .off)
        #expect(snapshot.offReason == reason)
        #expect(snapshot.lastError?.message == "Persistence gates not verified: "
            + "meshDispatch(failed: startup persistence preparation did not verify)")
        #expect(harness.snapshot().hosts.isEmpty)
        // `start()` also logs its `nodeStart laps:` timing line through the same sink; its
        // millisecond figures vary by run, so it is excluded from the exact comparison.
        #expect(log.lines.filter { !$0.contains(HydrangeaNodeStartLaps.linePrefix) } == [
            "error: persistence gate meshDispatch failed: "
                + "startup persistence preparation did not verify",
            "notice: server not started: \(reason)",
        ])
        await bounded("stop()") { await node.stop() }
    }

    // MARK: - Attributable teardown

    @Test("Every teardown logs its generation, reason and caller")
    func everyTeardownLogsReasonAndCaller() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture()
        defer { fixture.remove() }
        let runtime = NodeTestRuntime(persistenceRuntime: fixture.runtime)
        let node = runtime.makeNode(enabled: [.lan])
        let log = RecoveryLogRecorder()
        await node.setServerRecoveryPolicy(Self.policy(log: log))

        await bounded("start()") { await node.start() }
        await bounded("the first transports restart") {
            await node.restartTransports(NodeTestRuntime.selection([.tailnet]))
        }
        await bounded("the second transports restart") {
            await node.restartTransports(
                NodeTestRuntime.selection([.lan]), cause: "relay enforcement")
        }
        #expect(await bounded("resetIdentityAndPairings()") {
            (try? await node.resetIdentityAndPairings()) != nil
        } == true)
        await bounded("stop()") { await node.stop() }

        let teardowns = log.lines.filter { $0.contains(" torn down reason=") }
        let caller = "caller=HydrangeaNode/HydrangeaNode.swift:"
        #expect(teardowns.count == 4)
        let expected = [
            "notice: generation 1 torn down reason=restartTransports([lan] -> [tailnet]) ",
            "notice: generation 2 torn down reason=restartTransports(relay enforcement) ",
            "notice: generation 3 torn down reason=identityReset ",
            "notice: generation 4 torn down reason=stop ",
        ]
        for (line, prefix) in zip(teardowns, expected) {
            #expect(line.hasPrefix(prefix + caller), "\(line)")
        }
        let stopped = await node.diagnostics.serverSnapshot()
        #expect(stopped.state == .off)
        #expect(stopped.lastTeardownReason == "stop")
        #expect(stopped.offReason == "torn down reason=stop")
    }

    // MARK: - The run watchdog

    @Test("The watchdog reconciles a wanted server that has been absent for 30 s, at most once per 30 s")
    func watchdogReconcilesAfterThirtySeconds() async {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        let log = RecoveryLogRecorder()
        let clock = ManualRecoveryClock()
        let watchdog = RecoverySleeper()
        await node.setServerRecoveryPolicy(Self.policy(log: log, clock: clock, watchdog: watchdog))
        await bounded("start()") { await node.start() }
        await waitForClientCommits(runtime, 1)

        // A stop-without-start: the generation goes while the node should still run.
        await bounded("the teardown") {
            await node.tearDownCommittedServer(reason: .stop, publishOff: true)
        }
        #expect(await node.diagnostics.serverSnapshot().state == .off)

        await watchdog.waitUntilSleeping(1)
        await watchdog.releaseNext()  // first sight of the gap
        await watchdog.waitUntilSleeping(2)
        clock.advance(by: .seconds(29))
        await watchdog.releaseNext()  // 29 s: not yet
        await watchdog.waitUntilSleeping(3)
        #expect(runtime.snapshot().committedGenerationIDs == [1])
        #expect(!log.lines.contains { $0.contains("server watchdog") })

        clock.advance(by: .seconds(2))
        await watchdog.releaseNext()  // 31 s: fire
        await waitForClientCommits(runtime, 2)
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        #expect(runtime.snapshot().committedGenerationIDs == [1, 2])
        #expect(log.lines.filter { $0.hasPrefix("error: server watchdog") } == [
            "error: server watchdog: desired running with no server for at least 31s "
                + "state=off offReason=torn down reason=stop; reconciling",
        ])

        // Gone again a second later: the watchdog waits a whole grace before it can fire again.
        await watchdog.waitUntilSleeping(4)
        await bounded("the second teardown") {
            await node.tearDownCommittedServer(reason: .stop, publishOff: true)
        }
        clock.advance(by: .seconds(1))
        await watchdog.releaseNext()
        await watchdog.waitUntilSleeping(5)
        clock.advance(by: .seconds(10))
        await watchdog.releaseNext()
        await watchdog.waitUntilSleeping(6)
        #expect(log.lines.filter { $0.hasPrefix("error: server watchdog") }.count == 1)
        #expect(runtime.snapshot().committedGenerationIDs == [1, 2])

        await bounded("stop()") { await node.stop() }
        #expect(await recoveryEventually { await watchdog.cancelled == 1 })
    }

    // MARK: - Host and peer-client stop notices

    @Test("SyncHost.stop logs one notice with its port and connection count")
    func syncHostStopLogsOnce() async throws {
        let log = RecoveryLogRecorder()
        let host = SyncHost(
            identity: DeviceIdentity(),
            bridge: HydrangeaHostDelegateBridge(delegate: NodeTestHostDelegate()))
        await host.setListenerSupervisionPolicy(SyncListenerSupervisionPolicy(
            log: { level, message in log.record(level == .notice ? "notice" : "error", message) }))
        #expect(await bounded("the host start") {
            (try? await host.start(listener: NodeTestListener(
                generation: 1, transport: .lan, mode: .succeeds))) != nil
        } == true)

        await bounded("the first host stop") { await host.stop() }
        await bounded("the second host stop") { await host.stop() }

        #expect(log.lines == ["notice: host stopping port=none connections=0 reason=owner stop"])
    }

    @Test("PeerClient.stop logs one notice with its peer and connection counts")
    func peerClientStopLogsOnce() async {
        let log = RecoveryLogRecorder()
        let identity = DeviceIdentity()
        let client = PeerClient(
            identity: identity,
            store: InMemoryPairedDeviceStore(),
            dialer: RecoveryUnreachableDialer(),
            config: .init(deviceID: identity.hostID, deviceLabel: "Local"))
        await client.setLifecycleLog { log.record("notice", $0) }
        await bounded("the peer client start") { _ = await client.start() }

        await bounded("the first peer client stop") { await client.stop() }
        await bounded("the second peer client stop") { await client.stop() }

        #expect(log.lines == ["notice: peer client stopping peers=0 loops=0 connections=0"])
    }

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

    /// The source of a HydrangeaNode file, by its path under `Sources/HydrangeaNode`.
    fileprivate static func nodeSource(_ relativePath: String) throws -> String {
        try String(
            contentsOf: nodeSourceRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// Every Swift file of the HydrangeaNode target.
    fileprivate static func nodeSourceFiles() throws -> [URL] {
        let enumerator = FileManager.default.enumerator(
            at: nodeSourceRoot, includingPropertiesForKeys: nil)
        let files = (enumerator?.allObjects ?? [])
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        try #require(!files.isEmpty)
        return files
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

/// A node on the full persistence runtime whose dispatch gate the test holds, and whose legacy
/// port counts reads per source: each preparation of a document source reads it. Not started.
/// With `timeoutClock`, only the durability producer's 10 s sleeps go to it.
private struct MultiSourceRecoveryHarness {
    let preparation = HeldPreparation()
    let serving: HeldServing
    let legacyPort = CountingLegacyPort()
    let root: URL
    let runtime: NodeTestRuntime
    let node: HydrangeaNode
    let log = RecoveryLogRecorder()
    let clock = ManualRecoveryClock()
    let sleeper = RecoverySleeper()

    init(
        durabilityDataSource: any HydrangeaDurabilityDataSource =
            NodeTestEmptyDurabilityDataSource(),
        timeoutClock: NodeTestClockProbe? = nil
    ) async {
        let preparation = self.preparation
        let serving = HeldServing(events: preparation.events)
        let legacyPort = self.legacyPort
        self.serving = serving
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-recovery-\(UUID().uuidString)", isDirectory: true)
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: root.appendingPathComponent("carbon", isDirectory: true))
        let suite = "HydrangeaNodeServerRecoveryTests.\(UUID().uuidString)"
        let persistence = HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: UserDefaults(suiteName: suite)!, domainName: suite),
            legacyPortFactory: { _ in legacyPort },
            legacySecretStore: NodeTestVerifiedSecretStore(values: [
                HostIdentityStore.account: DeviceIdentity().exportRaw(),
            ]),
            nodeSecretStore: NodeTestVerifiedSecretStore(),
            persistencePaths: paths,
            legacyPairedDevicesURL: root.appendingPathComponent("paired-devices.json"),
            importMarkers: HydrangeaImportMarkerStore(url: paths.importMarkers),
            dispatchPreparation: HydrangeaPersistencePreparation(
                prepare: { await preparation.prepare() }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: { await serving.enable() },
                disable: { await serving.disable() },
                isEnabled: { await serving.enabled }))
        runtime = NodeTestRuntime(
            durabilityDataSource: durabilityDataSource,
            persistenceRuntime: persistence,
            timeoutClock: timeoutClock,
            probedSleepDurations: timeoutClock == nil ? nil : [.seconds(10)])
        RecoveryHeldGates.shared.register(runtime.gate)
        if let timeoutClock { RecoveryHeldGates.shared.register(timeoutClock) }
        node = runtime.makeNode(enabled: [.lan])
        await node.setServerRecoveryPolicy(HydrangeaNodeServerRecoveryTests.policy(
            log: log, clock: clock, sleeper: sleeper))
    }

    func startAndCommit(sourceLocation: SourceLocation = #_sourceLocation) async {
        let node = node
        await bounded("start()", sourceLocation: sourceLocation) { await node.start() }
        await waitForClientCommits(runtime, 1, sourceLocation: sourceLocation)
    }

    /// Whether the next preparation of `source` verifies: the dispatch gate's held answer, or a
    /// readable paired-device rollback copy.
    func setVerifies(_ source: HydrangeaPersistenceSourceID, _ verifies: Bool) async {
        switch source {
        case .meshDispatch:
            await preparation.setResult(verifies)
        case .pairedDevices:
            await legacyPort.replaceExternally(
                verifies ? nil : HydrangeaNodeServerRecoveryTests.unreadable, for: .pairedDevices)
        default:
            Issue.record("no verification control for \(source)")
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// The legacy side of every document source, counting reads per source.
actor CountingLegacyPort: HydrangeaLegacyPersistencePort {
    private var documents: [HydrangeaPersistenceSourceID: Data] = [:]
    private var reads: [HydrangeaPersistenceSourceID: Int] = [:]

    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        reads[source, default: 0] += 1
        return documents[source]
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        documents[source] = document
    }

    func replaceExternally(_ document: Data?, for source: HydrangeaPersistenceSourceID) {
        documents[source] = document
    }

    func readCount(_ source: HydrangeaPersistenceSourceID) -> Int {
        reads[source, default: 0]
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

/// The final validation's seam, armed once. It revokes the coordinator's serving revision after
/// the validation's checks and before the publication's critical section, as a failure the
/// coordinator records on another thread at that instant does.
final class PublicationRevoker: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: (HydrangeaPersistenceCoordinator, HydrangeaServingRevocation)?
    private var revoked: [UInt64] = []

    func arm(
        _ coordinator: HydrangeaPersistenceCoordinator, _ revocation: HydrangeaServingRevocation
    ) {
        lock.lock(); defer { lock.unlock() }
        armed = (coordinator, revocation)
    }

    func fire(_ generationID: UInt64) {
        guard let (coordinator, revocation) = take(generationID) else { return }
        coordinator.servingRevision.revoke(revocation)
    }

    private func take(
        _ generationID: UInt64
    ) -> (HydrangeaPersistenceCoordinator, HydrangeaServingRevocation)? {
        lock.lock(); defer { lock.unlock() }
        let shot = armed
        armed = nil
        if shot != nil { revoked.append(generationID) }
        return shot
    }

    var revokedGenerations: [UInt64] {
        lock.lock(); defer { lock.unlock() }
        return revoked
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

private struct RecoveryUnreachableDialer: PeerDialer {
    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        _ = endpoint
        throw PeerDialError.unreachable("unused")
    }
}
