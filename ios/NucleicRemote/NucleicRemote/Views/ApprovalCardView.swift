import SwiftUI
import HydrangeaProtocol

/// The defining interaction (UX_IOS §5): answer an approval. High-risk (destructive/network)
/// still routes through the app (never the notification banner) so approval is a deliberate,
/// in-context tap. First-responder-wins: if the Mac (or another phone) answers first, the
/// host's `approvalResolved` removes this card.
struct ApprovalCardView: View {
    @EnvironmentObject var store: RemoteStore
    let approval: ApprovalRequest
    /// The transcript's on-screen height, so the card can cap itself and scroll its detail rather
    /// than growing past the screen and pushing Allow/Deny out of reach. 0 until measured.
    var availableHeight: CGFloat = 0

    @State private var showAlwaysMenu = false

    private var allowEnabled: Bool { store.connectivity.isLive }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Permission requested").font(.subheadline.weight(.semibold))
            }
            HStack(spacing: 6) {
                // The gate reads as what it grants — "macOS VM", "linux_container" — rather than
                // as the `mcp__nucleic__…` wire name, matching the Mac's approval header.
                Text(SandboxToolDisplay.gateLabel(for: approval.toolName))
                    .font(.caption.weight(.bold))
                Text(approval.risk.label)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(approval.risk.color.opacity(0.2), in: Capsule())
                    .foregroundStyle(approval.risk.color)
            }

            // The detail (commit card, host breakdown + command, or plain text) scrolls inside a
            // bounded region so a giant command can't grow the card off-screen; the buttons below
            // stay pinned and always tappable. Rendered only when there's detail to show.
            if hasDetail {
                BoundedCardScroll(maxHeight: middleMaxHeight) {
                    VStack(alignment: .leading, spacing: 10) { detailContent }
                }
            }

            HStack(spacing: 10) {
                Button(role: .destructive) {
                    store.respond(approval, .deny(reason: nil))
                } label: {
                    Text("Deny").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                // Hardware-keyboard shortcuts for the defining interaction: Esc denies, Return
                // allows (the approval bar replaces the composer, so Return is unclaimed here).
                .keyboardShortcut(.cancelAction)

                Button {
                    store.respond(approval, .allow())
                } label: {
                    Text("Allow").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!allowEnabled)
                .keyboardShortcut(.defaultAction)
            }

            // A destructive action (rm, force-push, reset --hard, …) offers no remembered
            // allow: every one must be a deliberate, one-off approval, never granted in a
            // way that lets the next one through unseen. Mirrors the Mac.
            if approval.risk != .destructive,
               !SandboxToolDisplay.isCopyArtifact(approval.toolName),
               agentCode == nil,
               !store.capabilities.allowAlwaysScopes.isEmpty {
                Menu("Allow always…") {
                    ForEach(store.capabilities.allowAlwaysScopes, id: \.self) { scope in
                        Button(alwaysLabel(scope)) {
                            store.respond(approval, .allowAlways(scope))
                        }
                        .disabled(!allowEnabled)
                    }
                }
                .font(.caption)
            }
        }
        .padding()
        .glassSurface(cornerRadius: 20)
        // A hard ceiling on the whole card: even if the chrome estimate is off, the card can never
        // exceed the screen. `nil` (before the height is measured) leaves it unconstrained.
        .frame(maxHeight: availableHeight > 0 ? availableHeight - 12 : nil, alignment: .bottom)
    }

    // MARK: - Detail

    /// The kinds of detail an approval carries, resolved once so the body and `hasDetail` agree.
    /// A git commit reads as a structured commit card (subject + Markdown body); a host_exec gate
    /// lays out its parsed breakdown + exact command; copy_artifact labels its two path endpoints;
    /// every other tool shows its untruncated detail.
    private enum Detail {
        case commit(GitCommitSummary.Commit, command: String)
        case host(HostCommandSummary.Summary, command: String)
        case copyArtifact(source: String, destination: String)
        case text(String)
        case none
    }

    private var detail: Detail {
        if SandboxToolDisplay.isCopyArtifact(approval.toolName),
           let source = approval.input["source"]?.stringValue,
           !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let destination = approval.input["destination"]?.stringValue,
           !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .copyArtifact(source: source, destination: destination)
        }
        if let command = approval.input["command"]?.stringValue,
           let commit = GitCommitSummary.parse(command) {
            return .commit(commit, command: command)
        }
        if let command = approval.input["command"]?.stringValue,
           let parsed = HostCommandSummary.summary(for: command),
           approval.toolName == HostCommandSummary.hostExecToolName
             || parsed.invocations.count > 1 || parsed.isDestructive {
            return .host(parsed, command: command)
        }
        let text = approval.input.approvalDetail
        return text.isEmpty ? .none : .text(text)
    }

    private var hasDetail: Bool {
        if case .none = detail { return false }
        return true
    }

    /// A `host_exec` card that runs code the agent wrote (the Mac's `HostExecPolicy.agentCodeInputKey`):
    /// what the gate found and why. Such a card offers no remembered allow, as on the Mac.
    private var agentCode: [String]? {
        guard approval.toolName == HostCommandSummary.hostExecToolName,
              case .array(let items) = approval.input["agent_code"]
        else { return nil }
        return items.compactMap(\.stringValue)
    }

    /// The agent's unverified claim of the state, existing only on the Mac, that its code must read.
    private var hostState: String? { approval.input["host_state"]?.stringValue }

    @ViewBuilder private var detailContent: some View {
        switch detail {
        case .commit(let commit, let command):
            GitCommitCard(commit: commit, rawCommand: command)
        case .host(let parsed, let command):
            if let agentCode { AgentCodeWarning(items: agentCode, hostState: hostState) }
            HostCommandBreakdown(summary: parsed)
            Text("Exact command").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            ApprovalDetailBox(text: Self.truncatedForDisplay(command))
        case .copyArtifact(let source, let destination):
            CopyArtifactApprovalDetail(source: source, destination: destination)
        case .text(let text):
            ApprovalDetailBox(text: Self.truncatedForDisplay(text))
        case .none:
            EmptyView()
        }
    }

    /// The height the scrolling detail may take before it starts scrolling — the screen minus a
    /// generous reserve for the header, risk tag, buttons, and "Allow always…" menu, so those
    /// always have room. Falls back to a roomy default before the height is measured.
    private var middleMaxHeight: CGFloat {
        let base = availableHeight > 0 ? availableHeight - 12 : 640
        return max(Self.minScrollHeight, base - 220)
    }

    /// The smallest the scrolling detail gets. Deliberately small: in a very short window (a closed
    /// Duo in landscape is Compact × Compact) the card must shrink its scroll region to stay inside
    /// the screen — a floor larger than the room left pushed Allow / Deny off the bottom.
    private static let minScrollHeight: CGFloat = 72

    /// A very long command/detail is capped for display so one giant blob can't dominate the card;
    /// the middle still scrolls for the rest. The full command is still what gets approved — the
    /// breakdown above spells out its structure regardless.
    private static func truncatedForDisplay(_ text: String, limit: Int = 4000) -> String {
        guard text.count > limit else { return text }
        let omitted = text.count - limit
        return String(text.prefix(limit)) + "\n… [\(omitted) more characters truncated]"
    }

    private func alwaysLabel(_ scope: AlwaysScope) -> String {
        // Named the same way the header names it — the rule still matches on the exact tool name;
        // only how it's spelled to the user changes.
        let tool = SandboxToolDisplay.gateLabel(for: approval.toolName)
        switch scope {
        case .session: return "This command, this session"
        case .toolName: return "Any \(tool), this session"
        case .toolNameWithPattern: return "\(tool) matching this pattern"
        }
    }
}

