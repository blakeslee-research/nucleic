import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 P3 on the fake mesh: a borrower's lease view through a grantor node's real server bridge
/// adapter, `SyncHost` and `LiveViewMux` (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.4).
@Suite("Workspace leases on the fake mesh", .serialized, .timeLimit(.minutes(1)))
struct HydrangeaLeaseMeshTests {
    typealias F = LeaseNodeFixtures

    @Test("A borrower leases, runs a command, and reads its output, stdin echoed, exit code kept")
    func execRoundTrip() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()

        let offer = F.offer()
        let lease = try await borrower.offer(offer, to: F.grantorID)
        #expect(lease.id == offer.leaseID)
        #expect(lease.grantorDeviceID == F.grantorID)
        #expect(lease.borrowerDeviceID == F.borrowerID)
        #expect(lease.grantorEpoch == grantor.epoch)
        // The provider minted its own id; the grant carries the borrower's (§8.3).
        let hold = try #require(mesh.serving.acquired.first)
        #expect(hold.id != offer.leaseID)
        #expect(borrower.stamps.grantorIDs(for: F.session) == [F.grantorID])

        let request = F.exec(lease.id)
        let handle = try await borrower.exec(request)
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        #expect(process.hold.id == hold.id, "the grantor execs in the provider's own hold")
        #expect(process.exec.attribution?.sessionID == F.session)
        #expect(process.exec.argv == ["make"])

        try handle.writeLine(Data("input".utf8))
        handle.closeStdin()
        #expect(await leaseEventually { process.received == [Data("input".utf8)] && process.receivedEOF })

