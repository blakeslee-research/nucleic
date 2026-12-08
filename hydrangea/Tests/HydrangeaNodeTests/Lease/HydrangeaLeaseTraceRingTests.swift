import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaTrace
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 §8.16's trace rings, on the lease fake mesh: the grantor's ring of a lease's undelivered
/// trace events, their ingest into the owner's trace under its fence, and their return to B7's redo
/// decision on adoption.
@Suite("Workspace leases: trace rings and their ingest", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseTraceRingTests {
    typealias F = LeaseNodeFixtures
    static let environment = HydrangeaTraceEnvironmentRef(.linuxVM, id: "vm-1")
    static let coverage = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites, .network, .credentialReads])

    /// One guest event as the grantor's gate would report it: no step placement (the owner places
    /// it), the guest's environment, the grantor as the observing host.
    static func guest(_ body: HydrangeaTraceBody, at atMs: UInt64) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: 0, generation: 0, atMs: atMs, sessionID: F.session,
            attribution: HydrangeaTraceAttribution(
                turn: nil,
                step: HydrangeaTraceStepRef(
                    index: nil, phase: .known(.unknown), basis: .known(.none)),
                host: F.grantorID, environment: environment, source: .known(.kernel),
                coverage: coverage),
            body: body)
    }

    static func write(_ path: String, at atMs: UInt64) -> HydrangeaTraceEvent {
        guest(
            .fileWrite(HydrangeaTraceFileWrite(
                path: path, op: .known(.create), scope: .known(.worktree))), at: atMs)
    }

    static func connect(at atMs: UInt64) -> HydrangeaTraceEvent {
        guest(
            .networkConnect(HydrangeaTraceNetworkConnect(
                family: .known(.tcp4), address: "93.184.216.34", port: 443,
                scope: .known(.internet))), at: atMs)
    }

    static func attach(at atMs: UInt64) -> HydrangeaTraceEvent {
        guest(
            .environment(HydrangeaTraceEnvironment(
                environment: environment, coverage: coverage, gate: "active")), at: atMs)
    }

    static func writes(_ range: ClosedRange<Int>, from atMs: UInt64 = 1_000) -> [HydrangeaTraceEvent] {
        range.map { write("/work/f-\($0).txt", at: atMs + UInt64($0)) }
    }

    /// What the owner's trace did with each run it was offered, and what it answers next.
    final class Sink: @unchecked Sendable {
        struct Call: Sendable {
            let session: SessionID
            let generation: UInt64?
            let events: [HydrangeaTraceEvent]
            let accepted: Bool
        }
        private let lock = NSLock()
        private var accepting: Bool
        private var log: [Call] = []

        init(accepting: Bool = true) { self.accepting = accepting }

        func accept(_ value: Bool) { lock.withLock { accepting = value } }
        var calls: [Call] { lock.withLock { log } }
        /// The events the owner took, in the order it took them.
        var taken: [HydrangeaTraceEvent] { calls.filter(\.accepted).flatMap(\.events) }

        var ingest: HydrangeaLeaseBorrower.TraceIngest {
            { [self] session, generation, events in
                lock.withLock {
                    log.append(Call(
                        session: session, generation: generation, events: events,
                        accepted: accepting))
                    return accepting ? .recorded(events.count) : .refused(.notOwned)
                }
            }
        }
    }

    // MARK: Delivery and acknowledgement

    // MARK: Disconnection, resync and overflow

    @Test("A ring past its cap delivers the newest events behind an explicit loss marker, never silently")
    func overflowYieldsTheLossMarker() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let sink = Sink(accepting: false)
        let borrower = mesh.borrower(via: box, traceIngest: sink.ingest)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)

        // 300 events against the 256-event cap, while the owner takes none.
        #expect(await grantor.noteTrace(leaseID: lease.id, events: Self.writes(1...300)))
        let ring = try #require(await grantor.traceRing(lease.id))
        #expect(ring.count == 256)
        #expect(ring.holdsLossMarker)
        #expect(ring.droppedEvents == 45)

        sink.accept(true)
        let second = try await mesh.reconnect()
        box.set(second)
        await first.disconnect()
        #expect(await leaseEventually { sink.taken.count == 256 })
        let taken = sink.taken
        let marker = try #require(taken.first)
        #expect(LeaseTraceRing.isLossMarker(marker))
        guard case .gap(let gap) = marker.body else {
            Issue.record("the marker is not a gap")
            return
        }
        #expect(gap.count == 45, "it counts exactly what the ring dropped")
        #expect(gap.reason.known == .deliverySink)
        // The survivors are the newest 255, contiguous behind the marker, ending at the tip.
        #expect(taken.dropFirst().map(\.seq) == Array(UInt64(46)...300))
        #expect(await leaseEventually { await grantor.traceRing(lease.id)?.isEmpty == true })
        await borrower.stop()
    }

    // MARK: The fence

    // MARK: The owner's trace

    /// A trace owning `F.session` at `generation`, with a turn whose step 0 completed and whose
    /// step 1 was open from `t0 + 1_000` on: the owner died in it.
    func ownerTrace(
        generation: UInt64, rig: HydrangeaNodeTraceRig
    ) async -> (trace: HydrangeaNodeTrace, t0: UInt64) {
        rig.own(F.session, generation: generation)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: F.session, signal: .turnStarted(turnIndex: 1), atMs: t0),
            .agent(
                sessionID: F.session,
                signal: .stepStarted(StepStarted(stepIndex: 0, toolCallID: "c0", toolName: "Bash")),
                atMs: t0 + 10),
            .agent(
                sessionID: F.session,
                signal: .stepCompleted(StepCompleted(
                    stepIndex: 0, toolCallID: "c0", toolName: "Bash",
                    durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))),
                atMs: t0 + 500),
            .agent(
                sessionID: F.session,
                signal: .stepStarted(StepStarted(stepIndex: 1, toolCallID: "c1", toolName: "Bash")),
                atMs: t0 + 1_000),
        ])
        rig.advance(2_000)
        return (trace, t0)
    }

    func decide(_ trace: HydrangeaNodeTrace) async -> HydrangeaRedoDecision {
        await HydrangeaRedoEvaluator(trace: trace).decide(
            sessionID: F.session, checkpoint: HydrangeaRedoPolicyTests.checkpoint(turn: 1, step: 0))
    }

    @Test("The ingest records under the session's current generation and refuses a stale or unopened one")
    func ingestIsFenced() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let (trace, t0) = await ownerTrace(generation: 2, rig: rig)
        let events = [Self.write("/work/a.txt", at: t0 + 1_100)]

        // A lease of the superseded generation is refused and records nothing.
        let stale = await trace.ingestLeaseTrace(
            sessionID: F.session, ownerGeneration: 1, events: events)
        #expect(stale == .refused(.staleGeneration(batch: 1, current: 2)))
        // One ahead of what this host has opened is not recorded either: its context lags.
        let ahead = await trace.ingestLeaseTrace(
            sessionID: F.session, ownerGeneration: 3, events: events)
        #expect(ahead == .refused(.generationNotOpen(batch: 3, current: 2)))
        let before = try await trace.storedEvents(sessionID: F.session)
        #expect(!before.contains { $0.attribution.host == F.grantorID })

        // Under the session's own generation it is recorded, on this host's chain at that generation.
        let ok = await trace.ingestLeaseTrace(
            sessionID: F.session, ownerGeneration: 2, events: events)
        #expect(ok == .recorded(1))
        let after = try await trace.storedEvents(sessionID: F.session)
        let recorded = try #require(after.last { $0.attribution.host == F.grantorID })
        #expect(recorded.generation == 2)
        #expect(recorded.attribution.environment == Self.environment)
        #expect(recorded.attribution.step.index == 1, "placed in the step open when it happened")
        #expect(recorded.attribution.turn == 1)

        // A session this host does not own, and a disabled trace.
        #expect(await trace.ingestLeaseTrace(
            sessionID: SessionID(rawValue: "someone-elses"), ownerGeneration: 2, events: events)
            == .refused(.notOwned))
        let off = rig.trace(enabled: false)
        #expect(await off.ingestLeaseTrace(
            sessionID: F.session, ownerGeneration: 2, events: events) == .discarded)
    }

    // MARK: Adoption and B7

    /// Waits for the adopted trace on a real-time deadline. The lease timers (and the wait's own
    /// timeout) run on the mesh's virtual clock, which nothing here advances, so a trace that never
    /// comes would hang the test: the deadline cancels the wait instead, and the test fails with
    /// what the owner had ingested.
    func adoptedTraceArrived(
        _ owner: HydrangeaLeaseBorrower, _ leaseID: UUID, within seconds: Int = 30
    ) async -> Bool {
        let waiter = Task { await owner.awaitAdoptedTrace(leaseID: leaseID, timeout: 3_600) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(seconds))
            waiter.cancel()
        }
        defer { deadline.cancel() }
        let arrived = await waiter.value
        if !arrived {
            let through = await owner.traceIngestedThrough(leaseID)
            Issue.record(
                "the adopted trace did not arrive in \(seconds) s (ingested through \(through))")
        }
        return arrived
    }

    /// The takeover: the dead owner's lease (generation 1) held events its owner never took; the
    /// new owner (generation 2, the trace `T` here) adopts the guest. Returns what the adopting
    /// borrower's trace holds and B7's decision once the adopted trace is in.
    struct Takeover {
        let decision: HydrangeaRedoDecision
        let adopted: Bool
        let oldLease: UUID
        let newLease: UUID
        let ownerEvents: [HydrangeaTraceEvent]
        let deadOwnerCalls: [Sink.Call]
    }

    func takeover(
        guestEvents: (UInt64) -> [HydrangeaTraceEvent], capacity: Bool = false
    ) async throws -> Takeover {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let rig = try HydrangeaNodeTraceRig()
        let (trace, t0) = await ownerTrace(generation: 2, rig: rig)

        // The dead owner: its borrower is on the wire but its ingest is the fenced trace (it
        // would record under generation 1, which the new owner's chain has moved past).
        let deadClient = try await mesh.connect()
        let deadSink = Sink(accepting: false)
        let dead = mesh.borrower(over: deadClient, traceIngest: deadSink.ingest)
        let grantor = try await mesh.grantor()
        let first = try await dead.offer(F.offer(generation: 1), to: F.grantorID)
        _ = await grantor.noteTrace(leaseID: first.id, events: guestEvents(t0))
        let events = guestEvents(t0)
        // (The ring holds at most 256 of them.)
        #expect(await leaseEventually {
            deadSink.calls.flatMap(\.events).count >= min(events.count, 256)
        })
        #expect(deadSink.taken.isEmpty, "the dead owner never took them")
        await dead.stop()

        // The new owner adopts the warm guest at generation 2.
        let newClient = try await mesh.reconnect()
        let ownerSink = Sink()
        let recording: HydrangeaLeaseBorrower.TraceIngest = { session, generation, batch in
            let result = await trace.ingestLeaseTrace(
                sessionID: session, ownerGeneration: generation, events: batch)
            _ = await ownerSink.ingest(session, generation, batch)
            return result
        }
        let owner = mesh.borrower(over: newClient, traceIngest: recording)
        let adopting = WorkspaceLeaseOffer(
            leaseID: UUID(), sessionID: F.session, ownerGeneration: 2, spec: F.spec(),
            adopt: WorkspaceLeaseAdoption(priorLeaseID: first.id))
        let second = try await owner.offer(adopting, to: F.grantorID)
        let adopted = await adoptedTraceArrived(owner, second.id)
        let decision = await decide(trace)

        // The fenced lease's ring is the new lease's now, and drains once acknowledged.
        #expect(await grantor.traceRing(first.id) == nil)
        if adopted {
            #expect(await leaseEventually { await grantor.traceRing(second.id)?.isEmpty ?? true })
        }
        let stored = try await trace.storedEvents(sessionID: F.session)
        await owner.stop()
        return Takeover(
            decision: decision, adopted: adopted, oldLease: first.id, newLease: second.id,
            ownerEvents: stored.filter { $0.attribution.host == F.grantorID },
            deadOwnerCalls: deadSink.calls)
    }

    /// Events of the interrupted step 1, on the guest, as the grantor's gate saw them.
    static func interruptedStep(
        _ t0: UInt64, reaching network: Bool, extra: [HydrangeaTraceEvent] = []
    ) -> [HydrangeaTraceEvent] {
        var events = [attach(at: t0 + 900), write("/work/out.txt", at: t0 + 1_100)]
        if network { events.append(connect(at: t0 + 1_200)) }
        return events + extra
    }

    @Test("The new owner gets only what the dead owner never acknowledged, renumbered, with no false loss")
    func adoptionAfterPartialDelivery() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let rig = try HydrangeaNodeTraceRig()
        let (trace, t0) = await ownerTrace(generation: 2, rig: rig)
        let grantor = try await mesh.grantor()

        // The dead owner took the first three (and acknowledged them), then went away.
        let deadSink = Sink()
        let dead = mesh.borrower(over: try await mesh.connect(), traceIngest: deadSink.ingest)
        let first = try await dead.offer(F.offer(generation: 1), to: F.grantorID)
        _ = await grantor.noteTrace(leaseID: first.id, events: [
            Self.attach(at: t0 + 900), Self.write("/work/a.txt", at: t0 + 1_100),
            Self.write("/work/b.txt", at: t0 + 1_101),
        ])
        #expect(await leaseEventually { deadSink.taken.count == 3 })
        #expect(await leaseEventually { await grantor.traceRing(first.id)?.isEmpty == true })
        deadSink.accept(false)
        _ = await grantor.noteTrace(leaseID: first.id, events: [
            Self.connect(at: t0 + 1_200), Self.write("/work/c.txt", at: t0 + 1_300),
        ])
        #expect(await leaseEventually { deadSink.calls.count >= 2 })
        #expect(await grantor.traceRing(first.id)?.count == 2, "positions 4 and 5 stay")
        await dead.stop()

        let owner = mesh.borrower(
            over: try await mesh.reconnect(),
            traceIngest: { session, generation, events in
                await trace.ingestLeaseTrace(
                    sessionID: session, ownerGeneration: generation, events: events)
            })
        let second = try await owner.offer(
            WorkspaceLeaseOffer(
                leaseID: UUID(), sessionID: F.session, ownerGeneration: 2, spec: F.spec(),
                adopt: WorkspaceLeaseAdoption(priorLeaseID: first.id)),
            to: F.grantorID)
        #expect(await adoptedTraceArrived(owner, second.id))
        #expect(await owner.traceIngestedThrough(second.id) == 2, "renumbered from 1")

        let stored = try await trace.storedEvents(sessionID: F.session)
        let fromGuest = stored.filter { $0.attribution.host == F.grantorID }
        #expect(fromGuest.count == 2, "exactly the unacknowledged two, and no loss marker")
        #expect(!fromGuest.contains(where: LeaseTraceRing.isLossMarker))
        let decision = await decide(trace)
        #expect(decision.action == .ask)
        #expect(decision.reasons.contains(.networkReach))
        await owner.stop()
    }

    // MARK: Order on the wire, and the wait's own bounds

}
