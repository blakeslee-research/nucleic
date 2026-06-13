import SwiftUI
import Foundation
import NucleicCore

/// The project overview page, shown in the detail pane when a project name is
/// clicked. Built for a user returning after a break: at-a-glance cards for where
/// to pick up, what needs their attention, and recent work — so they don't have to
/// reconstruct what they were doing.
struct ProjectView: View {
    let project: Project
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    /// Full session records (with cached summary blurbs), most-recent first.
    @State private var sessions: [Session] = []

    private var active: [Session] { sessions.filter { !$0.archived } }
    private var resumeSession: Session? { active.first }
    /// Chats blocked on the user — what to deal with first.
    private var needsAttention: [Session] {
        active.filter { $0.status == .awaitingApproval || $0.status == .awaitingInput }
    }
    /// Recent chats below the headline "pick up" card.
    private var recent: [Session] { Array(active.dropFirst().prefix(8)) }

    private var activeCount: Int { active.filter { !$0.status.isTerminal }.count }
    private var changedFiles: Int {
        active.compactMap { $0.diffStat?.filesChanged }.reduce(0, +)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                statRow
                resumeCard
                if !needsAttention.isEmpty { attentionSection }
                recentSection
            }
            .padding(32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .task(id: project.id) { sessions = await store.sessions(for: project.id) }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(project.name)
                    .font(.system(size: 34, weight: .bold))
                Spacer()
                Button {
                    Task { await store.newSession(in: project) }
                } label: {
                    Label("New chat", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(project.rootPath)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("·")
                Image(systemName: "arrow.triangle.branch")
                Text(project.defaultBranch.value)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Stats

    private var statRow: some View {
        HStack(spacing: 16) {
            ProjectStat(value: active.count, label: "Chats", icon: "bubble.left.and.bubble.right")
            ProjectStat(value: activeCount, label: "Active", icon: "bolt")
            ProjectStat(value: needsAttention.count, label: "Needs you", icon: "hand.raised",
                        tint: needsAttention.isEmpty ? nil : palette.attention)
            ProjectStat(value: changedFiles, label: "Changed files", icon: "doc.on.doc")
        }
    }

    // MARK: - Resume

    @ViewBuilder
    private var resumeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pick up where you left off").font(.headline)
            if let session = resumeSession {
                Button { store.openSessionID = session.id } label: {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(session.title).font(.title3.weight(.semibold))
                            Spacer()
                            StatusBadge(status: session.status)
                        }
                        if let summary = session.summary, !summary.isEmpty {
                            Text(summary)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                                .multilineTextAlignment(.leading)
                        } else {
                            Text("No summary yet — open the chat to see the transcript.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        metaRow(for: session)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .background(AppTheme.surface, in: .rect(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.accent.opacity(0.4), lineWidth: 1))
                }
                .buttonStyle(.plain)
            } else {
                emptyState
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No chats yet")
                .font(.callout.weight(.medium))
            Text("Start one with the New chat button above, or the + next to this project in the sidebar.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(AppTheme.surface, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    // MARK: - Needs attention

    private var attentionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Needs your attention").font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(needsAttention.enumerated()), id: \.element.id) { index, session in
                    if index > 0 { Divider() }
                    sessionRow(session)
                }
            }
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.attention.opacity(0.28), lineWidth: 1))
        }
    }

    // MARK: - Recent

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recent work").font(.headline)
            if recent.isEmpty {
                Text(resumeSession == nil ? "Nothing yet." : "That's everything for now.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(recent.enumerated()), id: \.element.id) { index, session in
                        if index > 0 { Divider() }
                        sessionRow(session)
                    }
                }
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
        }
    }

    // MARK: - Shared rows

    @ViewBuilder
    private func sessionRow(_ session: Session) -> some View {
        Button { store.openSessionID = session.id } label: {
            HStack(spacing: 10) {
                Circle().fill(palette.status(session.status)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).lineLimit(1)
                    metaRow(for: session)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }

    /// Status label · relative time · branch · diff — the at-a-glance line.
    private func metaRow(for session: Session) -> some View {
        HStack(spacing: 8) {
            Text(session.status.label)
            Text("·")
            Text(Self.relative(session.updatedAt))
            if let branch = session.branch {
                Text("·")
                Image(systemName: "arrow.triangle.branch")
                Text(branch).lineLimit(1).truncationMode(.middle)
            }
            if let diff = session.diffStat, diff.filesChanged > 0 {
                Text("·")
                Text("+\(diff.added) −\(diff.removed)").monospaced()
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
    private static func relative(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

/// A compact stat tile for the project overview, mirroring the home dashboard's
/// `StatCard` look so the two pages feel of a piece.
private struct ProjectStat: View {
    let value: Int
    let label: String
    let icon: String
    var tint: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint ?? .secondary)
            Text("\(value)").font(.system(size: 30, weight: .semibold).monospacedDigit())
                .foregroundStyle(tint ?? .primary)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(minWidth: 96, alignment: .leading)
        .padding(16)
        .background(AppTheme.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }
}

/// A pill showing a session's status with its semantic color.
private struct StatusBadge: View {
    @Environment(\.appPalette) private var palette
    let status: SessionStatus

    var body: some View {
        let color = palette.status(status)
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(status.label).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.15), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.3), lineWidth: 1))
    }
}
