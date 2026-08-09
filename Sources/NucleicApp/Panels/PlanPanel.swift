import NucleicCore
import SwiftUI

/// A dedicated reading surface for the latest plan in the open chat. It follows the live pending
/// approval first, then falls back to the newest plan tool call in the transcript, so the plan
/// remains available after Accept / Revise / Deny removes the composer popup.
///
/// While that approval is still pending the panel also *answers* it: the same three-way review the
/// composer popup offers sits pinned beneath the plan, so a plan long enough to be worth reading
/// here can be decided here too, without scrolling back down to the composer.
struct PlanPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let session: Session?

    /// Choosing Revise swaps the buttons for a feedback field; submitting it denies the call with
    /// the requested changes attached, which is how the agent is asked to plan again rather than
    /// to stop. Mirrors `ApprovalBar`'s plan branch.
    @State private var revising = false
    @State private var revision = ""

    private var isOpenChat: Bool { session?.id == store.openSessionID }

    private var plan: PlanReview.Plan? {
        guard isOpenChat else { return nil }
        return Self.latestPlan(events: store.openTranscript, approvals: store.openApprovals)
    }

    /// The plan approval this panel can answer, or nil when the newest plan has already been
    /// decided (the panel then stays a read-only record of it).
    private var pending: ApprovalRequest? {
        guard isOpenChat else { return nil }
        return store.openApprovals.first { PlanReview.isPlanTool($0.toolName) }
    }

    var body: some View {
        Group {
            if let plan {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            MarkdownText(markdown: plan.markdown, bodySize: 13)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let filePath = plan.filePath {
                                Label(filePath, systemImage: "doc.text")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let pending {
                        Divider()
                        reviewActions(for: pending)
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Plan Yet",
                    systemImage: "list.bullet.clipboard",
                    description: Text(
                        "When an agent presents a plan for review, it will remain available here."))
            }
        }
        .background(DetailSurface(layer: .inner))
        .animation(ComposerMotion.layout(reduceMotion), value: revising)
        .onChange(of: pending?.id) { _, _ in
            revising = false
            revision = ""
        }
    }

    // MARK: - Review

    /// Accept / Revise / Deny, pinned below the plan so it stays reachable however far the plan
    /// itself is scrolled. Tinted like the composer's approval card so the panel reads as holding
    /// a live gate rather than an archived plan.
    @ViewBuilder
    private func reviewActions(for request: ApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if revising {
                Text("What should the agent change?")
                    .font(.subheadline.weight(.semibold))
                TextField(
                    "Describe the changes you want in the plan…",
                    text: $revision, axis: .vertical)
                    .lineLimit(2...6)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 8) {
                    Button("Cancel") {
                        revision = ""
                        revising = false
                    }
                    Spacer()
                    Button("Send Revision") { submitRevision(for: request) }
                        .buttonStyle(.borderedProminent)
                        .disabled(revisionReason(revision, for: request) == nil)
                }
            } else {
                Label(request.title, systemImage: "pause.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.attention)
                HStack(spacing: 8) {
                    Button("Deny") {
                        respond(request, .deny(reason: rejectionReason(for: request)))
                    }
                    Spacer()
                    Button("Revise") { revising = true }
                    Button("Accept") { respond(request, .allow()) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.attention.opacity(0.10))
    }

    /// Claude's built-in `ExitPlanMode` and Nucleic's provider-neutral review tool take different
    /// wording for the same three decisions — the legacy path's denial keeps Claude in plan mode.
    private func isLegacyExitPlanMode(_ request: ApprovalRequest) -> Bool {
        request.toolName == ExitPlanMode.toolName
    }

    private func rejectionReason(for request: ApprovalRequest) -> String {
        isLegacyExitPlanMode(request) ? ExitPlanMode.rejectionReason : PlanReview.rejectionReason
    }

    private func revisionReason(_ feedback: String, for request: ApprovalRequest) -> String? {
        isLegacyExitPlanMode(request)
            ? ExitPlanMode.revisionReason(feedback: feedback)
            : PlanReview.revisionReason(feedback: feedback)
    }

    private func submitRevision(for request: ApprovalRequest) {
        guard let reason = revisionReason(revision, for: request) else { return }
        respond(request, .deny(reason: reason))
    }

    private func respond(_ request: ApprovalRequest, _ decision: Decision) {
        let id = request.id
        Task { await store.respondToOpenApproval(id, decision) }
    }

    // MARK: - Selection

    /// Pure selection helper kept internal for the pane header and focused tests.
    static func latestPlan(
        events: [AgentEvent], approvals: [ApprovalRequest]
    ) -> PlanReview.Plan? {
        if let current = approvals.first(where: { PlanReview.isPlanTool($0.toolName) }),
           let plan = PlanReview.plan(from: current.input) {
            return plan
        }
        for event in events.reversed() {
            let call: ToolCall? = switch event.kind {
            case .toolCallStarted(let call), .toolCallCompleted(let call): call
            default: nil
            }
            if let call, PlanReview.isPlanTool(call.name),
               let plan = PlanReview.plan(from: call.input) {
                return plan
            }
        }
        return nil
    }
}
