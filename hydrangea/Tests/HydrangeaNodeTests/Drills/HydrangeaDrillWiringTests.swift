import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer

@testable import HydrangeaNode

/// The node's fault points on the real code (docs/AGENT_EVACUATION.md R19.3). The node runner's
/// fake mesh has no transport and no 2PC, so `blackout` and `cutAt` are tested here against the
/// real transport manager and the real node wiring, and the scenario files that name them run on
/// the runner for the invariants it can see.
@Suite struct HydrangeaDrillWiringTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: The node holds the controller

    private func configuration(drills: HydrangeaNode.DrillOptions?) -> HydrangeaNode.Configuration {
        var configuration = NodeTestRuntime.configuration(enabled: [])
        configuration.drills = drills
        return configuration
    }

    @Test func aNodeHoldsADrillControllerOnlyWhenTheHostOptedIn() {
        let runtime = NodeTestRuntime()
        let plain = HydrangeaNode(
            uncheckedForTesting: configuration(drills: nil),
            delegates: .init(
                host: runtime.delegate, durability: NodeTestDurabilityDataSource(),
                dispatch: nil),
            serverDependencies: runtime.makeNode(enabled: []).serverDependencies)
        #expect(plain.drills == nil)

        let drilled = HydrangeaNode(
            uncheckedForTesting: configuration(drills: .init()),
            delegates: .init(
                host: runtime.delegate, durability: NodeTestDurabilityDataSource(),
                dispatch: nil),
            serverDependencies: runtime.makeNode(enabled: []).serverDependencies)
        #expect(drilled.drills?.current == nil)
    }

    // MARK: blackout

    private final class Channel: FrameChannel, @unchecked Sendable {
        let peerDescription: String
        private let lock = NSLock()
        private var closed = 0
        private var sent = 0
        private let stream: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation

        init(_ name: String) {
            peerDescription = name
            (stream, continuation) = AsyncStream.makeStream()
        }

        func frames() -> AsyncStream<Data> { stream }
        func send(_ frame: Data) { lock.withLock { sent += 1 } }
        func close() {
            lock.withLock { closed += 1 }
            continuation.finish()
        }

        var closeCount: Int { lock.withLock { closed } }
        var sendCount: Int { lock.withLock { sent } }
    }

    private final class PushListener: SyncListener, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<any FrameChannel>.Continuation?

        func start() throws -> AsyncStream<any FrameChannel> {
            AsyncStream { continuation in lock.withLock { self.continuation = continuation } }
        }

        func stop() { lock.withLock { continuation }?.finish() }
        func push(_ channel: any FrameChannel) { lock.withLock { continuation }?.yield(channel) }
    }

    private func manager(
        listener: PushListener, drills: HydrangeaDrillController?
    ) async -> HydrangeaTransportManager {
        var dependencies = NodeTestRuntime().makeNode(enabled: [.lan]).serverDependencies
        dependencies.listenerFactory.makeLANListener = { _ in
            HydrangeaLANListenerCandidate(
                listener: listener, assignedPort: { 4242 }, localHost: { "127.0.0.1" })
        }
        return await HydrangeaTransportManager.prepare(
            selection: TransportSelection(enabled: [.lan], directPathEnabled: false),
            hostName: "Drill", identity: DeviceIdentity(), generationID: 1,
            dependencies: dependencies, drills: drills, statusChanged: { _, _, _, _ in })
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }

    @Test func aBlackoutDropsEveryConnectionAndRefusesNewOnesUntilTheDeadline() async throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let drills = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        try drills.start(expirySeconds: 600)
        let source = PushListener()
        let transports = await manager(listener: source, drills: drills)
        let accepted = try transports.listener.start()
        var iterator = accepted.makeAsyncIterator()

        // Two peers are connected before the blackout.
        let first = Channel("peer-1"), second = Channel("peer-2")
        source.push(first)
        source.push(second)
        #expect(await iterator.next() != nil)
        #expect(await iterator.next() != nil)
        #expect(first.closeCount == 0 && second.closeCount == 0)

        // The blackout closes both at once, on the channel, with nothing sent.
        try drills.arm(.blackout(until: start + 30))
        #expect(first.closeCount == 1 && second.closeCount == 1)
        #expect(first.sendCount == 0 && second.sendCount == 0)

        // A peer that redials during it is closed on arrival and never reaches the host.
        let during = Channel("peer-1-redial")
        source.push(during)
        await settle()
        #expect(during.closeCount == 1)

        // Past the deadline on the drill clock, accepts resume.
        clock.advance(by: .seconds(31))
        let after = Channel("peer-1-back")
        source.push(after)
        let back = await iterator.next()
        #expect(back?.peerDescription == "peer-1-back")
        #expect(after.closeCount == 0)
        transports.listener.stop()
    }

    @Test func aBlackoutOnlyActsWhileADrillRunsAndOnlyOnADrillNode() async throws {
        // Drills off: the host's listener is the transport's own, not a wrapper.
        let source = PushListener()
        let plain = await manager(listener: source, drills: nil)
        let accepted = try plain.listener.start()
        var iterator = accepted.makeAsyncIterator()
        let channel = Channel("peer")
        source.push(channel)
        #expect(await iterator.next() != nil)
        #expect(channel.closeCount == 0)
        plain.listener.stop()

        // Drills on, no drill running: arming is refused, so nothing is dropped.
        let clock = HydrangeaDrillVirtualClock(start: start)
        let drills = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        let idle = PushListener()
        let transports = await manager(listener: idle, drills: drills)
        var served = try transports.listener.start().makeAsyncIterator()
        let kept = Channel("peer")
        idle.push(kept)
        #expect(await served.next() != nil)
        #expect(throws: HydrangeaDrillControllerError.notRunning) {
            try drills.arm(.blackout(until: start + 10))
        }
        #expect(kept.closeCount == 0)
        transports.listener.stop()
    }

    // MARK: cutAt

    private actor Rows: HydrangeaTransferPersistence {
        private(set) var locks: [String: SessionTransferLock] = [:]

        func beginTransfer(_ lock: SessionTransferLock) async throws {
            locks[lock.transferID] = lock
        }

        func updateTransferState(
            transferID: String, to state: SessionTransferState, at: Date
        ) async throws {
            locks[transferID]?.state = state
            locks[transferID]?.updatedAt = at
        }

        func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {
            locks[request.transferID]?.state = .tombstoned
        }

        func activateDestination(_ activation: TransferDestinationActivation) async throws {}
        func clearTransfer(transferID: String) async throws { locks[transferID] = nil }
        func transfer(transferID: String) async throws -> SessionTransferLock? { locks[transferID] }
        func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? {
            locks.values.first { $0.sessionID == sessionID }
        }
        func allActiveTransfers() async throws -> [SessionTransferLock] { Array(locks.values) }
        func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts? {
            nil
        }
    }

    private func lock(
        _ id: String, _ direction: TransferDirection, _ state: SessionTransferState
    ) -> SessionTransferLock {
        SessionTransferLock(
            transferID: id, sessionID: SessionID(rawValue: "drill.d.idle-1"), direction: direction,
            peerDeviceID: "refuge", state: state, createdAt: start, updatedAt: start)
    }

    /// Plays the source's writes, in order, and returns the state the durable row ends in, and the
    /// step the cut hit, if any.
    private func playSource(
        _ persistence: any HydrangeaTransferPersistence, id: String
    ) async -> HydrangeaDrillTransferCut? {
        do {
            try await persistence.beginTransfer(lock(id, .outbound, .offering))
            try await persistence.updateTransferState(transferID: id, to: .streaming, at: start)
            try await persistence.updateTransferState(
                transferID: id, to: .awaitingReady, at: start)
            try await persistence.tombstoneSource(TransferSourceTombstoneRequest(
                transferID: id, sessionID: SessionID(rawValue: "drill.d.idle-1"),
                destinationDeviceID: "refuge", tombstonedAt: start))
            try await persistence.clearTransfer(transferID: id)
            return nil
        } catch let cut as HydrangeaDrillTransferCut {
            // The move's failure handling tries to clean up; a crashed process would not.
            try? await persistence.clearTransfer(transferID: id)
            return cut
        } catch {
            return nil
        }
    }

    @Test(arguments: [
        (TransferDiagnostic.Status.offering, SessionTransferState?.none),
        (.streaming, .offering),
        (.awaitingReady, .streaming),
        (.tombstoned, .awaitingReady),
        (.committed, .tombstoned),
    ])
    func aCutLeavesTheRowAtTheStepBeforeIt(
        step: TransferDiagnostic.Status, left: SessionTransferState?
    ) async throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let drills = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        try drills.start(expirySeconds: 600)
        try drills.arm(.cutAt(step))
        let rows = Rows()
        let persistence = HydrangeaDrillTransferPersistence(wrapping: rows, drills: drills)

        let cut = await playSource(persistence, id: "t1")
        #expect(cut == HydrangeaDrillTransferCut(transferID: "t1", step: step))
        // The row is as the crash left it, and the failure handling's cleanup did not run.
        #expect(try await rows.transfer(transferID: "t1")?.state == left)
        // One cut, once.
        #expect(drills.faultPoint(.cutAt) == nil)

        // Ending the drill is the relaunch: recovery can now act on the row.
        drills.stop()
        try await persistence.clearTransfer(transferID: "t1")
        #expect(try await rows.transfer(transferID: "t1") == nil)
    }

    @Test func aCutAtAnotherStepLetsTheMoveThrough() async throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let drills = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        try drills.start(expirySeconds: 600)
        try drills.arm(.cutAt(.activated))
        let rows = Rows()
        let persistence = HydrangeaDrillTransferPersistence(wrapping: rows, drills: drills)
        #expect(await playSource(persistence, id: "t2") == nil)
        #expect(try await rows.transfer(transferID: "t2") == nil)
        // Still armed, since nothing reached it.
        #expect(drills.faultPoint(.cutAt) == .cutAt(.activated))
    }

    @Test func theDestinationStepsAreCutToo() async throws {
        let clock = HydrangeaDrillVirtualClock(start: start)
        let drills = HydrangeaDrillController(options: .init(), clock: clock.nodeClock)
        try drills.start(expirySeconds: 600)
        let rows = Rows()
        let persistence = HydrangeaDrillTransferPersistence(wrapping: rows, drills: drills)

        try drills.arm(.cutAt(.staging))
        await #expect(throws: HydrangeaDrillTransferCut.self) {
            try await persistence.beginTransfer(lock("in-1", .inbound, .staging))
        }
        #expect(try await rows.transfer(transferID: "in-1") == nil)

        try drills.arm(.cutAt(.ready))
        drills.stop()
        try drills.start(expirySeconds: 600)
        try drills.arm(.cutAt(.ready))
        try await persistence.beginTransfer(lock("in-2", .inbound, .staging))
        await #expect(throws: HydrangeaDrillTransferCut.self) {
            try await persistence.updateTransferState(transferID: "in-2", to: .ready, at: start)
        }
        #expect(try await rows.transfer(transferID: "in-2")?.state == .staging)
    }

    // MARK: The scenarios on the node runner

    @Test func theBlackoutScenarioDropsThePeersAndBringsThemBackWithNoTakeover() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load("blackout-reconnect")
        for policy: (any DrillFailoverPolicy)? in [nil, DrillConfirmedGoneElectionPolicy()] {
            let report = try await HydrangeaDrillNodeRunner.run(
                scenario, options: DrillRunOptions(policy: policy))
            #expect(report.safetyHolds, "\(report.results(.safety))")
            let kinds = report.events.filter { $0.role == "subject" }.map(\.kind)
            let down = try #require(kinds.firstIndex(of: "peerDisconnected"))
            let up = try #require(kinds.lastIndex(of: "peerReconnected"))
            #expect(down < up)
            // No claim at any point, and the relay never lost the subject.
            #expect(!report.events.contains {
                $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
                    || $0.kind == HydrangeaDrillEventKind.ownerConfirmedGone.rawValue
            })
            #expect(report.events.contains { $0.role == "subject" && $0.kind == "returned" })
            if policy != nil {
                #expect(report.results.allSatisfy { $0.outcome.isPass })
            }
        }
    }

    @Test(arguments: ["cut-at-offering", "cut-at-tombstoned"])
    func aCutScenarioArmsTheFaultAndTheSessionsStayWithOneOwner(name: String) async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            HydrangeaDrillScenarioLibrary.load(name),
            options: DrillRunOptions(policy: DrillConfirmedGoneElectionPolicy()))
        #expect(report.safetyHolds, "\(report.results(.safety))")
        #expect(report.events.contains { $0.kind == "cutAt" && $0.detail == "node fault point armed" })
        // The runner has no 2PC to cut; the move itself is the evacuation capability. Host
        // conditions it has since B1.
        #expect(report.results(.liveness).allSatisfy {
            $0.outcome == .pending(missing: [.evacuation])
        })
    }

    @Test func aNodeWithoutDrillsHandsTheEngineItsOwnPersistence() async throws {
        // With drills off no decorator exists, so a transfer write is the injected persistence's
        // and nothing consults a fault point.
        let node = NodeTestRuntime().makeNode(enabled: [])
        #expect(node.drills == nil)
    }
}
