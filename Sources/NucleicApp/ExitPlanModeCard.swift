import SwiftUI
import NucleicCore

/// Pretty rendering of an `ExitPlanMode` tool call — the plan the agent presents when it's
/// ready to leave plan mode and start coding. The generic tool card shows the plan as escaped
/// JSON with an unrendered Markdown blob; instead we render the plan body as formatted Markdown
/// under a "Plan" header, matching the assistant-prose look. The plan text lives on the call
/// input, so the card renders the moment the call streams in — before, and regardless of, the
/// user's approval. Mirrors `AskUserQuestionResultCard`'s accent-tinted card so a presented plan
/// reads as a distinct, first-class moment rather than an opaque tool row.
struct ExitPlanModeCard: View {
    @Environment(\.appPalette) private var palette
    let plan: ExitPlanMode.Plan
    /// The approval popup supplies a ceiling so a long plan scrolls inside this card instead of
    /// pushing the review actions off-screen. Transcript cards leave this nil and retain their
    /// existing, fully expanded presentation.
    var maxContentHeight: CGFloat? = nil
    /// Transcript cards collapse to the plan's Goal (see `collapsedGoal`), since a full plan is
    /// pages long and would otherwise bury the turns around it. The approval popup passes false:
    /// there the plan is the thing being decided on, so it is never hidden behind a disclosure.
    var collapsible: Bool = false

    @State private var contentHeight: CGFloat = 0
    @State private var expanded = false

    /// The goal this card collapses to, or nil when it doesn't collapse at all — either because
    /// this is the approval popup's copy, or because the plan states no explicit Goal section. A
    /// plan without one keeps its previous, fully expanded presentation rather than being hidden
    /// behind a summary the agent never wrote.
    private var collapsedGoal: String? {
        guard collapsible else { return nil }
        return plan.goal
    }

    var body: some View {
        let goal = collapsedGoal
        let showsGoalOnly = goal != nil && !expanded
        VStack(alignment: .leading, spacing: 10) {
            header(collapsible: goal != nil)
            if let goal, showsGoalOnly {
                MarkdownText(markdown: goal, bodySize: 13)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                planBody
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent.opacity(0.14), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// The "Plan" title row. When the card collapses, the whole row is the toggle — matching
    /// `OrchestraExchangeCard` and the tool rows, where the header is what you click to reveal
    /// the body.
    @ViewBuilder
    private func header(collapsible: Bool) -> some View {
        let row = HStack(spacing: 8) {
            Image(systemName: "list.bullet.clipboard")
                .font(.caption).foregroundStyle(palette.accent).frame(width: 15)
            Text("Plan")
                .font(.callout.weight(.medium)).foregroundStyle(AppTheme.primaryText)
            Spacer(minLength: 0)
            if collapsible {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        if collapsible {
            row
                .contentShape(Rectangle())
                .onTapGesture { expanded.toggle() }  // un-animated: see ToolCallRow's tap handler
                .help(expanded ? "Hide the full plan" : "Show the full plan")
        } else {
            row
        }
    }

    @ViewBuilder
    private var planBody: some View {
        if let maxContentHeight {
            ScrollView(.vertical) {
                markdown
                    .background(GeometryReader { geometry in
                        Color.clear.preference(
                            key: ExitPlanModeContentHeightKey.self,
                            value: geometry.size.height)
                    })
            }
            .frame(height: contentHeight == 0 ? nil : min(contentHeight, maxContentHeight))
            .scrollBounceBehavior(.basedOnSize)
            .onPreferenceChange(ExitPlanModeContentHeightKey.self) { contentHeight = $0 }
        } else {
            markdown
        }
    }

    private var markdown: some View {
        MarkdownText(markdown: plan.markdown, bodySize: 13)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ExitPlanModeContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
