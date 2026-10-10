import Foundation

/// Hang detection and signal escalation behind the SDK's supervision port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3.5), over ``ProcessStallMonitor`` and the launcher's ``ProcessHandle`` escalation helpers.
///
/// `supervise` builds the monitor the way the Claude backend builds it for a monitor command: a host
/// child (``ProcessHandle/supportsHostCPUSampling``) is sampled through the process table for CPU and
/// disk I/O, anything else (a guest or VM handle) falls back to output-idle alone. The container
/// resource sampler the backend adds for scratch-container execs is a workspace concern, so it is not
/// part of this port yet; that wiring moves with the platform-tool runtime in A2.
public final class NucleicProcessSupervision: HydrangeaProcessSupervisionPort, @unchecked Sendable {
    /// Set once a watch has ended, so a stall that was already in flight cannot report after `end`.
    private final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private struct Watch {
        let monitor: ProcessStallMonitor
        let ended: Ended
    }

    private let lock = NSLock()
    private var watches: [SupervisionToken: Watch] = [:]

    public init() {}

    /// Watches still registered, for diagnostics and tests.
    public var activeCount: Int { lock.withLock { watches.count } }

    public func supervise(
        _ handle: any ProcessHandle, session: SessionID, label: String, config: ProcessStallConfig,
        onStall: @escaping @Sendable (ProcessStallReport) async -> Void
    ) async -> SupervisionToken {
        let token = SupervisionToken(id: UUID().uuidString)
        let ended = Ended()
        let cpuSampler: (@Sendable () -> UInt64)?
        let ioSampler: (@Sendable () -> UInt64)?
        if handle.supportsHostCPUSampling {
            let pid = handle.processID
            cpuSampler = { hostProcessTreeCPUNanos(of: pid) }
            ioSampler = { hostProcessTreeIOBytes(of: pid) }
        } else {
            cpuSampler = nil
            ioSampler = nil
        }
        let monitor = ProcessStallMonitor(
            handle: handle, config: config, cpuSampler: cpuSampler, ioSampler: ioSampler,
            onStall: { idleSeconds in
                guard !ended.isSet else { return }
                await onStall(
                    ProcessStallReport(
                        stallID: token.id, label: label,
                        idleNanos: UInt64(max(0, idleSeconds)) * 1_000_000_000))
            },
            // A recovered process re-arms the monitor and reports again if it goes quiet for good.
            onResolve: { _ in })
        lock.withLock { watches[token] = Watch(monitor: monitor, ended: ended) }
        monitor.start()
        // The monitor stops itself when the process exits; drop its registration with it so a
        // caller that never calls `end` does not leak the entry.
        Task { [weak self] in
            _ = await handle.wait()
            self?.forget(token)
        }
        return token
    }

    public func end(_ token: SupervisionToken) async {
        guard let watch = forget(token) else { return }
        watch.ended.set()
        watch.monitor.cancel()
    }

    public func terminate(_ handle: any ProcessHandle, tree: Bool, graceNanos: UInt64) async {
        if tree {
            await handle.terminateTree(graceNanos: graceNanos)
        } else {
            await handle.terminate(graceNanos: graceNanos)
        }
    }

    public func interruptThenKill(_ handle: any ProcessHandle, graceNanos: UInt64) async {
        handle.interruptThenKill(graceNanos: graceNanos)
    }

    @discardableResult
    private func forget(_ token: SupervisionToken) -> Watch? {
        lock.withLock { watches.removeValue(forKey: token) }
    }
}
