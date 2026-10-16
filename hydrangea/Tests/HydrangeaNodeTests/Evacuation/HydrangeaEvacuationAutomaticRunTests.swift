import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// The node's automatic evacuation (docs/AGENT_EVACUATION.md R4, R8, R10): a trigger that fires
/// starts a real run, the departure notice rides presence, the sleep bridge holds and releases a
/// simulated lease, and an OS deadline stops new moves.
@Suite struct HydrangeaEvacuationAutomaticRunTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private static let card = RunnerPresence(
        hostName: "Laptop", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
        activeSessionCount: 0, maxConcurrent: nil, backends: [], projects: [],
        canCreateProjects: true, updatedAt: Date(timeIntervalSince1970: 0))

    /// Every move the node asks of the transfer engine. The first one can be held open.
    private actor Moves {
        private(set) var sessions: [SessionID] = []
        private let holdFirst: Bool
        private var waiter: CheckedContinuation<Void, Never>?

        init(holdFirst: Bool = false) { self.holdFirst = holdFirst }

        func move(_ request: TransferRequest) async throws -> TransferResult {
            sessions.append(request.sessionID)
            if holdFirst && sessions.count == 1 { await withCheckedContinuation { waiter = $0 } }
            return .committed(TransferCompletion(
                transferID: "t-\(request.sessionID.rawValue)", sessionID: request.sessionID,
                destinationDeviceID: request.destinationDeviceID,
                tombstonedAt: Date(timeIntervalSince1970: 0)))
        }

        func releaseFirst() {
            waiter?.resume()
            waiter = nil
        }
    }

    private struct Harness {
        let node: HydrangeaNode
        let delegate: ScriptedEvacuationDelegate
        let clock: HydrangeaDrillVirtualClock
        let port: NodeTestCastMigrationPort
        let moves: Moves
        /// What the sleep bridge takes; the node's delegate hands it out.
        let lease: HydrangeaSimulatedPowerAssertion

        /// Feeds `condition` through the node with the fake transfer and one refuge bound, and
        /// returns once any run it started has ended.
        func feed(_ condition: HydrangeaHostCondition) async {
            await bound { await node.hostConditionDidChange(condition) }
            await settle()
        }

        func bound(_ body: () async -> Void) async {
            let moves = moves
            await HydrangeaNode.$evacuationTransferOperation.withValue({ _, request in
                try await moves.move(request)
            }) {
                await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in
                    [HydrangeaEvacuationSweepTests.refuge("refuge-a")]
                }) { await body() }
            }
        }

        func settle() async {
            var spins = 0
            while await node.automaticRunInFlight, spins < 100_000 {
                await Task.yield()
                spins += 1
            }
        }
    }

    private func harness(
        policy: HydrangeaEvacuationPolicy = HydrangeaEvacuationPolicy(auto: true),
        sessions: [HydrangeaEvacuationCandidate] = [
            HydrangeaEvacuationSweepTests.session("idle-1"),
            HydrangeaEvacuationSweepTests.session("idle-2"),
        ],
        holdFirst: Bool = false, armed: Bool = true
    ) async -> Harness {
        let clock = HydrangeaDrillVirtualClock(start: Self.start)
        let delegate = ScriptedEvacuationDelegate(sessions, now: { clock.now() })
        let lease = HydrangeaSimulatedPowerAssertion()
        delegate.sleepAssertionPort = lease
        let port = NodeTestCastMigrationPort()
        var delegates = HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: FakeDispatchDelegate(card: Self.card))
        delegates.evacuation = delegate
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
        dependencies.clock = clock.nodeClock
        dependencies.ownerDeviceIDProvider = HydrangeaOwnerDeviceIDProvider()
        dependencies.ownerDeviceIDProvider.install("self-device")
        dependencies.clientDependencies.castMigrationPort = port
        let node = HydrangeaNode(
            uncheckedForTesting: HydrangeaNode.Configuration(
                hostName: "Laptop", selfKind: .mac,
                transports: TransportSelection(enabled: [], directPathEnabled: false),
                inboundPairingPolicy: .requireApproval,
                durabilityStoreRoot: FileManager.default.temporaryDirectory
                    .appendingPathComponent("trigger-\(UUID().uuidString)", isDirectory: true),
                profile: .headless, evacuation: policy),
            delegates: delegates, serverDependencies: dependencies)
        if armed { await node.startEvacuationTriggers(watchLockHandover: false) }
        return Harness(
            node: node, delegate: delegate, clock: clock, port: port,
            moves: Moves(holdFirst: holdFirst), lease: lease)
    }

    private static func battery(
        _ percent: Double, lid: HydrangeaLidState = .open, thermal: HydrangeaThermalState = .nominal
    ) -> HydrangeaHostCondition {
        HydrangeaHostCondition(power: .battery, batteryPercent: percent, lid: lid, thermal: thermal)
    }

    // MARK: Triggers start runs

    @Test func aLowBatteryStartsASoonRunThatMovesEverySession() async throws {
        let h = await harness()
        await h.feed(Self.battery(15))
        let run = try #require(h.delegate.finished.first)
        #expect(h.delegate.finished.count == 1)
        #expect(run.request.urgency == .soon)
        #expect(run.request.reason == HydrangeaEvacuationReason(rawValue: "lowBattery"))
        #expect(run.movedCount == 2)
        #expect(await h.moves.sessions.count == 2)
        let decision = try #require(await h.node.evacuationTriggerDecision)
        #expect(decision.fired == [.batteryLow])
        #expect(h.clock.pendingSleepers == 0)
    }

    @Test func aCriticalBatteryRunsAtImminentUrgency() async throws {
        let h = await harness()
        await h.feed(Self.battery(8))
        #expect(h.delegate.finished.first?.request.urgency == .imminent)
    }

    @Test func autoOffEvaluatesAndExplainsButStartsNothing() async throws {
        let h = await harness(policy: HydrangeaEvacuationPolicy())
        await h.feed(Self.battery(5))
        #expect(h.delegate.finished.isEmpty)
        #expect(await h.node.evacuationDeparture == nil)
        let decision = try #require(await h.node.evacuationTriggerDecision)
        #expect(decision.fired.isEmpty)
        #expect(decision.explanation.contains("auto is off"))
        // The default policy really is off.
        #expect(await h.node.evacuationPolicy.auto == false)
    }

    @Test func turningAutoOnWhileTheBatteryIsAlreadyLowEvacuatesAtOnce() async throws {
        let h = await harness(policy: HydrangeaEvacuationPolicy())
        await h.feed(Self.battery(12))
        #expect(h.delegate.finished.isEmpty)
        await h.bound { await h.node.setEvacuationPolicy(HydrangeaEvacuationPolicy(auto: true)) }
        await h.settle()
        #expect(h.delegate.finished.count == 1)
    }

    @Test func aDisarmedTableStartsNothing() async throws {
        let h = await harness(armed: false)
        await h.feed(Self.battery(5))
        #expect(h.delegate.finished.isEmpty)
        #expect(await h.node.evacuationTriggerDecision == nil)
    }

    @Test func aHostWithNothingToMoveStartsNoRun() async throws {
        let h = await harness(sessions: [])
        await h.feed(Self.battery(5))
        #expect(h.delegate.finished.isEmpty)
        #expect(await h.node.evacuationDeparture == nil)
        #expect(Set(await h.node.evacuationTriggerDecision?.fired ?? []) == [.batteryLow, .batteryCritical])
    }

    @Test func aLaterMoreUrgentTriggerRunsAfterTheRunInFlight() async throws {
        let h = await harness(holdFirst: true)
        await h.bound {
            await h.node.hostConditionDidChange(Self.battery(15))
            while await h.moves.sessions.isEmpty { await Task.yield() }
            // Critical fires while the soon run is still moving its first session.
            await h.node.hostConditionDidChange(Self.battery(8))
            await h.moves.releaseFirst()
        }
        await h.settle()
        #expect(h.delegate.finished.map(\.request.urgency) == [.soon, .imminent])
    }

    // MARK: The departure notice

    @Test func theDepartureNoticeIsPublishedAtOnceAndHeldWhileTheTriggerStands() async throws {
        let h = await harness(sessions: [
            HydrangeaEvacuationSweepTests.session("idle-1"),
            HydrangeaEvacuationSweepTests.session("nested-1", .nested),
        ])
        await h.feed(Self.battery(15))
        let run = try #require(h.delegate.finished.first)

        let published = await h.port.published()
        let notice = try #require(published.compactMap(\.departing).first)
        #expect(notice.reason == .lowBattery)
        #expect(notice.evacuationID == run.id)
        // What the run will not move is named, so peers can plan for it (R13).
        #expect(notice.strandedSessionIDs == [SessionID(rawValue: "nested-1")])
        // The trigger stands, so the notice stays after the run.
        #expect(await h.node.evacuationDeparture == notice)
        #expect(published.last?.departing == notice)

        // AC returns: the table re-arms and the notice goes, immediately.
        await h.feed(HydrangeaHostCondition(power: .ac, batteryPercent: 15, lid: .open))
        #expect(await h.node.evacuationDeparture == nil)
        #expect(await h.port.published().last?.departing == nil)
    }

    @Test func anExplicitRunPublishesItsNoticeAndClearsItWhenItEnds() async throws {
        let h = await harness()
        var request = HydrangeaEvacuationRequest()
        request.reason = .userRequested
        let moves = h.moves
        let run = try await HydrangeaNode.$evacuationTransferOperation.withValue({ _, r in
            try await moves.move(r)
        }) {
            try await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in
                [HydrangeaEvacuationSweepTests.refuge("refuge-a")]
            }) { try await h.node.evacuate(request) }
        }
        let published = await h.port.published()
        #expect(published.compactMap(\.departing).first?.reason == .userRequested)
        #expect(published.compactMap(\.departing).first?.evacuationID == run.id)
        #expect(published.last?.departing == nil)
        #expect(await h.node.evacuationDeparture == nil)
    }

    @Test func theNoticeIsAdvisoryOnTheCardAndOnlyOnTheHostsOwn() async throws {
        let h = await harness()
        await h.feed(Self.battery(15))
        let card = await h.node.applyingDepartureNotice(to: Self.card)
        #expect(card.departing != nil)
        #expect(card.hostName == Self.card.hostName)
        // A host that is not leaving leaves a card alone.
        let quiet = await harness(policy: HydrangeaEvacuationPolicy())
        #expect(await quiet.node.applyingDepartureNotice(to: Self.card) == Self.card)
    }

    // MARK: Runner termination

    @Test func sigtermEvacuatesWithinTheGracePeriod() async throws {
        let h = await harness()
        var run: HydrangeaEvacuationRun?
        await h.bound { run = await h.node.evacuateForTermination(graceSeconds: 30) }
        let finished = try #require(run)
        #expect(finished.request.urgency == .imminent)
        #expect(finished.request.reason == HydrangeaEvacuationReason(rawValue: "terminate"))
        #expect(finished.movedCount == 2)
        let notice = try #require(await h.node.evacuationDeparture)
        #expect(notice.reason == .terminate)
        #expect(notice.deadline == Self.start.addingTimeInterval(30))
        // The OS-deadline timer ended with the run.
        #expect(h.clock.pendingSleepers == 0)
    }

    @Test func sigtermWithAutoOffRunsNothingAndReturnsNil() async throws {
        let h = await harness(policy: HydrangeaEvacuationPolicy())
        var run: HydrangeaEvacuationRun?
        await h.bound { run = await h.node.evacuateForTermination(graceSeconds: 30) }
        #expect(run == nil)
        #expect(h.delegate.finished.isEmpty)
    }

    @Test func noMoveStartsInTheLastSecondsBeforeAnOSDeadline() async throws {
        let h = await harness(holdFirst: true)
        let shutdown = HydrangeaHostCondition(
            power: .ac, batteryPercent: 100, lid: .open,
            pendingTransition: .init(kind: .shutdown, deadline: Self.start.addingTimeInterval(20)))
        await h.bound {
            await h.node.hostConditionDidChange(shutdown)
            while await h.moves.sessions.isEmpty { await Task.yield() }
            // The cutoff is 20 s minus the 3 s commit reserve: 16 s is early, 17 s is the line.
            while h.clock.pendingSleepers == 0 { await Task.yield() }
            h.clock.advance(by: .seconds(16))
            #expect(await h.node.evacuation.cancelRequested == false)
            h.clock.advance(by: .seconds(1))
            while !(await h.node.evacuation.cancelRequested) { await Task.yield() }
            // The move in flight commits; the one queued behind it never starts.
            await h.moves.releaseFirst()
        }
        await h.settle()
        let run = try #require(h.delegate.finished.first)
        #expect(run.request.urgency == .imminent)
        #expect(run.movedCount == 1)
        #expect(run.cancelled)
        #expect(await h.moves.sessions.count == 1)
    }

    // MARK: The sleep bridge in a run

    @Test func aLidClosedOnBatteryRunsUnderASimulatedBridgeThatIsReleasedAtTheEnd() async throws {
        let h = await harness()
        await h.feed(Self.battery(60, lid: .closed))
        let run = try #require(h.delegate.finished.first)
        #expect(run.request.reason == HydrangeaEvacuationReason(rawValue: "sleep"))
        let report = try #require(await h.node.lastSleepBridgeReport)
        #expect(report.outcome == .completed)
        #expect(report.simulated)
        #expect(report.evacuationID == run.id)
        // The assertion was taken for the run and released when it ended: nothing is left held.
        #expect(h.lease.takeCount == 1)
        #expect(h.lease.releaseCount == 1)
        #expect(!h.lease.isHeld)
        #expect(h.clock.pendingSleepers == 0)
    }

    @Test func aRunThatDoesNotNeedTheBridgeTakesNoAssertion() async throws {
        let h = await harness()
        await h.feed(Self.battery(8))
        #expect(h.lease.takeCount == 0)
        #expect(await h.node.lastSleepBridgeReport == nil)
    }

    @Test func aThermalRiseAbortsTheBridgeAndStopsNewMoves() async throws {
        let h = await harness(holdFirst: true)
        await h.bound {
            await h.node.hostConditionDidChange(Self.battery(60, lid: .closed))
            while await h.moves.sessions.isEmpty { await Task.yield() }
            // The bag heats up while the first move is under way.
            await h.node.hostConditionDidChange(Self.battery(60, lid: .closed, thermal: .serious))
            // The assertion goes at once, before the run has even wound down.
            #expect(!h.lease.isHeld)
            while !(await h.node.evacuation.cancelRequested) { await Task.yield() }
            await h.moves.releaseFirst()
        }
        await h.settle()
        let report = try #require(await h.node.lastSleepBridgeReport)
        #expect(report.outcome == .thermal)
        #expect(h.lease.takeCount == 1 && h.lease.releaseCount == 1)
        #expect(h.delegate.finished.first?.movedCount == 1)
        #expect(h.delegate.finished.first?.cancelled == true)
    }

    @Test func stoppingTheNodeEndsARunAndReleasesTheBridgeAndTheNotice() async throws {
        let h = await harness(holdFirst: true)
        await h.bound {
            await h.node.hostConditionDidChange(Self.battery(60, lid: .closed))
            while await h.moves.sessions.isEmpty { await Task.yield() }
            let stopping = Task { await h.node.stopEvacuationTriggers() }
            while !(await h.node.evacuation.cancelRequested) { await Task.yield() }
            await h.moves.releaseFirst()
            await stopping.value
        }
        #expect(await h.node.evacuationDeparture == nil)
        #expect(await h.node.automaticRunInFlight == false)
        #expect(await h.node.evacuation.bridge == nil)
        #expect(h.clock.pendingSleepers == 0)
    }
}
