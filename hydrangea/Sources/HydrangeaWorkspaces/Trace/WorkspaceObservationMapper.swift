import Foundation
import HydrangeaProtocol

/// Maps ``WorkspaceEngineObservation`` onto `HydrangeaTraceObservation` (C1 plan §6 E1).
///
/// - An attributed exec, write or connect becomes a `kernel` observation holding one record of the
///   matching type, filed under the exec's session. The records are positive evidence only: the
///   engine's own view proves that something happened, never that nothing else did, so no mapping
///   here claims a coverage facet.
/// - They live in their own generation namespace (`engine:<generation>`) with an engine-local
///   sequence, so they can neither collide with the guest gate's records nor be taken for their
///   redelivery.
/// - An exec the guest's gate reports itself (``WorkspaceObservedExec/kernelReports``) maps to
///   nothing: the kernel's record is the evidence, and a second one would double the process.
/// - A container stop becomes an `environment` observation of coverage `none` for each session that
///   ran an exec there, since nothing in a stopped container is observed.
///
/// The mapper holds the per-container state those need (sequence numbers, member sessions), so it is
/// a value the observer keeps under its lock.
public struct WorkspaceObservationMapper: Sendable {
    /// What the mapper has held back, for the sink's readout.
    public struct Counters: Sendable, Equatable {
        public var mapped: UInt64 = 0
        /// Execs not mapped because the guest's gate reports them.
        public var suppressedKernelReported: UInt64 = 0
    }

    public private(set) var counters = Counters()
    private var sequences: [String: UInt64] = [:]
    private var members: [String: Set<SessionID>] = [:]
    private let environmentKind: HydrangeaTraceEnvironmentRef.Kind
    private let namePrefix: String

    /// `environmentKind` and `namePrefix` say how the engine's workspaces are named in the trace:
    /// a container engine uses the container's own name, the macOS VM engine its shell feed's
    /// `mac-vm:<name>`, so the two feeds agree on the environment id.
    public init(environmentKind: HydrangeaTraceEnvironmentRef.Kind = .container, namePrefix: String = "") {
        self.environmentKind = environmentKind
        self.namePrefix = namePrefix
    }

    /// The namespace engine-sourced records occupy in the trace's `generation` field.
    public static func generationKey(_ generation: UInt64?) -> String { "engine:\(generation ?? 0)" }

    public mutating func map(_ observation: WorkspaceEngineObservation) -> [HydrangeaTraceObservation] {
        let out: [HydrangeaTraceObservation]
        switch observation {
        case .execStarted(let exec):
            members[exec.container, default: []].insert(exec.sessionID)
            guard !exec.kernelReports else {
                counters.suppressedKernelReported += 1
                return []
            }
            let path = exec.argv.first ?? ""
            out = [kernel(
                container: exec.container, generation: exec.generation, atMs: exec.atMs,
                type: .exec, session: exec.sessionID, pid: exec.pid,
                comm: Self.basename(path), path: path, aux: 0)]
        case .fileWrite(let write):
            members[write.container, default: []].insert(write.sessionID)
            out = [kernel(
                container: write.container, generation: write.generation, atMs: write.atMs,
                type: .write, session: write.sessionID, pid: write.pid, comm: write.command,
                path: write.path, aux: write.operation.aux)]
        case .networkConnect(let connect):
            members[connect.container, default: []].insert(connect.sessionID)
            out = [kernel(
                container: connect.container, generation: connect.generation, atMs: connect.atMs,
                type: .connect, session: connect.sessionID, pid: connect.pid,
                comm: connect.command, path: connect.formatted,
                aux: connect.port.map(UInt32.init) ?? 0)]
        case .containerStopped(let container, let generation, let atMs):
            sequences[Self.sequenceKey(container, generation)] = nil
            let sessions = (members.removeValue(forKey: container) ?? [])
                .sorted { $0.rawValue < $1.rawValue }
            out = sessions.map { session in
                .environment(
                    sessionID: session,
                    environment: HydrangeaTraceEnvironment(
                        environment: HydrangeaTraceEnvironmentRef(
                            environmentKind, id: namePrefix + container),
                        coverage: .none, gate: "stopped"),
                    atMs: atMs)
            }
        case .loss(let sessionIDs, let count, let atMs):
            out = [.loss(
                sessionIDs: sessionIDs, source: .kernel, reason: .deliverySink, count: count,
                atMs: atMs)]
        }
        counters.mapped += UInt64(out.count)
        return out
    }

    private mutating func kernel(
        container: String, generation: UInt64?, atMs: UInt64,
        type: HydrangeaTraceKernelRecord.RecordType, session: SessionID, pid: Int32?,
        comm: String, path: String, aux: UInt32
    ) -> HydrangeaTraceObservation {
        let key = Self.sequenceKey(container, generation)
        let seq = (sequences[key] ?? 0) + 1
        sequences[key] = seq
        let record = HydrangeaTraceKernelRecord(
            seq: seq, subjectID: 0, cgroupID: nil, dropped: 0,
            pid: pid.flatMap { $0 > 0 ? UInt32($0) : nil } ?? 0, type: .known(type),
            action: "observed", aux: aux, comm: comm, path: path, sessions: [session])
        return .kernel(
            container: namePrefix + container, generation: Self.generationKey(generation), records: [record],
            atMs: atMs)
    }

    private static func sequenceKey(_ container: String, _ generation: UInt64?) -> String {
        container + "\u{1F}" + String(generation ?? 0)
    }

    private static func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
