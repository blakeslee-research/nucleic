import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 §8.19 on the fake mesh: output and stdin cross the lease as the bytes the command wrote and
/// the tool wrote, with no newline split, added or joined at either end, and the offsets are byte
/// offsets through a resync and a reconnect.
@Suite("Workspace leases: byte-exact output and stdin", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseByteStreamTests {
    typealias F = LeaseNodeFixtures

    /// Bytes a line-based layer would have mangled: a NUL, CRLF, lone CRs, an empty line, and no
    /// final newline.
    private static let awkward = Data([
        0x61, 0x00, 0x62, 0x0D, 0x0A, 0x63, 0x0D, 0x0D, 0x0A, 0x0A, 0x00, 0x64, 0xFF, 0x65,
    ])

    private func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    /// Everything the stream delivers, until it ends.
    private func drain(_ stream: AsyncThrowingStream<Data, Error>) -> Task<Data, Never> {
        Task {
            var all = Data()
            do { for try await chunk in stream { all.append(chunk) } } catch {}
            return all
        }
    }

    private func started(byteStreams: Bool = true) async throws -> (mesh: LeaseTestMesh, borrower: HydrangeaLeaseBorrower, grantor: HydrangeaLeaseGrantor,
        lease: MeshWorkspaceLease, handle: any ProcessHandle, process: FakeLeaseProcess, execID: UUID)
    {
        let mesh = try await LeaseTestMesh.make(serving: FakeLeaseServing(byteStreams: byteStreams))
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let request = F.exec(lease.id)
        let handle = try await borrower.exec(request)
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        return (mesh, borrower, grantor, lease, handle, process, request.execID)
    }

    // MARK: - Output

    @Test("Output with no newline, a NUL, CRLF and an empty line arrives byte for byte on both streams")
    func outputIsByteExact() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let out = drain(run.handle.stdoutBytes)
        let err = drain(run.handle.stderrBytes)
        #expect(run.process.hasByteStreams)

        // Pieces cut mid-line and mid-CRLF.
        run.process.writeRaw(Data(Self.awkward.prefix(2)))
        run.process.writeRaw(Data(Self.awkward.dropFirst(2).prefix(3)))
        run.process.writeRaw(Data("err".utf8) + Data([0x00]), stream: .stderr)
        run.process.writeRaw(Data(Self.awkward.dropFirst(5)))
        run.process.finish(0)
        #expect(await out.value == Self.awkward)
        #expect(await err.value == Data("err".utf8) + Data([0x00]))
        #expect(await run.handle.wait() == 0)
        await run.borrower.stop()
    }

    // MARK: - Stdin

    // MARK: - Reconnect

}
