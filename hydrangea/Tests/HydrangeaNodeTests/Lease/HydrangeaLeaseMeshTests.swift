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

    // MARK: - Routing

    // MARK: - Timers on virtual time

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

