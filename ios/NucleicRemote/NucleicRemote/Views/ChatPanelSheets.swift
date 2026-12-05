import SwiftUI
import HydrangeaProtocol

/// The parts of the Mac's `com.nucleic.session` facet the phone's side-panel sheets read — the
/// worker's live line, its Orchestra placement, and the chat's pull request. Decoded straight from
/// the summary's `appFacets` so the phone needn't link the Mac's projection module. Every field is
/// optional and a malformed facet reads as absent (docs/REMOTE_LIVE_VIEWS.md §9).
struct RemoteSessionFacet: Decodable {
    struct Placement: Decodable {
        let name: String?
        let step: Int?
        let count: Int?
    }

    struct Activity: Decodable {
        let kind: String?
        let verb: String
        let detail: String?
    }

    struct Lock: Decodable {
        let state: String
        let paths: [String]
    }

    struct PullRequest: Decodable {
        let number: Int
        let title: String?
        let state: String?
        let checks: String?
        let url: String?
        let repo: String?
    }

    let orchestraBatch: Placement?
    let orchestraSequence: Placement?
    let workerActivity: Activity?
    let workerLocks: [Lock]?
    let pullRequest: PullRequest?

    static let namespace = "com.nucleic.session"

    init?(_ summary: WireSessionSummary) {
        guard let value = summary.appFacets?[Self.namespace],
              let decoded = try? JSONValueDecoder().decode(Self.self, from: value)
        else { return nil }
        self = decoded
    }
}

extension WireSessionSummary {
    var sessionFacet: RemoteSessionFacet? { RemoteSessionFacet(self) }
}

extension RemoteStore {
    /// The workers `sessionID` spawned, directly or through a nested worker — the lineage the Mac's
    /// Workers panel lists — oldest first so a fan-out reads in the order it started.
    func workers(of sessionID: SessionID) -> [WireSessionSummary] {
        sessions
            .filter {
                $0.sessionID != sessionID
                    && ($0.workerRootSessionID == sessionID || $0.workerParentSessionID == sessionID)
            }
            .sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
    }
}

// MARK: - Workers

/// The phone's Workers panel: each worker's status, what it's doing right now, and where it sits
/// in an Orchestra batch or sequence. Live — the owner republishes a worker's summary on every
/// event batch, so the activity line follows along while the sheet is up.
struct WorkersSheet: View {
    let sessionID: SessionID

    var body: some View {
        NavigationStack {
            WorkersPanel(sessionID: sessionID)
                .navigationTitle("Subagents")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { PanelDoneToolbar() }
        }
        .singleActionSheetToolbar()
    }
}

/// The Workers panel's content, shared by the sheet and the side pane.
struct WorkersPanel: View {
    @EnvironmentObject var store: RemoteStore
    let sessionID: SessionID

    var body: some View {
        let workers = store.workers(of: sessionID)
        List {
            if workers.isEmpty {
                Text("This chat hasn't started any subagents.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(workers, id: \.sessionID) { worker in
                    WorkerSheetRow(worker: worker)
                }
            }
        }
    }
}

private struct WorkerSheetRow: View {
    let worker: WireSessionSummary

    private var facet: RemoteSessionFacet? { worker.sessionFacet }

    private var placement: String? {
        if let sequence = facet?.orchestraSequence, let name = sequence.name {
            if let step = sequence.step, let count = sequence.count {
                return "\(name) · step \(step) of \(count)"
            }
            return name
        }
        return facet?.orchestraBatch?.name
    }

