import Foundation
import HydrangeaProtocol

/// The engine's end of the observation seam (C1 plan §6 E1): an engine owns one, hands it the sink
/// from `setObservationSink`, and calls the hooks at its exec and stop paths. Cheap with no sink
/// installed, and never blocks or throws: observation must not change what the engine does.
///
/// A sink installed while the trace is off still receives every observation, and counts it as
/// ignored (``WorkspaceTraceSink/readout``), so a switched-off trace reads as disabled rather than
/// as nothing.
public final class WorkspaceEngineObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (any WorkspaceObservationSink)?
    private var mapper: WorkspaceObservationMapper
    private let environmentKind: HydrangeaTraceEnvironmentRef.Kind
    private let namePrefix: String
    private let nowMs: @Sendable () -> UInt64

    /// `environmentKind` and `namePrefix`: how the engine's workspaces are named in the trace (see
    /// ``WorkspaceObservationMapper``). The defaults suit a container engine.
    public init(
        environmentKind: HydrangeaTraceEnvironmentRef.Kind = .container, namePrefix: String = "",
        nowMs: @escaping @Sendable () -> UInt64 = WorkspaceEngineObserver.wallClockMs
    ) {
        self.environmentKind = environmentKind
        self.namePrefix = namePrefix
        self.nowMs = nowMs
        mapper = WorkspaceObservationMapper(environmentKind: environmentKind, namePrefix: namePrefix)
    }

    public static let wallClockMs: @Sendable () -> UInt64 = {
        UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    }

    /// Install (or with `nil`, remove) the sink. A change of sink takes the mapper's per-container
    /// state with it, so a later one starts clean.
    public func setSink(_ sink: (any WorkspaceObservationSink)?) {
        lock.withLock {
            self.sink = sink
            mapper = WorkspaceObservationMapper(
                environmentKind: environmentKind, namePrefix: namePrefix)
        }
    }

    public var hasSink: Bool { lock.withLock { sink != nil } }

    /// What the mapper has held back.
    public var counters: WorkspaceObservationMapper.Counters { lock.withLock { mapper.counters } }

    // MARK: Hooks

    /// An exec started in `container`. A maintenance exec (no `attribution`) is never reported.
    /// `kernelReports`: the guest's gate reports this exec itself.
    public func execStarted(
        container: String, generation: UInt64?, execID: String, exec: WorkspaceExec, pid: Int32?,
        kernelReports: Bool
    ) {
        guard let attribution = exec.attribution else { return }
        report(.execStarted(WorkspaceObservedExec(
            container: container, generation: generation, execID: execID,
            sessionID: attribution.sessionID, argv: exec.argv, pid: pid,
            agentRuntime: attribution.spawnAttemptID != nil, kernelReports: kernelReports,
            atMs: nowMs())))
    }

    /// The container's instance stopped.
    public func containerStopped(container: String, generation: UInt64?) {
        report(.containerStopped(container: container, generation: generation, atMs: nowMs()))
    }

    /// Any observation, for an engine that sees writes, connects or its own loss.
    public func report(_ observation: WorkspaceEngineObservation) {
        let (target, mapped): ((any WorkspaceObservationSink)?, [HydrangeaTraceObservation]) =
            lock.withLock {
                guard let sink else { return (nil, []) }
                return (sink, mapper.map(observation))
            }
        guard let target else { return }
        for item in mapped { target.observe(item) }
    }
}
