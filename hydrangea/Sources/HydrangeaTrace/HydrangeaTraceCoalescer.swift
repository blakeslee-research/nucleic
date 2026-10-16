import Foundation
import HydrangeaProtocol

/// Bounds a trace's volume (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.4): coalescing at seal
/// time, and the compaction a chain over its cap is rebased onto.
///
/// Both are pure functions over events in order; a merged event keeps the first one's `seq` and
/// `atMs`, so `(generation, seq)` order is preserved and ids stay stable.
public struct HydrangeaTraceCoalescer: Sendable {
    /// Path components that mark build output inside the worktree. A worktree write under one folds
    /// into one `aggregated` event per (step, directory, op).
    public var buildOutputComponents: [String]
    /// Compaction keeps the newest this many steps at full detail.
    public var keepNewestSteps: Int

    public init(
        buildOutputComponents: [String] = ["node_modules", ".build", "target", "dist"],
        keepNewestSteps: Int = 64
    ) {
        self.buildOutputComponents = buildOutputComponents
        self.keepNewestSteps = keepNewestSteps
    }

    // MARK: Coalescing

    /// `fileWrite` events with the same (placement, path, op, scope, verdict, environment, role)
    /// become one event whose `count` is the sum. Observed worktree writes under build output fold
    /// into their build directory. Writes in any other scope, and refusals, are only deduplicated,
    /// never aggregated. Every other kind passes through untouched.
    public func coalesce(_ events: [HydrangeaTraceEvent]) -> [HydrangeaTraceEvent] {
        var out: [HydrangeaTraceEvent] = []
        var slot: [WriteKey: Int] = [:]
        out.reserveCapacity(events.count)
        for event in events {
            guard case .fileWrite(var write) = event.body else {
                out.append(event)
                continue
            }
            if let folded = aggregatedPath(for: write, verdict: event.attribution.verdict) {
                write = HydrangeaTraceFileWrite(
                    path: folded, op: write.op, scope: write.scope, count: write.count,
                    aggregated: true)
            }
            let key = WriteKey(event: event, write: write)
            if let index = slot[key], case .fileWrite(let existing) = out[index].body {
                out[index] = out[index].with(body: .fileWrite(HydrangeaTraceFileWrite(
                    path: existing.path, op: existing.op, scope: existing.scope,
                    count: existing.count + write.count, aggregated: existing.aggregated)))
            } else {
                slot[key] = out.count
                out.append(event.with(body: .fileWrite(write)))
            }
        }
        return out
    }

    func aggregatedPath(
        for write: HydrangeaTraceFileWrite,
        verdict: HydrangeaTraceOpen<HydrangeaTraceAttribution.Verdict>?
    ) -> String? {
        guard write.scope == .worktree, verdict == nil || verdict == .observed, !write.aggregated
        else { return nil }
        let parts = write.path.split(separator: "/", omittingEmptySubsequences: false)
        // The last component is the file itself: a write *of* `dist` is not a write under it.
        guard let hit = parts.dropLast().firstIndex(where: {
            buildOutputComponents.contains(String($0))
        }) else { return nil }
        return parts[...hit].joined(separator: "/")
    }

    private struct WriteKey: Hashable {
        let turn: Int?
        let step: HydrangeaTraceStepRef
        let path: String
        let op: String
        let scope: String
        let aggregated: Bool
        let verdict: String?
        let environment: HydrangeaTraceEnvironmentRef
        let role: String?
        let subject: HydrangeaTraceSubject?

        init(event: HydrangeaTraceEvent, write: HydrangeaTraceFileWrite) {
            turn = event.attribution.turn
            step = event.attribution.step
            path = write.path
            op = write.op.rawValue
            scope = write.scope.rawValue
            aggregated = write.aggregated
            verdict = event.attribution.verdict?.rawValue
            environment = event.attribution.environment
            role = event.attribution.process?.role.rawValue
            subject = event.attribution.subject
        }
    }

    // MARK: Compaction

    public struct Compacted: Sendable, Equatable {
        public let events: [HydrangeaTraceEvent]
        public let foldedEvents: UInt64
        public let droppedPreviews: UInt64
    }

