import SwiftUI
import NucleicCore

/// Lists the Orchestra workers this chat spawned via the `nucleic_worker`
/// MCP tool. These are ordinary sessions kept out of the sidebar (`SessionSummary.isWorker`)
/// and surfaced here instead, treated as subsessions of their parent chat: each row opens the
/// worker in the detail view, and each row's chevron expands in place to the detail that doesn't
/// fit on one line — what it's doing, how long it's been at it, what it has changed. Reads
/// straight off the observable store, so it fills in and updates status live as workers spawn
/// and finish.
struct WorkersPanel: View {
    let session: Session?
    @Environment(AppStore.self) private var store

    /// Which worker rows are expanded. Keyed by session id rather than index so the open row
    /// stays open as workers spawn above and below it.
    @State private var expanded: Set<SessionID> = []

    /// Whose workers this panel lists: the open chat's, or — when the open chat is itself a worker
    /// — its whole lineage, so drilling into a worker keeps the fan-out (and its siblings) in
    /// view instead of emptying the panel out. Mirrors `AppStore.workerAnchor(for:)`, which the
    /// auto-hide driver asks the same question of.
    private var anchor: SessionID? {
        guard let session else { return nil }
        return session.rootSpawnedBySessionID ?? session.spawnedBySessionID ?? session.id
    }

    private var workers: [SessionSummary] {
        guard let anchor else { return [] }
        return store.workerSummaries(for: anchor)
    }

    private var groups: [WorkerPanelGroup] { WorkerPanelGroup.arrange(workers) }

