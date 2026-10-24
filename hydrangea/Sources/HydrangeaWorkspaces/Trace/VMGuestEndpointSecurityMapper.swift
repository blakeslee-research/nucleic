import Foundation
import HydrangeaProtocol

/// Maps one macOS guest's Endpoint Security drains onto `HydrangeaTraceObservation`
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6). A pure value, one per VM; the pump keeps it under
/// its lock.
///
/// - **Records.** Each drain becomes one `kernel` observation under the VM's environment id
///   (`mac-vm:<name>`, the shell feed's and the engine's) and the generation `es:<bootID>`, so the
///   records can collide neither with the engine's `engine:*` ones nor with another boot's. Each
///   record names subject 0 and no cgroup (a guest without a gate has no subject), verdict
///   `observed`, and in `sessions` every member, sorted, so the node's shared-subject path downgrades
///   a VM more than one session touched. The guest's `seq` and cumulative `dropped` ride unchanged:
///   the node de-duplicates on the generation and sequence, and turns a `dropped` jump into a
///   `kernelRing` gap in every member.
/// - **Rename.** A rename is two records with the guest's `seq`: `rename` on the source and `create`
///   on the destination, so scope classification sees both paths. A link's or symlink's `to` is what
///   it points at, not a write, and is left out.
/// - **Coverage.** The capability's verdict, as one `environment` per member each time it changes,
///   with the roots the host supplied for that member. A member that joins later gets the current
///   one. Losing the facets is also a `loss(kernel, kernelRing)` in every member: what the guest saw
///   between the last drain and the loss is gone.
/// - **Boots.** A drain under a new `bootID` restarts the resume point: the guest's sequence began
///   again, so an `afterSeq` from the old boot would skip the new boot's first events.
///
/// Members are what attribution rests on: an ES event names no session, so it is charged to every
/// session the engine has reported an exec for in the VM (§2.4).
public struct VMGuestEndpointSecurityMapper: Sendable {
    /// The prefix the macOS VM engine's observations name a VM with.
    public static let environmentPrefix = "mac-vm:"
    /// The namespace ES records occupy in the trace's `generation` field.
    public static let generationPrefix = "es:"

    /// What the mapper has handled, for a readout.
    public struct Counters: Sendable, Equatable {
        public var drains: UInt64 = 0
        public var records: UInt64 = 0
        /// Lines the decoder set aside (unknown kinds, malformed, partial).
        public var skipped: UInt64 = 0
        public var bootChanges: UInt64 = 0
    }

    /// The VM's own name, without the prefix.
    public let vm: String
    public let capability: VMGuestEndpointSecurityCapability
    /// False for an image without the shell.
    public let hasShell: Bool
    public private(set) var counters = Counters()
    /// The latest verdict; nil until the first status is applied.
    public private(set) var evaluation: VMGuestEndpointSecurityCapability.Evaluation?
    /// The boot the resume point belongs to.
    public private(set) var bootID: String?
    /// The `afterSeq` of the next drain.
    public private(set) var afterSeq: UInt64 = 0
    /// Set once a drain has failed; facets stay off until the VM is started again.
    public private(set) var drainFailed = false
    /// The last drain left more to take: it was truncated, or a new boot moved the resume point
    /// back. The next drain should not wait for the poll interval.
    public private(set) var drainAgain = false
    private var roots: [SessionID: [HydrangeaTraceEnvironment.Root]] = [:]
    private var lastStatus: VMGuestEndpointSecurityStatus?

    public init(vm: String, capability: VMGuestEndpointSecurityCapability, hasShell: Bool = true) {
        self.vm = vm
        self.capability = capability
        self.hasShell = hasShell
    }

    /// `mac-vm:<name>`.
    public var environmentID: String { Self.environmentPrefix + vm }

    public var environmentRef: HydrangeaTraceEnvironmentRef {
        HydrangeaTraceEnvironmentRef(.macVM, id: environmentID)
    }

    /// `es:<bootID>`; empty (no generation) for a reply that named no boot.
    public static func generation(bootID: String?) -> String {
        bootID.map { generationPrefix + $0 } ?? ""
    }

    public var facetsOn: Bool { evaluation?.facetsOn ?? false }

    /// The members, sorted: the order every record's `sessions` carries.
    public var members: [SessionID] { roots.keys.sorted { $0.rawValue < $1.rawValue } }

    // MARK: Members

    /// `session` ran in the VM. A new member gets the current `environment` (none before the first
    /// status); a known one only has its roots replaced.
    public mutating func addMember(
        _ session: SessionID, roots memberRoots: [HydrangeaTraceEnvironment.Root], atMs: UInt64
    ) -> [HydrangeaTraceObservation] {
        let isNew = roots[session] == nil
        roots[session] = memberRoots
        guard isNew, let evaluation else { return [] }
        return [environment(for: session, evaluation, atMs: atMs)]
    }