    /// Compaction (§3.4): drop every shell activity preview, then fold observed worktree writes and
    /// process execs of steps older than the newest ``keepNewestSteps`` into per-step counts. Never
    /// drops a kind ``isNeverDropped(_:)`` names.
    public func compact(_ events: [HydrangeaTraceEvent]) -> Compacted {
        var droppedPreviews: UInt64 = 0
        let previewless = events.map { event -> HydrangeaTraceEvent in
            guard case .shellActivity(let activity) = event.body,
                let payload = activity.payload, payload.preview != nil
            else { return event }
            droppedPreviews += 1
            return event.with(body: .shellActivity(activity.with(payload: payload.withoutPreview)))
        }

        let steps = Set(previewless.compactMap(Self.stepKey)).sorted()
        let kept = Set(steps.suffix(keepNewestSteps))
        var out: [HydrangeaTraceEvent] = []
        var foldSlot: [FoldKey: Int] = [:]
        var foldedEvents: UInt64 = 0
        for event in previewless {
            guard let step = Self.stepKey(event), !kept.contains(step), !Self.isNeverDropped(event)
            else {
                out.append(event)
                continue
            }
            let key: FoldKey
            switch event.body {
            case .fileWrite(let write)
            where write.scope == .worktree
                && (event.attribution.verdict == nil || event.attribution.verdict == .observed):
                key = FoldKey(step: step, kind: "fileWrite", op: write.op.rawValue)
            case .processExec:
                key = FoldKey(step: step, kind: "processExec", op: "")
            default:
                out.append(event)
                continue
            }
            guard let index = foldSlot[key] else {
                foldSlot[key] = out.count
                out.append(event)
                continue
            }
            foldedEvents += 1
            out[index] = out[index].with(body: Self.fold(out[index].body, event.body))
        }
        return Compacted(events: out, foldedEvents: foldedEvents, droppedPreviews: droppedPreviews)
    }

    /// The kinds compaction and truncation keep, always: agent steps, environments, gaps, refusals,
    /// connects, credential reads, writes outside the worktree, and any kind this build does not
    /// know (a newer writer's event is kept verbatim, never judged).
    public static func isNeverDropped(_ event: HydrangeaTraceEvent) -> Bool {
        if let verdict = event.attribution.verdict, verdict != .observed { return true }
        switch event.body {
        case .agentStep, .environment, .gap, .networkConnect, .credentialRead, .unknown:
            return true
        case .fileWrite(let write):
            return write.scope != .worktree
        case .shellCommand, .shellActivity, .processExec, .nameResolution:
            return false
        }
    }

    private struct FoldKey: Hashable {
        let step: HydrangeaTraceStepKey
        let kind: String
        let op: String
    }

    /// The (turn, step) an event belongs to for compaction: its single index, or its first overlap.
    static func stepKey(_ event: HydrangeaTraceEvent) -> HydrangeaTraceStepKey? {
        guard let turn = event.attribution.turn,
            let index = event.attribution.step.index ?? event.attribution.step.overlaps?.first
        else { return nil }
        return HydrangeaTraceStepKey(turn: turn, index: index)
    }

    private static func fold(
        _ into: HydrangeaTraceBody, _ next: HydrangeaTraceBody
    ) -> HydrangeaTraceBody {
        switch (into, next) {
        case (.fileWrite(let a), .fileWrite(let b)):
            return .fileWrite(HydrangeaTraceFileWrite(
                path: commonDirectory(a.path, b.path), op: a.op, scope: a.scope,
                count: a.count + b.count, aggregated: true))
        case (.processExec(let a), .processExec(let b)):
            return .processExec(HydrangeaTraceProcessExec(
                path: a.path == b.path ? a.path : commonDirectory(a.path, b.path),
                comm: a.comm == b.comm ? a.comm : "", pid: a.pid,
                count: (a.count ?? 1) + (b.count ?? 1)))
        default:
            return into
        }
    }

    /// The longest common directory of two absolute paths, componentwise.
    static func commonDirectory(_ a: String, _ b: String) -> String {
        if a == b { return a }
        let left = a.split(separator: "/", omittingEmptySubsequences: true)
        let right = b.split(separator: "/", omittingEmptySubsequences: true)
        var shared: [Substring] = []
        for (x, y) in zip(left.dropLast(), right.dropLast()) {
            guard x == y else { break }
            shared.append(x)
        }
        return "/" + shared.joined(separator: "/")
    }
}
