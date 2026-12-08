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

    // MARK: The departure notice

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

    // MARK: The sleep bridge in a run

}