        let reading = Task { await leaseCollect(handle) }
        process.write("one")
        process.write("warn", stream: .stderr)
        process.write("two")
        process.finish(3)
        let output = await reading.value
        #expect(output.stdout == ["one", "two"])
        #expect(output.stderr == ["warn"])
        #expect(await handle.wait() == 3)
        // The final ack drains the ring, and the grantor drops it.
        #expect(await leaseEventually {
            await grantor.bufferedBytes(leaseID: lease.id, execID: request.execID) == 0
        })

        await borrower.release(lease.id)
        #expect(await leaseEventually { mesh.serving.released.map(\.id) == [hold.id] })
        #expect(await grantor.leaseCount == 0)
        #expect(borrower.stamps.grantorIDs(for: F.session).isEmpty)
        await borrower.stop()
    }

    @Test("Forced resyncs mid-stream lose no byte and deliver none twice")
    func forcedResyncIsLossless() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)

        let lines = (0..<2_000).map { index in
            "line \(index) " + String(repeating: Character(UnicodeScalar(65 + index % 26)!), count: 700)
        }
        let reading = Task { await leaseCollect(handle) }
        for (index, line) in lines.enumerated() {
            process.write(line)
            if index % 400 == 199, let channel = await grantor.channelID(of: F.borrowerID) {
                // What the mux does on an overflow: the producer's `resync()`.
                await grantor.resync(borrower: F.borrowerID, channel: channel)
            }
        }
        process.finish(0)
        let output = await reading.value
        #expect(output.stdout.count == lines.count)
        #expect(output.stdout == lines)
        #expect(await handle.wait() == 0)
        await borrower.stop()
    }

    @Test("A newer owner generation revokes the lease and kills its running command")
    func newerGenerationRevokes() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(generation: 1), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)

        await grantor.observeOwnerGeneration(2, for: F.session)

        var iterator = events.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .lost(lease, .revoked(.fenced)))
        #expect(process.receivedSignals.contains(SIGKILL))
        #expect(await handle.wait() == -1)
        #expect(await borrower.heldLeases().isEmpty)
        #expect(borrower.stamps.grantorIDs(for: F.session).isEmpty)
        // A fenced lease's guest stays warm for adoption: nothing released yet.
        #expect(mesh.serving.released.isEmpty)
        // The superseded owner's next offer is refused.
        await #expect(throws: WorkspaceLeaseRefusalError(.fenced)) {
            _ = try await borrower.offer(F.offer(generation: 1), to: F.grantorID)
        }
        await borrower.stop()
    }

    @Test("Refusals reach the borrower: host class, an unserved class, the provider's own")
    func refusals() async throws {
        let mesh = try await LeaseTestMesh.make(leaseServing: [.linuxVM])
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        await #expect(throws: WorkspaceLeaseRefusalError(.unsupportedClass)) {
            _ = try await borrower.offer(F.offer(spec: F.spec(.host)), to: F.grantorID)
        }
        await #expect(throws: WorkspaceLeaseRefusalError(.servingDisabled)) {
            _ = try await borrower.offer(F.offer(spec: F.spec(.sessionContainer)), to: F.grantorID)
        }
        mesh.serving.refuseNext(WorkspaceLeaseRefusalError(.capacity))
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await borrower.offer(F.offer(), to: F.grantorID)
        }
        #expect(mesh.serving.acquired.isEmpty)
        // A re-sent offer for a granted lease is answered with the same grant.
        let offer = F.offer()
        let first = try await borrower.offer(offer, to: F.grantorID)
        #expect(mesh.serving.acquired.count == 1)
        #expect(first.id == offer.leaseID)
        await borrower.stop()
    }

    // MARK: - Routing

    @Test("org.hydrangea.* is routed ahead of the host; control scope is the floor")
    func sdkRouting() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }

        let viewer = try await mesh.connect(deviceID: "phone", scope: .view)
        let forbidden = try await viewer.openView(namespace: WorkspaceLeaseChannel.namespace)
        #expect(await Self.closeReason(forbidden) == .forbidden)

        let controller = try await mesh.connect(deviceID: "peer-mac", scope: .control)
        let unknown = try await controller.openView(namespace: "org.hydrangea.not-a-view")
        #expect(await Self.closeReason(unknown) == .unsupported)

        let app = try await controller.openView(namespace: "com.example.panel")
        #expect(await Self.closeReason(app) == .unsupported)
        // The host delegate saw only the app namespace, never an SDK one.
        #expect(mesh.hostLiveViews.namespaces == ["com.example.panel"])
    }

    @Test("A node that serves leases serves the channel even with no host live-view delegate")
    func leaseServingForcesLiveViews() async throws {
        let mesh = try await LeaseTestMesh.make(hostServesLiveViews: false)
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        #expect(lease.grantorDeviceID == F.grantorID)
        await borrower.stop()
    }

    // MARK: - Timers on virtual time

    @Test("Keepalive acks hold a lease active; a silent borrower is orphaned, then reaped")
    func keepaliveOrphanAndReap() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let hold = try #require(mesh.serving.acquired.first)

        // Six heartbeat intervals: the borrower's empty acks renew the lease each time, and the
        // grantor's heartbeats keep the borrower from suspecting it.
        for step in 1...6 {
            await mesh.advance(by: 5, armed: 2)
            let now = F.t0.addingTimeInterval(TimeInterval(step * 5))
            #expect(await leaseEventually {
                await grantor.entry(lease.id)?.lastHeardAt == now
            }, "the borrower's keepalive at +\(step * 5) s")
        }
        #expect(await grantor.entry(lease.id)?.state == .active)
        #expect(await borrower.heldLeases().map(\.id) == [lease.id])

        // The borrower goes away: 15 s of silence orphans the lease, 120 s more reaps it.
        await borrower.stop()
        await mesh.advance(by: 15, armed: 1)
        #expect(await leaseEventually {
            if case .orphaned = await grantor.entry(lease.id)?.state { return true }
            return false
        })
        #expect(mesh.serving.released.isEmpty)
        await mesh.advance(by: 120, armed: 1)
        #expect(await leaseEventually { await grantor.entry(lease.id) == nil })
        #expect(mesh.serving.released.map(\.id) == [hold.id])
        _ = events
    }

    @Test("A silent grantor is suspected after 15 s; the relay reporting it absent loses the lease")
    func silentGrantorIsLost() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let probes = LeaseProbeLog()
        let borrower = mesh.borrower(over: client, probe: { grantor in
            await probes.record(grantor)
            return .hostAbsent
        })
        let grantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)

        // The grantor stops speaking (its service is gone; the connection stays up).
        await grantor.stop()
        await mesh.advance(by: 15, armed: 1)
        var iterator = events.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .lost(lease, .grantorUnreachable))
        #expect(await probes.grantors == [F.grantorID])
        #expect(await borrower.heldLeases().isEmpty)
        #expect(borrower.stamps.grantorIDs(for: F.session).isEmpty)
        await borrower.stop()
    }

    // MARK: - Helpers

    /// How a view ended: nil for a normal finish or a dropped connection.
    static func closeReason(_ view: LiveView) async -> LiveViewCloseReason? {
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            await view.close()
        }
        defer { watchdog.cancel() }
        do {
            for try await _ in view.frames {}
            return nil
        } catch let terminated as LiveViewTerminated {
            return terminated.reason
        } catch {
            return nil
        }
    }
}

actor LeaseProbeLog {
    private(set) var grantors: [String] = []
    func record(_ grantor: String) { grantors.append(grantor) }
}