    // MARK: Status

    /// The agent's status, from its `ping`; nil when there is no source or the agent was
    /// unreachable. Emits on a change of verdict only.
    public mutating func apply(
        status: VMGuestEndpointSecurityStatus?, atMs: UInt64
    ) -> [HydrangeaTraceObservation] {
        lastStatus = status
        return transition(
            to: capability.evaluate(status, hasShell: hasShell, drainHealthy: !drainFailed),
            atMs: atMs)
    }

    /// An `es-events` poll failed: the drain is no longer healthy, so the facets go off with a gap.
    public mutating func failDrain(atMs: UInt64) -> [HydrangeaTraceObservation] {
        drainFailed = true
        return transition(
            to: capability.evaluate(lastStatus, hasShell: hasShell, drainHealthy: false),
            atMs: atMs)
    }

    // MARK: Drains

    /// One decoded drain. The status it carries is applied too: a verdict that turns on goes out
    /// ahead of the records, one that turns off after them (they were seen while it was on).
    public mutating func ingest(
        _ drain: VMGuestEndpointSecurityDrain, atMs: UInt64
    ) -> [HydrangeaTraceObservation] {
        counters.drains += 1
        counters.skipped += UInt64(drain.skipped.total)
        lastStatus = drain.status
        let next = capability.evaluate(drain.status, hasShell: hasShell, drainHealthy: !drainFailed)

        if drain.bootID != bootID {
            if bootID != nil { counters.bootChanges += 1 }
            // The request's `afterSeq` was the old boot's: anything at or below it in the new boot
            // was never sent. Start the new boot over; the node drops what is sent twice.
            let rewind = afterSeq > 0
            bootID = drain.bootID
            afterSeq = rewind ? 0 : (drain.highestSeq ?? 0)
            drainAgain = rewind || drain.truncated
        } else {
            if let highest = drain.highestSeq, highest > afterSeq { afterSeq = highest }
            drainAgain = drain.truncated
        }

        var out: [HydrangeaTraceObservation] = []
        if next.facetsOn { out += transition(to: next, atMs: atMs) }
        let records = drain.records.flatMap(kernelRecords)
        if !records.isEmpty {
            counters.records += UInt64(records.count)
            out.append(.kernel(
                container: environmentID, generation: Self.generation(bootID: drain.bootID),
                records: records, atMs: atMs))
        }
        if !next.facetsOn { out += transition(to: next, atMs: atMs) }
        return out
    }

    /// The kernel records of one ES record: two for a rename that names its destination.
    public func kernelRecords(_ record: VMGuestEndpointSecurityRecord) -> [HydrangeaTraceKernelRecord] {
        let sessions = members
        func make(type: HydrangeaTraceKernelRecord.RecordType, aux: UInt32, path: String)
            -> HydrangeaTraceKernelRecord
        {
            HydrangeaTraceKernelRecord(
                seq: record.seq, subjectID: 0, cgroupID: nil, dropped: record.dropped,
                pid: record.pid > 0 ? UInt32(record.pid) : 0, type: .known(type),
                action: "observed", aux: aux, comm: record.comm, path: path, sessions: sessions)
        }
        switch record.type {
        case .exec:
            return [make(type: .exec, aux: 0, path: record.path)]
        case .write:
            let op = record.op ?? .openForWrite
            var out = [make(type: .write, aux: op.aux, path: record.path)]
            if op == .rename, let target = record.renameTarget, !target.isEmpty {
                out.append(make(
                    type: .write, aux: WorkspaceObservedWrite.Operation.create.aux, path: target))
            }
            return out
        }
    }

    // MARK: Environment

    private mutating func transition(
        to next: VMGuestEndpointSecurityCapability.Evaluation, atMs: UInt64
    ) -> [HydrangeaTraceObservation] {
        let previous = evaluation
        guard previous != next else { return [] }
        evaluation = next
        let sessions = members
        guard !sessions.isEmpty else { return [] }
        var out: [HydrangeaTraceObservation] = []
        if previous?.facetsOn == true, !next.facetsOn {
            // The count is not known: what the guest saw since the last drain is simply gone.
            out.append(.loss(
                sessionIDs: sessions, source: .kernel, reason: .kernelRing, count: 0, atMs: atMs))
        }
        for session in sessions {
            out.append(environment(for: session, next, atMs: atMs))
        }
        return out
    }

    private func environment(
        for session: SessionID, _ evaluation: VMGuestEndpointSecurityCapability.Evaluation,
        atMs: UInt64
    ) -> HydrangeaTraceObservation {
        .environment(
            sessionID: session,
            environment: HydrangeaTraceEnvironment(
                environment: environmentRef, coverage: evaluation.coverage, gate: evaluation.gate,
                roots: roots[session] ?? []),
            atMs: atMs)
    }
}