    /// The chat that owns this fan-out, when the open session is one of its workers. Every *other*
    /// session in the lineage is a row in the list below; the chat at its root is the one thing the
    /// list can't take you to, which is what the bar at the top is for.
    private var parentChat: SessionSummary? {
        guard let session, session.spawnedBySessionID != nil, let anchor, anchor != session.id
        else { return nil }
        return store.summaries.first { $0.id == anchor }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let parentChat {
                backBar(to: parentChat)
                Divider()
            }
            content
        }
    }

    @ViewBuilder private var content: some View {
        if session == nil {
            placeholder("No chat open", systemImage: "person.2")
        } else if workers.isEmpty {
            placeholder("No workers yet", systemImage: "person.2")
        } else {
            let workers = self.workers
            let progress = WorkerProgress(workers, queued: store.orchestraQueuedWorkers)
            VStack(spacing: 0) {
                tally(progress)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                            groupView(group)
                            if index < groups.count - 1 { Divider() }
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func groupView(_ group: WorkerPanelGroup) -> some View {
        switch group {
        case .worker(let worker):
            workerRow(worker, waitingOn: nil)
        case .batch(_, let name, let purpose, let workers):
            batchGroup(name: name, purpose: purpose, workers: workers)
        case .sequence(_, let name, let purpose, let workers):
            sequenceGroup(name: name, purpose: purpose, workers: workers)
        }
    }

    private func workerRow(_ sub: SessionSummary, waitingOn: String?) -> some View {
        WorkerPanelRow(
            summary: sub,
            activity: store.activity(for: sub.id),
            isSelected: store.openSessionID == sub.id && store.openHostID == sub.hostID,
            isExpanded: expanded.contains(sub.id),
            parentTitle: parentTitle(of: sub),
            waitingOnTitle: waitingOn,
            toggle: { toggle(sub.id) },
            open: { store.openSession(sub) })
    }

    /// An independent plan batch is the unit the supervisor can wait on and act upon. Keep its
    /// workers together even when later plan submissions interleave them in creation-time order.
    private func batchGroup(
        name: String, purpose: String?, workers: [SessionSummary]
    ) -> some View {
        let done = workers.filter {
            if case .done = state(of: $0) { return true }
            return false
        }.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "rectangle.3.group.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.orchestra)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryText)
                        .lineLimit(1)
                    if let purpose, !purpose.isEmpty {
                        Text(purpose)
                            .font(.caption)
                            .foregroundStyle(AppTheme.softTextDim)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Text("\(done)/\(workers.count) done")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AppTheme.softText)
            }
            .padding(.horizontal, 9)
            .padding(.top, 7)
            .padding(.bottom, 3)

            ForEach(Array(workers.enumerated()), id: \.element.id) { index, worker in
                workerRow(worker, waitingOn: nil)
                    // Recess the whole session row (status dot, title/status, live line, and
                    // disclosure control) so it reads as a child of the batch heading above.
                    .padding(.leading, 14)
                if index < workers.count - 1 { Divider().padding(.leading, 23) }
            }
        }
    }

    /// A sequence reads as one connected unit instead of a coincidental run of rows: the header
    /// names the chain and its progress, and a numbered vertical rail makes dependency order clear
    /// without turning the narrow panel into a node graph.
    private func sequenceGroup(
        name: String, purpose: String?, workers: [SessionSummary]
    ) -> some View {
        // Settled, not "not running": a step still queued behind its predecessor has neither run
        // nor reported, so counting it as a completed step overstated the chain's progress.
        let settled = workers.filter { state(of: $0).isSettled }.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "link")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.orchestra)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryText)
                        .lineLimit(1)
                    if let purpose, !purpose.isEmpty {
                        Text(purpose)
                            .font(.caption2)
                            .foregroundStyle(AppTheme.softTextDim)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Text("\(settled)/\(workers.count) steps")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AppTheme.softText)
            }
            .padding(.horizontal, 9)
            .padding(.top, 7)
            .padding(.bottom, 3)

            ForEach(Array(workers.enumerated()), id: \.element.id) { index, worker in
                HStack(alignment: .top, spacing: 0) {
                    sequenceRail(
                        step: worker.orchestraSequence?.step ?? index + 1,
                        state: state(of: worker),
                        isFirst: index == 0, isLast: index == workers.count - 1)
                    workerRow(worker, waitingOn: waitingOnTitle(for: worker, in: workers))
                }
                if index < workers.count - 1 {
                    Divider().padding(.leading, 31)
                }
            }
        }
    }

    /// A worker's state, with the store's answer to whether its turn has actually started — a
    /// prepared step and a cap-parked spawn both carry a `.running` session status they never
    /// earned, so the queued set is what tells them apart from real work.
    private func state(of worker: SessionSummary) -> WorkerRunState {
        WorkerRunState(summary: worker, isQueued: store.orchestraQueuedWorkers.contains(worker.id))
    }

    private func waitingOnTitle(
        for worker: SessionSummary, in sequence: [SessionSummary]
    ) -> String? {
        // Neither end has reported: this step is still gated, and its predecessor is whatever it
        // is gated on — running, or itself queued further back up the chain.
        guard !state(of: worker).isSettled,
            let dependency = worker.orchestraSequence?.dependsOnWorkerID,
            let predecessor = sequence.first(where: { $0.id == dependency }),
            !state(of: predecessor).isSettled
        else { return nil }
        return predecessor.title
    }

    private func sequenceRail(
        step: Int, state: WorkerRunState, isFirst: Bool, isLast: Bool
    ) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(isFirst ? Color.clear : AppTheme.orchestra.opacity(0.35))
                .frame(width: 1, height: 10)
            ZStack {
                Circle()
                    .fill(AppTheme.orchestra.opacity(state.isSettled ? 0.28 : 0.16))
                    .overlay(Circle().strokeBorder(AppTheme.orchestra.opacity(0.55), lineWidth: 1))
                Text("\(step)")
                    .font(.system(size: 8, weight: .bold, design: .rounded))
                    .foregroundStyle(AppTheme.orchestra)
            }
            .frame(width: 18, height: 18)
            Rectangle()
                .fill(isLast ? Color.clear : AppTheme.orchestra.opacity(0.35))
                .frame(width: 1)
                .frame(maxHeight: .infinity)
        }
        .frame(width: 31)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sequence step \(step)")
    }

    /// Out of a worker and back to the chat that dispatched it. The detail view's header carries the
    /// same escape, but while you're switching between siblings your attention is in this panel —
    /// and the panel is where the whole lineage is, so the way out belongs at the top of it.
    private func backBar(to parent: SessionSummary) -> some View {
        Button { store.openSession(parent) } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.backward")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.orchestra)
                Text(parent.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.softText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Back to “\(parent.title)”")
        .accessibilityLabel("Back to parent chat")
    }

    /// The panel's one-line progress line — the same counts the composer's working bar shows,
    /// so the two never disagree about how the fan-out is going.
    private func tally(_ progress: WorkerProgress) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "person.2.fill")
                .font(.caption2)
                .foregroundStyle(progress.isActive ? AppTheme.orchestra : AppTheme.softText)
            Text(progress.summary)
                .font(.caption)
                .foregroundStyle(AppTheme.softText)
            if progress.blocked > 0 {
                Text("· \(progress.blocked) need\(progress.blocked == 1 ? "s" : "") you")
                    .font(.caption)
                    .foregroundStyle(AppTheme.orchestra)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// The title of the session that spawned `summary`, but only when that's *another worker* —
    /// naming the chat you're already looking at on every row would be noise. Non-nil is what
    /// makes a nested worker (one a worker spawned in turn) legible in a flat list.
    private func parentTitle(of summary: SessionSummary) -> String? {
        guard let parent = summary.spawnedBySessionID, parent != anchor else { return nil }
        return store.summaries.first { $0.id == parent }?.title
    }

    private func toggle(_ id: SessionID) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    private func placeholder(_ text: String, systemImage: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage).font(.largeTitle).foregroundStyle(.tertiary)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Stable display grouping for the Workers panel. Batch and sequence workers may be interleaved
/// with other workers in creation-time order (several plans can be submitted over a chat's life),
/// so group by durable placement ids rather than relying on adjacency.
enum WorkerPanelGroup: Identifiable {
    case worker(SessionSummary)
    case batch(
        id: String, name: String, purpose: String?, workers: [SessionSummary])
    case sequence(
        id: String, name: String, purpose: String?, workers: [SessionSummary])

    var id: String {
        switch self {
        case .worker(let worker): "worker-\(worker.id.rawValue)"
        case .batch(let id, _, _, _): "batch-\(id)"
        case .sequence(let id, _, _, _): "sequence-\(id)"
        }
    }

    static func arrange(_ workers: [SessionSummary]) -> [WorkerPanelGroup] {
        var seenSequences: Set<String> = []
        var seenBatches: Set<String> = []
        var result: [WorkerPanelGroup] = []
        for worker in workers {
            if let placement = worker.orchestraSequence {
                guard seenSequences.insert(placement.id).inserted else { continue }
                let steps = workers
                    .filter { $0.orchestraSequence?.id == placement.id }
                    .sorted {
                        let lhs = $0.orchestraSequence?.step ?? .max
                        let rhs = $1.orchestraSequence?.step ?? .max
                        if lhs != rhs { return lhs < rhs }
                        return $0.createdAt < $1.createdAt
                    }
                result.append(
                    .sequence(
                        id: placement.id, name: placement.name, purpose: placement.purpose,
                        workers: steps))
                continue
            }
            if let placement = worker.orchestraBatch {
                guard seenBatches.insert(placement.id).inserted else { continue }
                let members = workers
                    .filter { $0.orchestraBatch?.id == placement.id }
                    .sorted { $0.createdAt < $1.createdAt }
                result.append(
                    .batch(
                        id: placement.id, name: placement.name, purpose: placement.purpose,
                        workers: members))
                continue
            }
            result.append(.worker(worker))
        }
        return result
    }
}

/// One worker in the panel: the shared sidebar row (so a worker reads like any other chat),
/// a disclosure chevron, and — when open — the detail a one-line row can't carry.
private struct WorkerPanelRow: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    @AppStorage(TranscriptDisplay.showLockEventsKey) private var showLockEvents = true
    @State private var lockEvents: [NoteLock] = []
    let summary: SessionSummary
    /// What this worker is doing right now, if it's mid-turn — the whole point of the row's
    /// second line. Nil between turns and for a finished worker.
    let activity: SessionActivity?
    let isSelected: Bool
    let isExpanded: Bool
    /// The spawning worker's title, for a nested worker. Nil when the parent is the chat whose
    /// panel this is.
    let parentTitle: String?
    /// Non-nil while this prepared sequence step is gated on its predecessor's report.
    let waitingOnTitle: String?
    let toggle: () -> Void
    let open: () -> Void

    private var state: WorkerRunState {
        WorkerRunState(
            summary: summary, isQueued: store.orchestraQueuedWorkers.contains(summary.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                SessionRow(
                    summary: summary,
                    isSelected: isSelected,
                    showsAttention: state.isRunning && waitingOnTitle == nil,
                    showsUnseenCompletion: false,
                    // A queued worker reads as Waiting even when no predecessor can be named for
                    // it — a spawn parked on the concurrency cap is waiting on a slot, not a step.
                    statusLabel: waitingOnTitle != nil || state.isWaiting
                        ? "Waiting" : state == .done ? state.label : nil)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: open)
                    .layoutPriority(1)
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.softText)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "Hide details" : "Show details")
                .accessibilityLabel(isExpanded ? "Hide worker details" : "Show worker details")
                .padding(.trailing, 6)
            }
            // Collapsed, the live line is the row's second line — the one thing you'd otherwise
            // have to open the worker's transcript to learn. Expanded, it moves into the detail
            // block below (as "Doing"), where it gets the width for a long command.
            if !isExpanded { liveLine }
            if showLockEvents, !lockEvents.isEmpty { lockEventList }
            if isExpanded { detail }
        }
        .task(id: summary.updatedAt) {
            lockEvents = await store.workerLockEvents(for: summary.id)
        }
    }

    /// The worker's current activity as a compact line — "Running swift build", "Reading
    /// AppStore.swift", "Waiting for approval". Nil when there's nothing live to say: a settled
    /// worker, or one between turns.
    @ViewBuilder private var liveLine: some View {
        if let waitingOnTitle {
            activityLine(
                icon: "link", verb: "Waiting for", detail: waitingOnTitle,
                tint: AppTheme.orchestra)
        } else if state.isWaiting {
            activityLine(
                icon: "hourglass", verb: "Queued", detail: nil, tint: AppTheme.softTextDim)
        } else if let blocked = blockedLine {
            activityLine(icon: "hand.raised.fill", verb: blocked, detail: nil, tint: AppTheme.orchestra)
        } else if let activity, state.isRunning {
            activityLine(
                icon: glyph(for: activity), verb: activity.verb, detail: activity.detail,
                tint: AppTheme.softTextDim)
        }
    }

    /// A worker blocked on the user isn't "doing" anything — say so instead, since that line is
    /// the one that needs an answer.
    private var blockedLine: String? {
        guard state.isRunning else { return nil }
        if (summary.pendingQuestionCount ?? 0) > 0 { return "Waiting on your answer" }
        if summary.pendingApprovalCount > 0 { return "Waiting for approval" }
        return nil
    }

    private func activityLine(icon: String, verb: String, detail: String?, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 9)).foregroundStyle(tint)
            Text(verb).font(.caption2).foregroundStyle(AppTheme.softText)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(AppTheme.softTextDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.bottom, 5)
    }

    /// The lock trail caused by this worker. The supervisor owns the actual locks, but attribution
    /// is retained per worker so parallel edits remain legible in the panel instead of appearing as
    /// anonymous standalone lines in the parent transcript.
    private var lockEventList: some View {
        // Same folding as the transcript card, but with nothing left inline: the panel is a
        // narrow column stacking every worker, so even a single file's waiting → acquired →
        // released trail belongs on one summary line the reader can expand.
        LockLinesSection(locks: lockEvents, inlineLimit: 0, subject: "this worker")
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.bottom, 6)
    }

    /// The glyph for a live reading: the tool's own icon when it's in a tool call, and a phase
    /// glyph otherwise — so the row's second line is legible at a glance, before it's read.
    private func glyph(for activity: SessionActivity) -> String {
        guard let toolName = activity.toolName else {
            switch activity.kind {
            case .thinking: return "brain"
            case .responding: return "text.bubble"
            default: return "ellipsis"
            }
        }
        return TranscriptRow.toolIcon(toolName)
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if waitingOnTitle != nil {
                    Label("Waiting", systemImage: "hourglass")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(AppTheme.orchestra)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(AppTheme.orchestra.opacity(0.14), in: Capsule())
                } else {
                    WorkerStatusChip(state: state)
                }
                if summary.isOrchestra {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 9)).foregroundStyle(AppTheme.orchestra)
                        .help("Orchestra")
                } else if let effort = summary.effort, !effort.isEmpty {
                    Text(effort).font(.caption2).foregroundStyle(AppTheme.softText)
                }
                Spacer()
                Button("Open", action: open)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.accent)
            }
            // "Needs you" first: it's the only line here that's asking for something.
            if state.isRunning, (summary.pendingQuestionCount ?? 0) > 0 {
                field("Blocked", "asked you a question")
            } else if state.isRunning, summary.pendingApprovalCount > 0 {
                field("Blocked", "\(summary.pendingApprovalCount) approval"
                    + (summary.pendingApprovalCount == 1 ? "" : "s") + " pending")
            }
            // What it's in the middle of, with the room a one-line row can't give a long command.
            if let activity, state.isRunning {
                field("Doing", activity.line, monospaced: activity.detail != nil)
                field("On this since", relativeTime(activity.since))
            }
            if let waitingOnTitle { field("Depends on", waitingOnTitle) }
            if let parentTitle { field("Spawned by", parentTitle) }
            field("Started", relativeTime(summary.createdAt))
            // For a settled worker `updatedAt` is when it finished; while it runs it's the last
            // thing it did. Same field, and in both readings it answers "is this thing moving?".
            field(state.isSettled ? "Finished" : "Last activity", relativeTime(summary.updatedAt))
            if let diff = summary.diffStat, diff.filesChanged > 0 {
                field("Changes", "\(diff.filesChanged) file"
                    + (diff.filesChanged == 1 ? "" : "s") + " · +\(diff.added) −\(diff.removed)")
            }
            if let keywords = summary.keywords?.trimmingCharacters(in: .whitespacesAndNewlines),
                !keywords.isEmpty {
                field("Topics", keywords)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(AppTheme.softTextDim)
                .frame(width: 74, alignment: .leading)
            Text(value)
                .font(monospaced ? .caption2.monospaced() : .caption2)
                .foregroundStyle(AppTheme.softText)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    /// Formatter shared across rows: `RelativeDateTimeFormatter` is expensive to build and this
    /// runs per field per render while a fan-out streams.
    @MainActor private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private func relativeTime(_ date: Date) -> String {
        Self.relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}
