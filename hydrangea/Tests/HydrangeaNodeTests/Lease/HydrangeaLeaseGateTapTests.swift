import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 §8.20: the grantor's gate tap for leased guests, on the lease fake mesh. The host's gate
/// reports a guest's execs, writes and connects under the grantor's own container name; the tap
/// turns the leased guest's into trace events for the lease's owner and `noteLeaseTrace` carries
/// them, with the guest's `environment` (its coverage) first, to the owner's trace.
@Suite("Workspace leases: the gate tap feeds the lease's trace ring", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseGateTapTests {
    typealias F = LeaseNodeFixtures
    typealias Sink = HydrangeaLeaseTraceRingTests.Sink

    static let guestName = WorkspaceLeaseNaming.hostedName(
        session: F.session, logicalName: "session-vm")
    static let coverage = HydrangeaTraceCoverage([.processExec, .fileWrites, .network])

    static func gate(
        _ kind: HydrangeaGateEvent.Kind, _ target: String, seq: UInt64, container: String = guestName,
        operation: HydrangeaGateEvent.WriteOperation? = nil, port: UInt32? = nil
    ) -> HydrangeaGateEvent {
        HydrangeaGateEvent(
            containerID: container, sessionID: F.session, kind: kind, target: target,
            verdict: .observed,
            timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(seq)), seq: seq,
            pid: 40 + UInt32(seq), command: "sh", writeOperation: operation, port: port,
            subjectID: 9, cgroupID: 77, generationID: "g1")
    }

    static var environment: HydrangeaTraceEnvironment {
        HydrangeaTraceEnvironment(
            environment: HydrangeaTraceEnvironmentRef(.container, id: "ignored"),
            coverage: coverage, gate: "gate: observe",
            roots: [.init(path: "/work", scope: .known(.worktree))])
    }

    /// A tap whose sink is the grantor node's own feed, as the app wires it.
    static func tap(_ mesh: LeaseTestMesh) -> LeaseGuestTraceTap {
        LeaseGuestTraceTap(host: { F.grantorID }, sink: { [node = mesh.node] id, events in
            await node.noteLeaseTrace(leaseID: id, events: events)
        })
    }

    @Test("The owner receives the guest's environment with its coverage, then the mapped events, in order")
    func ownerReceivesEnvironmentAndEvents() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let sink = Sink()
        let borrower = mesh.borrower(via: LeaseClientBox(client), traceIngest: sink.ingest)
        _ = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(generation: 4), to: F.grantorID)

        let tap = Self.tap(mesh)
        tap.host(container: Self.guestName, as: LeaseHostedWorkspace(
            leaseID: lease.id, owner: F.session, workspaceClass: .linuxVM, guestWorktree: "/work"))
        #expect(tap.ingest(environment: Self.environment, forContainer: Self.guestName))
        let leftover = tap.ingest(gateEvents: [
            Self.gate(.exec, "/usr/bin/make", seq: 1),
            Self.gate(.write, "/work/out.o", seq: 2, operation: .create),
            Self.gate(.write, "/tmp/scratch", seq: 3, operation: .openForWrite),
            Self.gate(.connect, "tcp4 93.184.216.34:443", seq: 4, port: 443),
            Self.gate(.mount, "/work", seq: 5),
            Self.gate(.credentialRead, "/root/.netrc", seq: 6),
            Self.gate(.write, "/elsewhere", seq: 7, container: "someone-elses-box"),
        ])
        #expect(leftover.map(\.containerID) == ["someone-elses-box"], "other containers are the host's own")

        #expect(await leaseEventually { sink.taken.count == 6 })
        let taken = sink.taken
        // h3-sdk-linux-2 (class T): the wait above only RECORDS its failure; under load fewer than six events had
        // arrived and `taken[5]` below trapped, which ends the whole test process. Record and stop instead.
        guard taken.count >= 6 else {
            Issue.record("only \(taken.count) of the 6 trace events arrived: \(taken.map(\.body))")
            return
        }
        // The guest's environment leads, with its coverage, under the guest's own name and kind.
        guard case .environment(let reported) = taken[0].body else {
            Issue.record("the first event is not the environment: \(taken[0].body)")
            return
        }
        #expect(reported.coverage == Self.coverage)
        #expect(reported.environment == HydrangeaTraceEnvironmentRef(.linuxVM, id: Self.guestName))
        #expect(reported.gate == "gate: observe")
        #expect(taken[0].attribution.coverage == Self.coverage)
        #expect(taken[0].attribution.host == F.grantorID)
        #expect(taken.allSatisfy { $0.sessionID == F.session })
        #expect(taken.allSatisfy {
            $0.attribution.environment == HydrangeaTraceEnvironmentRef(.linuxVM, id: Self.guestName)
        })

        guard case .processExec(let exec) = taken[1].body,
            case .fileWrite(let created) = taken[2].body,
            case .fileWrite(let scratch) = taken[3].body,
            case .networkConnect(let connect) = taken[4].body,
            case .credentialRead(let credential) = taken[5].body
        else {
            Issue.record("unexpected bodies: \(taken.map(\.body))")
            return
        }
        #expect(exec.path == "/usr/bin/make" && exec.pid == 41)
        #expect(created.scope == .known(.worktree) && created.op == .known(.create))
        #expect(scratch.scope == .known(.containerLocal), "outside the checkout is the guest's own disk")
        #expect(connect.address == "93.184.216.34" && connect.port == 443)
        #expect(connect.scope == .known(.unknown), "a scope the gate tap cannot decide stays unknown")
        #expect(credential.path == "/root/.netrc")
        #expect(taken[1].attribution.source == .known(.kernel))
        #expect(taken[1].attribution.sourceSeq == 1 && taken[1].attribution.sourceGeneration == "g1")
        // The ring's positions ride the events, and the owner placed them under the lease's fence.
        #expect(taken.map(\.seq) == [1, 2, 3, 4, 5, 6])
        #expect(sink.calls.first?.generation == 4)
        await borrower.stop()
    }

    @Test("An environment reported before the lease is live goes out with the next events, once")
    func environmentWaitsForTheGrant() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let sink = Sink()
        let borrower = mesh.borrower(via: LeaseClientBox(client), traceIngest: sink.ingest)
        _ = try await mesh.grantor()
        let leaseID = UUID()

        let tap = Self.tap(mesh)
        tap.host(container: Self.guestName, as: LeaseHostedWorkspace(
            leaseID: leaseID, owner: F.session, workspaceClass: .linuxVM, guestWorktree: "/work"))
        // The guest came up while the grant was still being made: the feed has no live lease.
        #expect(tap.ingest(environment: Self.environment, forContainer: Self.guestName))
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.calls.isEmpty)

        _ = try await borrower.offer(F.offer(leaseID), to: F.grantorID)
        _ = tap.ingest(gateEvents: [Self.gate(.exec, "/bin/true", seq: 1)])
        #expect(await leaseEventually { sink.taken.count == 2 })
        // h3-sdk-linux-2 (class T): the wait only records its failure; an index past the end ends the test process.
        guard sink.taken.count >= 2 else {
            Issue.record("only \(sink.taken.count) of the 2 trace events arrived: \(sink.taken.map(\.body))")
            return
        }
        guard case .environment = sink.taken[0].body, case .processExec = sink.taken[1].body else {
            Issue.record("the environment must lead: \(sink.taken.map(\.body))")
            return
        }
        // Accepted once: the next batch carries events alone.
        _ = tap.ingest(gateEvents: [Self.gate(.exec, "/bin/false", seq: 2)])
        #expect(await leaseEventually { sink.taken.count == 3 })
        guard sink.taken.count >= 3 else {
            Issue.record("only \(sink.taken.count) of the 3 trace events arrived: \(sink.taken.map(\.body))")
            return
        }
        guard case .processExec(let second) = sink.taken[2].body else {
            Issue.record("expected a bare exec: \(sink.taken[2].body)")
            return
        }
        #expect(second.path == "/bin/false")
        await borrower.stop()
    }

    @Test("A guest the tap does not host is the host's own, and a lease that ended takes nothing")
    func unhostedAndEnded() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let sink = Sink()
        let borrower = mesh.borrower(via: LeaseClientBox(client), traceIngest: sink.ingest)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let tap = Self.tap(mesh)

        // Nothing hosted: every event comes back, no environment is taken.
        let events = [Self.gate(.exec, "/bin/ls", seq: 1)]
        #expect(tap.ingest(gateEvents: events) == events)
        #expect(!tap.ingest(environment: Self.environment, forContainer: Self.guestName))

        tap.host(container: Self.guestName, as: LeaseHostedWorkspace(
            leaseID: lease.id, owner: F.session, workspaceClass: .linuxVM, guestWorktree: "/work"))
        #expect(tap.isHosting(container: Self.guestName))
        tap.forget(leaseID: lease.id)
        #expect(!tap.isHosting(container: Self.guestName))
        #expect(tap.ingest(gateEvents: events) == events)
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.calls.isEmpty)
        #expect(await grantor.traceRing(lease.id) == nil)
        await borrower.stop()
    }
}
