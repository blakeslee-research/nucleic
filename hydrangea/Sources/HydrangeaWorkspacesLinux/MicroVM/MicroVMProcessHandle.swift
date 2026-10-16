#if os(Linux)
import Containerization
import Foundation
import HydrangeaWorkspaces

/// A vendored `LinuxProcess` (a guest exec with stdio over vsock) as the SDK's ``ProcessHandle``:
/// the same contract a host child satisfies, with the same line framing. The SDK twin of the Darwin
/// engine's `ContainerizedProcessHandle` (which stays in the app until that engine moves into the
/// SDK; the two then share this one).
final class MicroVMProcessHandle: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    private let process: LinuxProcess
    private let stdin: MicroVMStdin
    private let stdoutWriter: MicroVMLineWriter
    private let stderrWriter: MicroVMLineWriter
    private let exitTask: Task<Int32, Never>

    /// The guest pid, not a host one.
    var processID: Int32 { Int32(process.pid) }

    var lastActivityNanos: UInt64 { max(stdoutWriter.activityNanos, stderrWriter.activityNanos) }

    init(
        process: LinuxProcess, stdin: MicroVMStdin, stdoutWriter: MicroVMLineWriter,
        stderrWriter: MicroVMLineWriter, stdoutLines: AsyncThrowingStream<Data, Error>,
        stderrLines: AsyncThrowingStream<Data, Error>
    ) {
        self.process = process
        self.stdin = stdin
        self.stdoutWriter = stdoutWriter
        self.stderrWriter = stderrWriter
        self.stdoutLines = stdoutLines
        self.stderrLines = stderrLines
        // `wait()` returns once the guest process exited and its stdio drained; the writers are
        // closed then (the framework never closes them at EOF) and the guest exec record released.
        self.exitTask = Task {
            let status = try? await process.wait()
            try? stdoutWriter.close()
            try? stderrWriter.close()
            Task.detached { [process] in try? await process.delete() }
            return status?.exitCode ?? -1
        }
    }

    func writeLine(_ data: Data) throws { stdin.send(data) }

    func closeStdin() { stdin.finish() }

    /// The whole process group first (the agent is a session leader), then the leader.
    func sendSignal(_ sig: Int32) {
        let process = self.process
        Task {
            try? await process.killProcessGroup(Signal(rawValue: sig))
            try? await process.kill(Signal(rawValue: sig))
        }
    }

    func wait() async -> Int32 { await exitTask.value }

    func forceCloseStreams() {
        try? stdoutWriter.close()
        try? stderrWriter.close()
        Task.detached { [process] in try? await process.delete() }
    }
}

/// A stdout/stderr sink: raw guest chunks in, newline-stripped lines out.
final class MicroVMLineWriter: Containerization.Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var finished = false
    private var lastNanos = DispatchTime.now().uptimeNanoseconds
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    init(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    var activityNanos: UInt64 { lock.withLock { lastNanos } }

    func write(_ data: Data) throws {
        let lines: [Data] = lock.withLock {
            lastNanos = DispatchTime.now().uptimeNanoseconds
            pending.append(data)
            var out: [Data] = []
            while let newline = pending.firstIndex(of: 0x0A) {
                out.append(Data(pending[pending.startIndex..<newline]))
                pending = Data(pending[pending.index(after: newline)...])
            }
            return out
        }
        for line in lines { continuation.yield(line) }
    }

    func close() throws {
        let rest: Data? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { pending = Data() }
            return pending.isEmpty ? Data() : pending
        }
        guard let rest else { return }
        if !rest.isEmpty { continuation.yield(rest) }
        continuation.finish()
    }
}

/// The stdin source: each `send` is one newline-terminated line; `finish` is EOF.
final class MicroVMStdin: Containerization.ReaderStream, @unchecked Sendable {
    private let backing: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init() {
        (backing, continuation) = AsyncStream<Data>.makeStream()
    }

    func stream() -> AsyncStream<Data> { backing }

    func send(_ data: Data) {
        var framed = data
        framed.append(0x0A)
        continuation.yield(framed)
    }

    func finish() { continuation.finish() }
}

/// The kernel gate of one container VM generation (vendored patch #21:
/// `LinuxContainer.setGatePolicy(_:)` / `gateEvents(onBatch:)`), so the portable coordinator drives
/// a cloud-hypervisor guest exactly as it drives a Darwin one. The SDK twin of the Darwin engine's
/// `LinuxContainerGateTransport` (same conversions).
public struct MicroVMGateTransport: HydrangeaGateTransport {
    let container: LinuxContainer
    public let generationID: String

    public func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        let result = try await container.setGatePolicy(Self.policy(plan))
        return HydrangeaGateApplyResult(
            supported: result.supported, registeredSubjects: result.registeredSubjects, mode: result.mode)
    }

    public func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {
        try await container.gateEvents { batch in
            await onBatch(batch.map(Self.raw))
        }
    }

    static func policy(_ plan: HydrangeaGatePlan) -> GatePolicy {
        let mode: GateMode
        switch plan.mode {
        case .off: mode = .off
        case .observe: mode = .observe
        case .enforce: mode = .enforce
        }
        return GatePolicy(
            mode: mode,
            roots: plan.roots,
            rules: plan.rules.map {
                GateRule(subjectID: $0.subjectID, read: $0.read, write: $0.write, enforce: $0.enforce, path: $0.path)
            },
            bindings: plan.bindings.map {
                GateBinding(containerID: $0.containerID, execID: $0.execID, subjectID: $0.subjectID)
            })
    }

    static func raw(_ e: GateEvent) -> HydrangeaGateRawEvent {
        let kind: HydrangeaGateRawEvent.Kind
        switch e.kind {
        case .exec: kind = .exec
        case .write: kind = .write
        case .read: kind = .read
        case .connect: kind = .connect
        case .mount: kind = .mount
        case .unknown(let v): kind = .unknown(v)
        }
        let action: HydrangeaGateRawEvent.Action
        switch e.action {
        case .observed: action = .observed
        case .wouldDeny: action = .wouldDeny
        case .denied: action = .denied
        case .reported: action = .reported
        case .unknown(let v): action = .unknown(v)
        }
        return HydrangeaGateRawEvent(
            seq: e.seq, subjectID: e.subjectID, cgroupID: e.cgroupID, dropped: e.dropped,
            pid: e.pid, kind: kind, action: action, aux: e.aux, comm: e.comm, path: e.path)
    }
}
#endif