/// The mobile rendering of a `copy_artifact` gate mirrors the Mac: both paths remain verbatim and
/// selectable, but the host -> worktree boundary is explicit instead of buried in a JSON object.
private struct CopyArtifactApprovalDetail: View {
    let source: String
    let destination: String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            pathRow(label: "Source on host", systemImage: "desktopcomputer", path: source)

            HStack(spacing: 8) {
                Image(systemName: "arrow.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 16)
                Divider()
            }

            pathRow(label: "Destination in worktree", systemImage: "folder", path: destination)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }

    private func pathRow(label: String, systemImage: String, path: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(.callout)
                .foregroundStyle(.orange)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(path)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Claude's plan-mode exit is a review, not an ordinary permission gate. It always pauses even
/// when Auto is enabled and offers the same three outcomes as Claude's first-party surface:
/// accept the plan, deny it and remain in plan mode, or return concrete revision feedback.
struct ExitPlanModeApprovalCardView: View {
    @EnvironmentObject var store: RemoteStore
    let approval: ApprovalRequest
    let plan: PlanReview.Plan?
    var availableHeight: CGFloat = 0

    // The in-progress revision lives in `ChatViewStateStore` (keyed by approval) as well, so a fold /
    // unfold that remounts the chat doesn't throw away what the user was typing.
    @State private var revising: Bool
    @State private var feedback: String

    init(approval: ApprovalRequest, plan: PlanReview.Plan?, availableHeight: CGFloat = 0) {
        self.approval = approval
        self.plan = plan
        self.availableHeight = availableHeight
        let saved = ChatViewStateStore.shared.planRevision(for: approval)
        _revising = State(initialValue: saved.revising)
        _feedback = State(initialValue: saved.feedback)
    }

    private var canRespond: Bool { store.connectivity.isLive }
    private var isLegacyExitPlanMode: Bool { approval.toolName == ExitPlanMode.toolName }
    private var rejectionReason: String {
        isLegacyExitPlanMode ? ExitPlanMode.rejectionReason : PlanReview.rejectionReason
    }
    private func revisionReason(_ feedback: String) -> String? {
        isLegacyExitPlanMode
            ? ExitPlanMode.revisionReason(feedback: feedback)
            : PlanReview.revisionReason(feedback: feedback)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "list.bullet.clipboard").foregroundStyle(Palette.accent)
                Text("Review plan").font(.subheadline.weight(.semibold))
            }

            if let plan {
                BoundedCardScroll(maxHeight: middleMaxHeight) {
                    ExitPlanModeCard(plan: plan)
                }
            } else {
                // Claude versions that don't include the plan Markdown in the permission payload
                // still need the three-way review. State that plainly instead of degrading to the
                // generic permission card (which would incorrectly offer Allow Always).
                Text("The agent is ready to begin implementation and is waiting for plan review.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if revising {
                VStack(alignment: .leading, spacing: 6) {
                    Text("What should the agent change?")
                        .font(.footnote.weight(.semibold))
                    TextField(
                        "Describe the changes you want in the plan…",
                        text: $feedback,
                        axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 10) {
                    Button("Cancel") {
                        feedback = ""
                        revising = false
                    }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.bordered)

                    Button("Send Revision") { submitRevision() }
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canRespond || revisionReason(feedback) == nil)
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                HStack(spacing: 8) {
                    Button(role: .destructive) {
                        store.respond(approval, .deny(reason: rejectionReason))
                    } label: {
                        Text("Deny").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canRespond)
                    .keyboardShortcut(.cancelAction)

                    Button("Revise") { revising = true }
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.bordered)

                    Button {
                        store.respond(approval, .allow())
                    } label: {
                        Text("Accept").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canRespond)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding()
        .glassSurface(cornerRadius: 20)
        .frame(maxHeight: availableHeight > 0 ? availableHeight - 12 : nil, alignment: .bottom)
        .onChange(of: approval.id) { _, _ in
            revising = false
            feedback = ""
        }
        .onChange(of: ChatViewStateStore.PlanRevision(revising: revising, feedback: feedback)) { _, new in
            ChatViewStateStore.shared.setPlanRevision(new, for: approval)
        }
    }

    private var middleMaxHeight: CGFloat {
        let base = availableHeight > 0 ? availableHeight - 12 : 640
        return max(72, base - (revising ? 300 : 210))
    }

    private func submitRevision() {
        guard let reason = revisionReason(feedback) else { return }
        store.respond(approval, .deny(reason: reason))
    }
}

/// The full content of an approval, wrapped and selectable. It no longer scrolls on its own — the
/// enclosing ``BoundedCardScroll`` owns the scrolling for the whole card — so it simply sizes to
/// its (already length-capped) text. The text wraps; it never scrolls horizontally.
private struct ApprovalDetailBox: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The warning at the top of a `host_exec` card that runs code the agent wrote: what was found,
/// why each is the agent's, and the agent's claim of why only the real Mac will do.
private struct AgentCodeWarning: View {
    let items: [String]
    let hostState: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Runs code the agent wrote", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.red)
            Text("Approving lets the agent run its own program on your Mac, outside every sandbox.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text("• " + item).font(.caption).textSelection(.enabled)
            }
            if let hostState, !hostState.isEmpty {
                Text("What the agent says it must read on the Mac")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Text(hostState).font(.callout).textSelection(.enabled)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Wraps the variable-height middle of an input card so it scrolls only once it would exceed
/// `maxHeight`. Below that it sizes to its content (a snug card); above it the content scrolls
/// while the card's header and action buttons stay pinned on-screen — so a giant command or a long
/// list of options can never push Allow/Deny (or Submit) off the bottom of the phone. Shared by the
/// approval and question cards.
struct BoundedCardScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView(.vertical) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: CardContentHeightKey.self, value: geo.size.height)
                })
        }
        .frame(height: contentHeight == 0 ? nil : min(contentHeight, maxHeight))
        .scrollBounceBehavior(.basedOnSize)
        .onPreferenceChange(CardContentHeightKey.self) { contentHeight = $0 }
    }
}

struct CardContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
