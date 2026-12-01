import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaTrace
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 §8.20's open VM-evidence item, fake-source portion: a leased VM has no gate, so what the
/// grantor knows of it is what its launcher observed (shell source, shell-only coverage). The tap
/// feeds that to the lease's trace ring on the lease fake mesh, and B7 reads it after adoption:
/// it asks (never re-runs on) a guest it can only partly see.
@Suite("Workspace leases: a VM guest's launcher-observed trace", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseVMGuestTraceTests {
    typealias F = LeaseNodeFixtures
    typealias Sink = HydrangeaLeaseTraceRingTests.Sink

    static let guestName = "session-vm"

    /// What a launcher (or a guest agent, later) would report about one guest, driven by the test.
    struct FakeGuestObservationSource {
        let tap: LeaseGuestTraceTap
        let guest: String

        @discardableResult
        func emit(_ observations: [LeaseGuestObservation]) -> Bool {
            tap.ingest(observations: observations, forGuest: guest)
        }
    }

    static func hosted(_ leaseID: UUID, class workspaceClass: WorkspaceClass = .linuxVM)
        -> LeaseHostedWorkspace
    {
        LeaseHostedWorkspace(
            leaseID: leaseID, owner: F.session, workspaceClass: workspaceClass, guestWorktree: "/work")
    }

    /// A tap whose sink is the grantor node's own feed, as the app wires it.
    static func tap(_ mesh: LeaseTestMesh, nowMs: @escaping @Sendable () -> UInt64) -> LeaseGuestTraceTap {
        LeaseGuestTraceTap(host: { F.grantorID }, nowMs: nowMs, sink: { [node = mesh.node] id, events in
            await node.noteLeaseTrace(leaseID: id, events: events)
        })
    }

    // MARK: The owner's trace

    @Test("The owner receives the shell-only environment first, then the mapped events, under the lease's generation")
    func environmentThenEventsUnderTheLeaseGeneration() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let sink = Sink()
        let borrower = mesh.borrower(via: LeaseClientBox(client), traceIngest: sink.ingest)
        _ = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(generation: 4), to: F.grantorID)

        let tap = Self.tap(mesh, nowMs: { 1_800_000_000_000 })
        tap.host(guest: Self.guestName, as: Self.hosted(lease.id))
        let source = FakeGuestObservationSource(tap: tap, guest: Self.guestName)
        #expect(source.emit([
            .execStarted(id: "e1", argv: ["make"], cwd: "/work", atMs: 1_800_000_000_100),
            .execExited(id: "e1", argv: ["make"], cwd: "/work", exitCode: 0, durationMs: 50,
                        atMs: 1_800_000_000_150),
            .fileWrite(path: "/work/out.o", atMs: 1_800_000_000_160),
            .connect(target: "tcp4 93.184.216.34:443", port: 443, atMs: 1_800_000_000_170),
        ]))

        #expect(await leaseEventually { sink.taken.count == 4 })
        let taken = sink.taken
        // h3-sdk-linux-2 (class T): the wait above only RECORDS its failure; under load fewer than four events had
        // arrived and `taken[3]` below trapped, which ends the whole test process. Record and stop instead.
        guard taken.count >= 4 else {
            Issue.record("only \(taken.count) of the 4 trace events arrived: \(taken.map(\.body))")
            return
        }
        guard case .environment(let reported) = taken[0].body else {
            Issue.record("the first event is not the environment: \(taken[0].body)")
            return
        }
        #expect(reported.coverage == .shellOnly)
        #expect(reported.environment == HydrangeaTraceEnvironmentRef(.linuxVM, id: Self.guestName))
        #expect(taken.allSatisfy { $0.sessionID == F.session && $0.attribution.host == F.grantorID })
        guard case .shellCommand(let command) = taken[1].body, case .fileWrite(let write) = taken[2].body,
            case .networkConnect(let connect) = taken[3].body
        else {
            Issue.record("unexpected bodies: \(taken.map(\.body))")
            return
        }
        #expect(command.argv == ["make"] && command.exitCode == 0)
        #expect(write.scope == .known(.worktree))
        #expect(connect.address == "93.184.216.34")
        #expect(taken.dropFirst().allSatisfy {
            $0.attribution.source == .known(.shell) && $0.attribution.coverage == .shellOnly
        }, "launcher evidence is shell, never kernel")
        #expect(taken.map(\.seq) == [1, 2, 3, 4])
        #expect(sink.calls.first?.generation == 4, "the owner placed them under the lease's fence")
        await borrower.stop()
    }

    @Test("A guest the tap does not host contributes nothing")
    func unhostedGuestContributesNothing() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let sink = Sink()
        let borrower = mesh.borrower(via: LeaseClientBox(client), traceIngest: sink.ingest)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)

        let tap = Self.tap(mesh, nowMs: { 1_800_000_000_000 })
        let source = FakeGuestObservationSource(tap: tap, guest: Self.guestName)
        #expect(!source.emit([.fileWrite(path: "/work/a"), .connect(target: "tcp4 1.2.3.4:443")]))
        // Another guest is hosted; this one is still not.
        // h3-sdk-fix-5-q1 (h3-sdk-int-2, F6): the other guest is hosted as a CONTAINER, which queues nothing at
        // `host(guest:)` (its environment comes from a gate this test has none of). Hosted as a VM it declared its
        // launcher environment at once (`LeaseGuestTraceTap.host(guest:)` → `ingest(environment:)` → the consumer
        // task), and that environment, for a guest really hosted under this LIVE lease, reached the owner whenever the
        // consumer ran before the `forget` below: correct behaviour of the tap, and a race of this test's own (it failed
        // 1 run in 18, later 10 in 18, with no lease code changed). With nothing queued, `sink.calls` and the ring stay empty in
        // every order, and they still prove what they did: neither the unhosted guest's reports nor the reports made
        // after the lease was forgotten reach anyone.
        tap.host(guest: "someone-elses-vm", as: Self.hosted(lease.id, class: .sessionContainer))
        #expect(!source.emit([.fileWrite(path: "/work/a")]))
        tap.forget(leaseID: lease.id)
        #expect(!FakeGuestObservationSource(tap: tap, guest: "someone-elses-vm")
            .emit([.fileWrite(path: "/work/a")]), "an ended lease takes nothing")
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.calls.isEmpty)
        #expect(await grantor.traceRing(lease.id) == nil)
        await borrower.stop()
    }

    // MARK: B7 after adoption

    struct Takeover {
        let decision: HydrangeaRedoDecision
        let adopted: Bool
        let ownerEvents: [HydrangeaTraceEvent]
    }

    /// The dead owner's lease (generation 1) held a VM guest's launcher-observed events it never
    /// took; the new owner (generation 2) adopts the guest and decides the interrupted step.
    func takeover(
        expecting count: Int, drive: (FakeGuestObservationSource, UInt64) -> Void
    ) async throws -> Takeover {
        let ring = HydrangeaLeaseTraceRingTests()
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let rig = try HydrangeaNodeTraceRig()
        let (trace, t0) = await ring.ownerTrace(generation: 2, rig: rig)

        let deadClient = try await mesh.connect()
        let deadSink = Sink(accepting: false)
        let dead = mesh.borrower(over: deadClient, traceIngest: deadSink.ingest)
        let grantor = try await mesh.grantor()
        let first = try await dead.offer(F.offer(generation: 1), to: F.grantorID)

        let tap = Self.tap(mesh, nowMs: { t0 + 900 })
        tap.host(guest: Self.guestName, as: Self.hosted(first.id))
        drive(FakeGuestObservationSource(tap: tap, guest: Self.guestName), t0)
        #expect(await leaseEventually { deadSink.calls.flatMap(\.events).count >= count })
        #expect(deadSink.taken.isEmpty, "the dead owner never took them")
        await dead.stop()

        let newClient = try await mesh.reconnect()
        let recording: HydrangeaLeaseBorrower.TraceIngest = { session, generation, batch in
            await trace.ingestLeaseTrace(sessionID: session, ownerGeneration: generation, events: batch)
        }
        let owner = mesh.borrower(over: newClient, traceIngest: recording)
        let adopting = WorkspaceLeaseOffer(
            leaseID: UUID(), sessionID: F.session, ownerGeneration: 2, spec: F.spec(),
            adopt: WorkspaceLeaseAdoption(priorLeaseID: first.id))
        let second = try await owner.offer(adopting, to: F.grantorID)
        let adopted = await ring.adoptedTraceArrived(owner, second.id)
        let decision = await ring.decide(trace)
        let stored = try await trace.storedEvents(sessionID: F.session)
        await owner.stop()
        return Takeover(
            decision: decision, adopted: adopted,
            ownerEvents: stored.filter { $0.attribution.host == F.grantorID })
    }

    @Test("B7 asks about the network for a VM guest that connected: the launcher saw it")
    func adoptionAsksNetworkReachAfterAConnect() async throws {
        let result = try await takeover(expecting: 3) { source, t0 in
            source.emit([
                .fileWrite(path: "/work/out.txt", atMs: t0 + 1_100),
                .connect(target: "tcp4 93.184.216.34:443", port: 443, atMs: t0 + 1_200),
            ])
        }
        #expect(result.adopted)
        #expect(result.ownerEvents.count == 3, "the environment and the two observations, once each")
        #expect(result.ownerEvents.allSatisfy { $0.generation == 2 })
        #expect(result.decision.action == .ask)
        #expect(result.decision.reasons.contains(.networkReach))
        #expect(result.decision.steps == [HydrangeaRedoStep(turn: 1, step: 1)])
    }

    @Test("B7 asks, and does not re-run, for a VM guest with only shell-observed writes")
    func shellOnlyWritesAreNotCleanEvidence() async throws {
        let result = try await takeover(expecting: 3) { source, t0 in
            source.emit([
                .execExited(id: "e1", argv: ["make"], cwd: "/work", exitCode: 0, atMs: t0 + 1_050),
                .fileWrite(path: "/work/out.txt", atMs: t0 + 1_100),
            ])
        }
        #expect(result.adopted)
        #expect(result.ownerEvents.count == 3)
        #expect(result.decision.action == .ask, "a shell-only environment cannot show nothing else happened")
        #expect(!result.decision.reasons.isEmpty)
        #expect(result.decision.steps == [HydrangeaRedoStep(turn: 1, step: 1)])
    }

    // MARK: The grantor's launcher

    /// The server's own exec path reports a leased command's start and exit by the guest's name.
    @Test("WorkspaceLeaseServer reports an exec's start and, once waited, its exit, once")
    func serverReportsExecs() async throws {
        struct Resolver: WorkspaceLeaseSpecResolver {
            func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
                -> WorkspaceLeaseResolution
            {
                .init(
                    spec: .vm(VMSpec(
                        name: "vm-1", guestOS: .linux, cpus: 2, memoryGiB: 2, workdir: "/work",
                        idleTimeout: 60, guestUser: "agent")),
                    architecture: "arm64")
            }
        }
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var log: [(String, LeaseGuestObservation)] = []
            func add(_ guest: String, _ observations: [LeaseGuestObservation]) {
                lock.withLock { log += observations.map { (guest, $0) } }
            }
            var all: [(String, LeaseGuestObservation)] { lock.withLock { log } }
        }
        let seen = Seen()
        let provider = P11Provider()
        let server = WorkspaceLeaseServer(
            leasableClasses: [.linuxVM], resolver: Resolver(), provider: { _ in provider },
            checkout: { _ in nil }, observe: { seen.add($0, $1) })
        let offer = F.offer(spec: F.spec(.linuxVM))
        let (lease, _) = try await server.acquire(offer, adopting: nil)

        let handle = try await server.exec(
            WorkspaceExec(argv: ["make", "all"], workdir: "/work"), in: lease)
        #expect(seen.all.count == 1)
        guard case .execStarted(_, let argv, let cwd, _)? = seen.all.first?.1 else {
            Issue.record("expected a start: \(seen.all)")
            return
        }
        #expect(seen.all.first?.0 == "vm-1" && argv == ["make", "all"] && cwd == "/work")

        await provider.processes.first?.finish(3)
        #expect(await handle.wait() == 3)
        #expect(await handle.wait() == 3)
        #expect(seen.all.count == 2, "the exit is reported once")
        guard case .execExited(let id, let exitedArgv, _, let code, let duration, _)? = seen.all.last?.1,
            case .execStarted(let startID, _, _, _)? = seen.all.first?.1
        else {
            Issue.record("expected an exit: \(seen.all)")
            return
        }
        #expect(id == startID && exitedArgv == ["make", "all"] && code == 3 && (duration ?? -1) >= 0)

        // No observer: the handle is the provider's own.
        let quiet = WorkspaceLeaseServer(
            leasableClasses: [.linuxVM], resolver: Resolver(), provider: { _ in provider },
            checkout: { _ in nil })
        let (other, _) = try await quiet.acquire(offer, adopting: nil)
        let direct = try await quiet.exec(WorkspaceExec(argv: ["true"], workdir: "/work"), in: other)
        #expect(direct is FakeLeaseProcess)
    }
}
