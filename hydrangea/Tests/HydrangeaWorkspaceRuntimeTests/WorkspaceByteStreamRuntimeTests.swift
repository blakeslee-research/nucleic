import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

private let session = SessionID(rawValue: "c5-bytes")

/// A byte-native remote command that also carries a completion note, as the borrower's handle does.
private final class ByteHandle: WorkspaceExecCompletionNoting, @unchecked Sendable {
    let stdoutBytes: AsyncThrowingStream<Data, Error>
    private let view: ProcessLineAdapter
    private let out: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var raw = Data()

    init() {
        (stdoutBytes, out) = AsyncThrowingStream<Data, Error>.makeStream()
        view = ProcessLineAdapter(stdoutBytes)
    }

    var hasByteStreams: Bool { true }
    var stdoutLines: AsyncThrowingStream<Data, Error> { view.lines }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrBytes: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { -1 }
    var completionNote: WorkspaceExecCompletionNote? { .writeBackPending(host: "grantor") }
    var stdin: Data { lock.withLock { raw } }
    func emit(_ data: Data) { out.yield(data) }
    func end() { out.finish() }
    func writeLine(_ data: Data) throws { lock.withLock { raw.append(data); raw.append(0x0A) } }
    func writeBytes(_ data: Data) throws { lock.withLock { raw.append(data) } }
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 5 }
}

private actor ByteClient: WorkspaceLeaseClient {
    nonisolated let stream: AsyncStream<WorkspaceLeaseClientEvent>
    let handle = ByteHandle()
    init() { (stream, _) = AsyncStream.makeStream() }
    func offer(_ offer: WorkspaceLeaseOffer, to grantorDeviceID: String) async throws -> MeshWorkspaceLease {
        .init(local: .init(id: offer.leaseID,
            workspace: .init(name: "leased", workspaceClass: .linuxVM), physicalName: "remote",
            generation: 1, owner: offer.sessionID, ownerGeneration: offer.ownerGeneration,
            acquiredAt: Date()), grantorDeviceID: grantorDeviceID, borrowerDeviceID: "owner",
            grantorEpoch: "boot", architecture: "arm64", grantedAt: Date())
    }
    func exec(_ request: LeaseExecRequest) async throws -> any ProcessHandle { handle }
    func release(_ leaseID: UUID) async {}
    nonisolated func events() -> AsyncStream<WorkspaceLeaseClientEvent> { stream }
}

/// C5 §8.19 at the runtime seam: the remote provider hands the borrower's byte-native handle to its
/// caller as it is, and the completion note and the line port keep working over it.
@Suite struct WorkspaceByteStreamRuntimeTests {
    @Test func theRemoteHandleKeepsBothPortsAndTheCompletionNote() async throws {
        let client = ByteClient()
        let remote = MeshWorkspaceExecProvider(client: client, offer: { _, owner, generation in
            .init(leaseID: UUID(), sessionID: owner, ownerGeneration: generation,
                  spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "leased"))
        }, candidates: { _ in ["grantor"] }, laneCursor: { _ in nil })
        let vm = VMSpec(name: "leased", guestOS: .linux, cpus: 2, memoryGiB: 2,
                        workdir: "/owner/work", idleTimeout: 60, guestUser: "agent")
        let lease = try await remote.acquire(.vm(vm), for: session, ownerGeneration: 1, kind: .run)
        let handle = try await remote.exec(.init(argv: ["cat"], workdir: "/owner/work"), in: lease)

        #expect(handle.hasByteStreams)
        try handle.writeBytes(Data("no newline".utf8))
        try handle.writeLine(Data("x".utf8))
        #expect(client.handle.stdin == Data("no newline".utf8) + Data("x\n".utf8))

        client.handle.emit(Data("a\r\nb\u{0}".utf8))
        client.handle.end()
        var lines: [Data] = []
        for try await line in handle.stdoutLines { lines.append(line) }
        #expect(lines == [Data("a\r".utf8), Data("b\u{0}".utf8)], "the line adapter is unchanged for current callers")

        #expect(await WorkspaceCommandCompletion.wait(for: handle) ==
            WorkspaceCommandCompletion(exitCode: 5, note: .writeBackPending(host: "grantor")))
    }
}
