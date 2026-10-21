import Foundation
import HydrangeaWorkspaceRuntime
import Testing

@testable import NucleicCore

/// The borrower side of cross-host workspace leases in the app (C5 P10;
/// hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.15): a session's `linux_container exec` is routed
/// onto a leased workspace through the SDK's `MeshWorkspaceExecProvider` when the app says it
/// should not run here, falls back to running here when nothing would take the lease, and its
/// completion note says what the write-back parked.
@Suite("Leased workspaces (app composition)")
struct NucleicLeasedWorkspacesTests {
    private let session = SessionID(rawValue: "c5-app")

    private func container() -> ContainerSpec {
        ContainerSpec(
            name: "scratch-1", image: "base", mounts: [], workdir: "/work", env: [:],
            idleTimeout: 60, agentHomeStaging: "", agentHomeWritable: "", cpus: 2, memoryGiB: 2,
            role: .scratchContainer)
    }

    private func exec() -> LeasedContainerExec {
        LeasedContainerExec(
            session: session, logicalName: "scratch-1", spec: container(), workdir: "/work",
            argv: ["bash", "-lc", "make"])
    }

    private final class Process: ProcessHandle, @unchecked Sendable {
        var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var processID: Int32 { -1 }
        func writeLine(_ data: Data) throws {}
        func closeStdin() {}
        func sendSignal(_ sig: Int32) {}
        func wait() async -> Int32 { 0 }
    }

    private actor Grantors: WorkspaceLeaseClient {
        nonisolated let stream: AsyncStream<WorkspaceLeaseClientEvent>
        var offers: [String] = []
        var commands: [LeaseExecRequest] = []
        var released: [UUID] = []
        let refuseAll: Bool

        init(refuseAll: Bool = false) {
            self.refuseAll = refuseAll
            (stream, _) = AsyncStream.makeStream()
        }

        func offer(_ offer: WorkspaceLeaseOffer, to grantor: String) async throws -> MeshWorkspaceLease {
            offers.append(grantor)
            if refuseAll { throw WorkspaceLeaseRefusalError(.capacity) }
            return MeshWorkspaceLease(
                local: WorkspaceLease(
                    id: offer.leaseID,
                    workspace: .init(name: offer.spec.logicalName, workspaceClass: .scratchContainer),
                    physicalName: "remote", generation: 1, owner: offer.sessionID,
                    ownerGeneration: offer.ownerGeneration, acquiredAt: Date()),
                grantorDeviceID: grantor, borrowerDeviceID: "owner", grantorEpoch: "boot",
                architecture: "arm64", grantedAt: Date())
        }
        func exec(_ request: LeaseExecRequest) async throws -> any ProcessHandle {
            commands.append(request)
            return Process()
        }
        func release(_ leaseID: UUID) async { released.append(leaseID) }
        nonisolated func events() -> AsyncStream<WorkspaceLeaseClientEvent> { stream }
    }

    private func leased(
        _ client: Grantors, shouldLease: @escaping @Sendable (LeasedContainerExec) async -> Bool = { _ in true }
    ) -> NucleicLeasedWorkspaces {
        let leased = NucleicLeasedWorkspaces()
        leased.configure(.init(
            client: { client },
            offer: { spec, session, generation in
                WorkspaceLeaseOffer(
                    leaseID: UUID(), sessionID: session, ownerGeneration: generation,
                    spec: WorkspaceLeaseSpec(
                        workspaceClass: spec.workspaceClass.rawValue, architectures: ["arm64"],
                        logicalName: "scratch-1"))
            },
            candidates: { _ in ["desk-mac", "studio"] },
            laneCursor: { _ in 9 },
            ownerGeneration: { _ in 4 },
            shouldLease: shouldLease))
        return leased
    }

    @Test("an unconfigured router routes nothing: the command runs here")
    func unconfiguredRoutesNothing() async throws {
        #expect(try await NucleicLeasedWorkspaces().route(exec()) == nil)
    }

    @Test("a command the app says to lease goes to the first candidate on the session's lane cursor, and a second reuses the lease")
    func routesToTheGrantor() async throws {
        let client = Grantors()
        let leased = leased(client)
        let first = try await leased.route(exec())
        #expect(first != nil)
        _ = try await leased.route(exec())
        #expect(await client.offers == ["desk-mac"], "one lease serves both commands")
        let commands = await client.commands
        #expect(commands.count == 2)
        #expect(commands.allSatisfy { $0.laneOpSeq == 9 && $0.argv == ["bash", "-lc", "make"] })
        #expect(Set(commands.map(\.leaseID)).count == 1)

        // The session's end releases what it borrowed.
        await leased.end(session)
        #expect(await client.released == [commands[0].leaseID])
    }

    @Test("a command the app keeps local, or that nobody would take, runs here")
    func fallsBackToRunningHere() async throws {
        let stay = Grantors()
        #expect(try await leased(stay, shouldLease: { _ in false }).route(exec()) == nil)
        #expect(await stay.offers.isEmpty)

        let full = Grantors(refuseAll: true)
        #expect(try await leased(full).route(exec()) == nil)
        #expect(await full.offers == ["desk-mac", "studio"], "every candidate was asked first")
    }

    @Test("the completion note says what a command's write-back parked, and that it is pending")
    func noteRendering() {
        #expect(NucleicWorkspaceExec.completionNote(.writeBackPending(host: "Desk Mac"))
            == "Write-back pending on Desk Mac.")
        let parked = NucleicWorkspaceExec.completionNote(
            .parked(host: "Desk Mac", paths: ["a.txt"], writeBackPending: false))
        #expect(parked?.contains("parked 1 path") == true)
        #expect(parked?.contains("a.txt") == true)
        #expect(parked?.contains("pending") == false)
        let many = NucleicWorkspaceExec.completionNote(
            .parked(host: "Desk Mac", paths: (1...7).map { "f\($0).txt" }, writeBackPending: true))
        #expect(many?.contains("parked 7 paths") == true)
        #expect(many?.contains("and 2 more") == true)
        #expect(many?.hasSuffix("The rest of its write-back is pending.") == true)
        #expect(NucleicWorkspaceExec.completionNote(nil) == nil)
    }
}
