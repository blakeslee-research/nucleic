import SwiftUI
import Foundation
import NucleicCore
import HydrangeaProtocol

// The Home page's at-a-glance agent status: a one-line strip of counts under the greeting (in
// place of the old "N active of M chats" subtitle), and below the composer a card listing every
// in-flight chat across the mesh with what it's doing right now.
//
// Both read `store.sidebarPresentation` — the sidebar's published snapshot, assigned only when
// something a row draws changed — never `summaries`, which is rewritten on every transcript event.
// Each is its own view so those reads invalidate the strip and the card, not the whole Home page
// (the activity grid and stat cards around them are comparatively costly to rebuild).

extension HomeAgentState {
    /// The strip's wording for `count` chats in this state.
    func countLabel(_ count: Int) -> String {
        switch self {
        case .needsYou: "\(count) need\(count == 1 ? "s" : "") you"
        case .running: "\(count) running"
        case .monitoring: "\(count) monitoring"
        case .queued: "\(count) queued"
        }
    }

    var glyph: String {
        switch self {
        case .needsYou: "hand.raised.fill"
        case .running: "circle.fill"
        case .monitoring: "eye"
        case .queued: "hourglass"
        }
    }

    @MainActor func tint(_ palette: AppPalette) -> Color {
        switch self {
        case .needsYou: palette.attention
        case .running: palette.active
        case .monitoring: palette.active.opacity(0.75)
        case .queued: Color.secondary
        }
    }
}

extension SessionActivity {
    /// The glyph for a live reading: the tool's own icon when it's in a tool call, and a phase
    /// glyph otherwise — so a row's activity line is legible at a glance, before it's read. Shared
    /// by the Workers panel and the Home status area so the two never pick different icons.
    var glyph: String {
        guard let toolName else {
            switch kind {
            case .thinking: return "brain"
            case .responding: return "text.bubble"
            default: return "ellipsis"
            }
        }
        return TranscriptRow.toolIcon(toolName)
    }
}

/// The greeting's second line: live counts of what the agents are doing ("● 3 running  ✋ 1 needs
/// you  ⏳ 2 queued"), or — when nothing is in flight — the quiet chat/project rollup it replaced.
struct HomeAgentStatusStrip: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    var body: some View {
        let status = HomeAgentStatus(sections: store.sidebarPresentation.sections)
        if status.isEmpty {
            Text(idleSubtitle).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 16) {
                ForEach(HomeAgentState.allCases, id: \.self) { state in
                    let count = status.count(state)
                    if count > 0 {
                        Label {
                            Text(state.countLabel(count))
                                .foregroundStyle(state == .needsYou ? palette.attention : .secondary)
                        } icon: {
                            Image(systemName: state.glyph)
                                .font(.system(size: state == .running ? 7 : 11))
                                .foregroundStyle(state.tint(palette))
                        }
                        .labelStyle(StripLabelStyle())
                    }
                }
            }
            .fontWeight(.medium)
            .accessibilityElement(children: .combine)
        }
    }

    /// The pre-existing subtitle, kept for the case it was always right for: nothing is running.
    private var idleSubtitle: String {
        let stats = store.meshDashboard
        if stats.chats == 0 {
            return "No chats yet — pick a project below and start one from the chat bar."
        }
        let projectWord = stats.projects == 1 ? "project" : "projects"
        let chatWord = stats.chats == 1 ? "chat" : "chats"
        return "No agents working — \(stats.chats) \(chatWord) across \(stats.projects) \(projectWord)."
    }

    private struct StripLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 6) {
                configuration.icon.frame(width: 12)
                configuration.title
            }
        }
    }
}

/// The "Agents" card below the composer: every in-flight chat across the mesh, needs-you first,
/// each with its project, its status, and — for a chat on this Mac — the tool or phase it's in
/// right now. Hidden entirely when nothing is in flight, so an idle Home page is unchanged.
struct HomeAgentStatusSection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @State private var expanded = false

    /// Rows shown before "Show N more" — enough for a normal working session without pushing the
    /// rest of the dashboard off the page during a large fan-out.
    private let collapsedLimit = 6

    var body: some View {
        let status = HomeAgentStatus(sections: store.sidebarPresentation.sections)
        if !status.isEmpty {
            let shown = expanded ? status.entries : Array(status.entries.prefix(collapsedLimit))
            let hidden = status.entries.count - shown.count
            let needsYou = status.count(.needsYou) > 0
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Agents").font(.headline)
                    Spacer()
                    if status.entries.count > collapsedLimit {
                        Button(expanded ? "Show fewer" : "Show \(hidden) more") {
                            expanded.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(palette.accent)
                    }
                }
                VStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider() }
                        HomeAgentRow(entry: entry)
                    }
                }
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12).strokeBorder(
                        needsYou ? palette.attention.opacity(0.28) : AppTheme.hairline,
                        lineWidth: 1))
            }
        }
    }
}

/// One in-flight chat: status dot, title and status on the first line; project (and the device
/// it runs on, for a peer's or cloud runner's chat) plus the live activity on the second.
private struct HomeAgentRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    let entry: HomeAgentEntry

    private var row: SidebarSessionPresentation { entry.row }
    private var isLocal: Bool { row.hostID == nil && row.foldedHostLabel == nil }

    var body: some View {
        // Read off the store's separate activity board, so a new tool call re-renders these rows
        // and nothing else. Peers don't publish a top-level chat's activity, so theirs is nil.
        let board = store.chatActivity
        let activity = isLocal && row.status == .running ? board.activity(for: row.sessionID) : nil
        let workers = isLocal ? board.activeWorkers(under: row.sessionID) : 0
        Button { store.openSession(row.summary) } label: {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(entry.state == .needsYou
                        ? palette.attention : palette.status(row.status, disposition: row.disposition))
                    .frame(width: 8, height: 8)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(row.title).font(.callout.weight(.medium)).lineLimit(1)
                        Spacer(minLength: 8)
                        if workers > 0 {
                            Label("\(workers)", systemImage: "music.note.list")
                                .labelStyle(.titleAndIcon)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(AppTheme.orchestra)
                                .help("\(workers) subagent\(workers == 1 ? "" : "s") working")
                        }
                        Text(row.statusLabel)
                            .font(.caption)
                            .foregroundStyle(entry.state == .needsYou ? palette.attention : .secondary)
                            .lineLimit(1)
                    }
                    detailLine(activity: activity)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the chat")
    }

    /// Project · device · live activity. The activity takes the rest of the line and truncates in
    /// the middle, so a long command keeps both its head and its tail.
    private func detailLine(activity: SessionActivity?) -> some View {
        HStack(spacing: 6) {
            if let name = row.project?.name {
                Text(name).lineLimit(1).layoutPriority(1)
            }
            // A peer's or cloud runner's chat names the device it runs on — the globe the sidebar
            // draws for it. Folded under a local project, the label rides the row; under the peer's
            // own project section, it's the project's.
            if let host = row.foldedHostLabel ?? (row.hostID != nil ? row.project?.hostLabel : nil) {
                Image(systemName: "globe").font(.system(size: 9))
                Text(host).lineLimit(1).layoutPriority(1)
            }
            if let activity {
                Text("·")
                Image(systemName: activity.glyph).font(.system(size: 9))
                Text(activity.verb).layoutPriority(1)
                if let detail = activity.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                // How long it has been on this — a test that's been "Running" for twenty minutes
                // reads differently from one that just started.
                Text(activity.since, style: .timer)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .layoutPriority(1)
            } else {
                Spacer(minLength: 0)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