    private var isRunning: Bool {
        worker.status == .running || worker.status == .queued || worker.status == .provisioning
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: StatusStyle.symbol(worker.status, disposition: worker.disposition))
                    .foregroundStyle(Palette.status(worker.status, disposition: worker.disposition))
                    .font(.caption)
                Text(worker.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(StatusStyle.label(worker.status, disposition: worker.disposition))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if isRunning, let activity = facet?.workerActivity {
                HStack(spacing: 4) {
                    Text(activity.verb)
                    if let detail = activity.detail {
                        Text(detail).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let placement {
                Label(placement, systemImage: "square.stack.3d.up")
                    .font(.caption2)
                    .foregroundStyle(Palette.orchestra)
            }
            if let lock = facet?.workerLocks?.last, lock.state != "released", !lock.paths.isEmpty {
                Label(
                    "\(lock.state == "waiting" ? "Waiting for" : "Holding") "
                        + lock.paths.prefix(2).joined(separator: ", ")
                        + (lock.paths.count > 2 ? " +\(lock.paths.count - 2)" : ""),
                    systemImage: lock.state == "waiting" ? "lock.badge.clock" : "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Plan

/// The phone's Plan panel: the newest plan the chat presented, as formatted Markdown. A plan still
/// waiting on review is answered from the chat bar's plan card, the same one the transcript shows.
struct PlanSheet: View {
    let plan: ExitPlanMode.Plan

    /// The newest plan in `events`, or nil when the chat never presented one.
    static func latestPlan(in events: [AgentEvent]) -> ExitPlanMode.Plan? {
        for event in events.reversed() {
            guard case .toolCallStarted(let call) = event.kind, PlanReview.isPlanTool(call.name)
            else { continue }
            if let plan = PlanReview.plan(from: call.input) { return plan }
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            PlanPanel(plan: plan)
                .navigationTitle("Plan")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { PanelDoneToolbar() }
        }
        .singleActionSheetToolbar()
    }
}

/// The Plan panel's content, shared by the sheet and the side pane. The plan reads in a readable
/// column however wide its container is.
struct PlanPanel: View {
    let plan: ExitPlanMode.Plan

    var body: some View {
        ScrollView {
            ExitPlanModeCard(plan: plan)
                .padding()
                .readableColumn()
        }
    }
}

// MARK: - Pull request

/// The phone's Pull Request panel: what the owner resolved for this chat, and a way out to GitHub.
/// The diff and discussion stay on GitHub — the owner never proxies them.
struct PullRequestSheet: View {
    let pullRequest: RemoteSessionFacet.PullRequest

    var body: some View {
        NavigationStack {
            PullRequestPanel(pullRequest: pullRequest)
                .navigationTitle("Pull Request")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { PanelDoneToolbar() }
        }
        .singleActionSheetToolbar()
    }
}

/// The Pull Request panel's content, shared by the sheet and the side pane.
struct PullRequestPanel: View {
    let pullRequest: RemoteSessionFacet.PullRequest

    private var stateTint: Color {
        switch pullRequest.state {
        case "open": Palette.success
        case "merged": Palette.accent
        case "closed": Palette.danger
        default: .secondary
        }
    }

    private var checks: (text: String, icon: String, tint: Color)? {
        switch pullRequest.checks {
        case "pass": ("Checks passing", "checkmark.circle.fill", Palette.success)
        case "fail": ("Checks failing", "xmark.octagon.fill", Palette.danger)
        case "pending": ("Checks running", "clock", .secondary)
        default: nil
        }
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    Text("#\(pullRequest.number)")
                        .font(.headline.monospacedDigit())
                    if let state = pullRequest.state {
                        Text(state.capitalized)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .foregroundStyle(stateTint)
                            .background(Capsule().fill(stateTint.opacity(0.15)))
                    }
                }
                if let title = pullRequest.title {
                    Text(title).textSelection(.enabled)
                }
                if let checks {
                    Label(checks.text, systemImage: checks.icon).foregroundStyle(checks.tint)
                }
                if let repo = pullRequest.repo {
                    Text(repo).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            if let url = pullRequest.url.flatMap(URL.init(string:)) {
                Section {
                    Link(destination: url) {
                        Label("Open on GitHub", systemImage: "arrow.up.right.square")
                    }
                }
            }
        }
    }
}
