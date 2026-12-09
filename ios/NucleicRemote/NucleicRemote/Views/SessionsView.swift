import SwiftUI
import HydrangeaProtocol

/// Attention-first home (UX_IOS §3): NEEDS YOU pinned at top, then RUNNING, then DONE, then a
/// collapsible ARCHIVED group at the bottom (mirrors the Mac sidebar); disposition splits "needs
/// you" from "done".
struct SessionsView: View {
    @EnvironmentObject var store: RemoteStore
    // The push path lives in the shared navigation model (typed, not `NavigationPath`, so
    // `NavigationModel.open(session:)` can see what's already pushed — a deep link to the chat on
    // top must land on it, not stack a duplicate detail over it). Hoisted so the pushed chat
    // survives a fold / unfold, and so the tab bar can hide off the same state (`CompactRootView`).
    @EnvironmentObject var nav: NavigationModel
    @State private var archivedExpanded = false

    private var grouped: [(title: String, rows: [WireSessionSummary])] {
        let pool = store.liveSessions
            .sorted(by: StatusStyle.attentionThenRecency)
        // One pass, first bucket wins — the old `done = pool.filter { !needs.contains($0) … }`
        // ran O(rows²) full-summary equality scans on every body evaluation.
        let blockedWorkers = store.blockedWorkerCounts
        var needs: [WireSessionSummary] = [], running: [WireSessionSummary] = [], done: [WireSessionSummary] = []
        for summary in pool {
            if summary.needsYou(blockedWorkers: blockedWorkers) { needs.append(summary) }
            else if summary.status == .running || summary.status == .provisioning || summary.status == .idle {
                running.append(summary)
            } else { done.append(summary) }
        }
        return [("Needs you", needs), ("Running", running), ("Done", done)].filter { !$0.rows.isEmpty }
    }

    /// Archived chats, shown in their own collapsible section below "Done". These are excluded
    /// from `liveSessions` (and therefore from `grouped`), so they can only appear here.
    private var archivedSessions: [WireSessionSummary] {
        store.sessions.filter { $0.archived && !$0.isOrchestraWorker }
            .sorted(by: StatusStyle.attentionThenRecency)
    }

    var body: some View {
        NavigationStack(path: $nav.sessionsPath) {
            Group {
                if store.liveSessions.isEmpty && archivedSessions.isEmpty {
                    ContentUnavailableView(
                        "No sessions", systemImage: "square.stack.3d.up",
                        description: Text(store.connectivity.isLive
                            ? "Start a session from Home or the Mac to see it here."
                            : "Waiting to connect to your mesh…"))
                } else {
                    List {
                        // Offline: the rows below are the saved history, not a live view — say so.
                        if !store.connectivity.isLive {
                            Section {
                                HStack(spacing: 8) {
                                    Image(systemName: "wifi.slash").foregroundStyle(.secondary)
                                    Text("Offline — showing saved chats")
                                        .font(.footnote).foregroundStyle(.secondary)
                                    Spacer(minLength: 8)
                                    if store.isPaired {
                                        Button("Reconnect") { store.reconnect() }
                                            .font(.caption.weight(.semibold))
                                            .buttonStyle(.borderless)
                                    }
                                }
                            }
                            .listRowBackground(Color.clear)
                        }
                        ForEach(grouped, id: \.title) { group in
                            Section {
                                ForEach(group.rows, id: \.sessionID) { summary in
                                    sessionRow(summary)
                                }
                            } header: {
                                SessionSectionHeader(title: group.title, count: group.rows.count)
                            }
                        }
                        // Archived chats live in their own collapsible section, pinned below
                        // "Done" (mirrors the Mac sidebar's "Archived Projects" group).
                        if !archivedSessions.isEmpty {
                            Section {
                                if archivedExpanded {
                                    ForEach(archivedSessions, id: \.sessionID) { summary in
                                        sessionRow(summary)
                                    }
                                }
                            } header: {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.22)) { archivedExpanded.toggle() }
                                } label: {
                                    SessionSectionHeader(
                                        title: "Archived", count: archivedSessions.count,
                                        chevronExpanded: archivedExpanded)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { store.refreshSessions() }
                }
            }
            .navigationTitle("Sessions")
            .navigationDestination(for: SessionID.self) { id in
                // Keyed by chat: a routed chat REPLACES the one on top (`NavigationModel.open`),
                // and without an identity change the stack reuses the destination view in place —
                // its `@State` and `onAppear` (`RemoteStore.open`) belonged to the previous chat.
                SessionDetailView(sessionID: id).id(id)
            }
            // "New Chat" — the screen's primary action, in the bar (the composer it opens is hosted
            // by the compact shell).
            .toolbar { NewChatToolbarItem() }
            // Offline UI previews (NUCLEIC_DEMO_SESSION) and notification / Live Activity routes are
            // applied by `NavigationModel` / `AdaptiveRootView`, which also own the tab bar's
            // visibility: it is derived from the stacks' push depth, so it hides and re-shows the
            // instant a push or back-swipe begins, no matter which tab a chat opened from.
        }
    }

    /// One tappable session row with its mark-done / favorite / delete / archive swipe actions.
    /// Shared by the live sections (Needs you / Running / Done) and the collapsible Archived
    /// section.
    @ViewBuilder
    private func sessionRow(_ summary: WireSessionSummary) -> some View {
        NavigationLink(value: summary.sessionID) {
            SessionRow(summary: summary)
        }
        .listRowBackground(SessionRowWash(summary: summary, inset: false))
        .sessionActions(summary)
    }
}

// MARK: - Section header

/// A list section header in the shared design: sentence-case name in the secondary ink with a quiet
/// count on the trailing edge (and, for a collapsible group, a disclosure chevron). Used by the
/// compact Sessions list and the split sidebar so both read the same.
struct SessionSectionHeader: View {
    let title: String
    var count: Int? = nil
    /// Non-nil makes the header a disclosure: the chevron points down while expanded.
    var chevronExpanded: Bool? = nil

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                // Explicit ink: a list header already applies `.secondary`, and stacking another
                // on top washed the project names out.
                .foregroundStyle(Color.primary.opacity(0.65))
                .lineLimit(1)
            if let count {
                Text("\(count)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if let expanded = chevronExpanded {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
        }
        .textCase(nil)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Actions

/// The swipe actions and long-press menu of a session row — one definition for the compact list and
/// the split sidebar, so both offer the same verbs in the same order. "Mark Done" rides behind
/// Favorite deliberately: the leading edge's *first* button is also its full-swipe action, and
/// marking done is the same declaration the classifier makes (on an autoship-armed chat it enqueues
/// the merge), so it must take a deliberate tap, not a flick.
private struct SessionRowActions: ViewModifier {
    @EnvironmentObject var store: RemoteStore
    let summary: WireSessionSummary

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .leading) {
                favoriteButton.tint(.yellow)
                if store.canMarkDone(summary) { markDoneButton.tint(Palette.success) }
            }
            .swipeActions(edge: .trailing) {
                deleteButton
                archiveButton.tint(.gray)
            }
            .contextMenu {
                favoriteButton
                if store.canMarkDone(summary) { markDoneButton }
                archiveButton
                Divider()
                deleteButton
            }
    }

    private var favoriteButton: some View {
        Button {
            store.setFavorite(summary.sessionID, !summary.favorite)
        } label: {
            Label(summary.favorite ? "Unfavorite" : "Favorite",
                  systemImage: summary.favorite ? "star.slash" : "star.fill")
        }
    }

    private var markDoneButton: some View {
        Button {
            store.markSessionDone(summary.sessionID)
        } label: {
            Label("Mark Done", systemImage: "checkmark.circle")
        }
    }

    private var archiveButton: some View {
        Button {
            store.setArchived(summary.sessionID, !summary.archived)
        } label: {
            Label(summary.archived ? "Unarchive" : "Archive",
                  systemImage: summary.archived ? "tray.and.arrow.up" : "archivebox")
        }
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            store.deleteSession(summary.sessionID)
        } label: { Label("Delete", systemImage: "trash") }
    }
}

extension View {
    /// Swipe actions (favorite, mark done, archive, delete) and the matching long-press menu.
    func sessionActions(_ summary: WireSessionSummary) -> some View {
        modifier(SessionRowActions(summary: summary))
    }
}

// MARK: - Row

/// How long ago, in the fewest characters that still read: "now", "5m", "3h", "2d", "6w".
enum SessionAge {
    static func short(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3_600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3_600))h"
        case ..<(14 * 86_400): return "\(Int(seconds / 86_400))d"
        case ..<(120 * 86_400): return "\(Int(seconds / (7 * 86_400)))w"
        default: return "\(Int(seconds / (30 * 86_400)))mo"
        }
    }
}

/// A session row built so the title always wins:
///
///     ◉  Title, allowed to wrap onto a second line — never squeezed by anything below it
///        ★ ②  project · 3h                                  ⚡ ♫ ▣   +4,518 −161
///
/// Line one is the status glyph and the full-width title (two lines, then an ellipsis). Line two is
/// quiet metadata at caption size: the favorite star (a marker, not a column), a count of pending
/// requests, where the chat lives and how long ago, then the standing-mode badges and the diff. The
/// metadata yields before the title does: the badges give way by the width the row actually has
/// (`Density`), the leading text truncates, and the title is never truncated until its second line.
///
/// The badges: ⚡ auto-approval, ♫ Orchestra, ▣ autoship. Auto-approval and Orchestra change what the
/// chat may do on its own, so they survive longest; the autoship box is configuration and goes
/// first. All of them stay in the accessibility label and in the long-press menu's verbs.
struct SessionRow: View {
    @EnvironmentObject var store: RemoteStore
    let summary: WireSessionSummary
    /// Show the project name as subtext. Suppressed when the row already lives inside
    /// its project's own section (e.g. `ProjectDetailView`), where the name is redundant.
    var showProjectName = true

    /// The width of the text column, measured — metadata is chosen from the room that exists, not
    /// from a device or a size class.
    @State private var columnWidth: CGFloat = 400
    @ScaledMetric(relativeTo: .caption2) private var textScale: CGFloat = 1

    /// What the second line may show at the current width.
    private enum Density { case full, essential, minimal }

    private var density: Density {
        // Larger text eats the same points faster, so compare the width in "default text" units.
        let room = columnWidth / textScale
        if room >= 236 { return .full }
        if room >= 188 { return .essential }
        return .minimal
    }

    /// Whether Orchestra is latched on (the effort carries the sentinel).
    private var orchestra: Bool {
        guard let effort = summary.effort else { return false }
        return effort.caseInsensitiveCompare(store.modelCatalog.orchestraSentinelOrFallback) == .orderedSame
    }

    /// Own requests plus those raised by this chat's blocked workers — the supervisor's composer is
    /// where the user answers both, and a worker has no row to count them on.
    private var requests: Int {
        summary.pendingApprovalCount + (store.blockedWorkerCounts[summary.sessionID] ?? 0)
    }

    private var needsYou: Bool { summary.needsYou(blockedWorkers: store.blockedWorkerCounts) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: StatusStyle.symbol(summary.status, disposition: summary.disposition))
                .foregroundStyle(Palette.status(summary.status, disposition: summary.disposition))
                .font(.callout)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(summary.title)
                    .font(.callout.weight(needsYou ? .semibold : .medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                metadata
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { columnWidth = $0 }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
    }

    // MARK: Second line

    private var metadata: some View {
        HStack(spacing: 6) {
            if summary.favorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.yellow)
                    .accessibilityHidden(true)
            }
            if requests > 0 {
                Text("\(requests)")
                    .font(.caption2.bold().monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Palette.attention, in: Capsule())
                    .foregroundStyle(.white)
                    .fixedSize()
            }
            leadingText
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if summary.movedTo == nil, density != .minimal { badges }
            diff
        }
    }

    /// Where the chat lives and how long ago. A moved-away tombstone and an arrived-from chat keep
    /// their provenance notes (mesh P5).
    @ViewBuilder
    private var leadingText: some View {
        if let moved = summary.movedTo {
            // Moved to another Mac: the name is baked by the host, so the phone renders it directly.
            Label("Moved to \(moved.deviceName)", systemImage: "arrow.up.forward")
        } else if let arrived = summary.arrivedFrom {
            Label(showProjectName ? "\(summary.projectName) · from \(arrived.deviceName)"
                                  : "from \(arrived.deviceName)",
                  systemImage: "arrow.down.forward")
        } else {
            Text(placeLine)
        }
    }

    private var placeLine: String {
        let age = SessionAge.short(summary.lastTurnAt)
        guard showProjectName else { return age }
        // With more than one Mac connected, tag the owning Mac so the merged list stays
        // distinguishable (mesh P3); a single-Mac view just shows the project.
        if store.connectedHostCount > 1, let host = store.hostName(forSession: summary.sessionID) {
            return "\(summary.projectName) · \(host) · \(age)"
        }
        return "\(summary.projectName) · \(age)"
    }

    private var badges: some View {
        HStack(spacing: 5) {
            if summary.auto { Image(systemName: "bolt.fill").foregroundStyle(.secondary) }
            if orchestra { Image(systemName: "music.note.list").foregroundStyle(Palette.orchestra) }
            if summary.autoShip, density == .full {
                Image(systemName: "shippingbox.fill").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 10, weight: .semibold))
        .fixedSize()
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var diff: some View {
        if let diff = summary.diffStat, diff.filesChanged > 0 {
            HStack(spacing: 4) {
                Text("+\(diff.added.formatted())").foregroundStyle(Palette.success)
                Text("−\(diff.removed.formatted())").foregroundStyle(Palette.danger)
            }
            .font(.caption2.monospacedDigit())
            .fixedSize()
            .accessibilityHidden(true)
        }
    }

    private var accessibilityDescription: String {
        var parts = [summary.title]
        if summary.favorite { parts.append("Favorite") }
        parts.append(StatusStyle.label(summary.status, disposition: summary.disposition))
        if requests > 0 { parts.append(requests == 1 ? "1 request waiting" : "\(requests) requests waiting") }
        if showProjectName { parts.append(summary.projectName) }
        if let moved = summary.movedTo {
            parts.append("Moved to \(moved.deviceName)")
        } else {
            if summary.auto { parts.append("Auto-approving") }
            if orchestra { parts.append("Orchestra") }
            if summary.autoShip { parts.append("Autoship on") }
        }
        if let diff = summary.diffStat, diff.filesChanged > 0 {
            parts.append("\(diff.added) lines added, \(diff.removed) removed")
        }
        parts.append(SessionAge.short(summary.lastTurnAt) == "now" ? "just now"
                     : "\(SessionAge.short(summary.lastTurnAt)) ago")
        return parts.joined(separator: ", ")
    }
}

// MARK: - Row background

/// The Mac sidebar's row washes, mirrored: a breathing amber wash on a chat that's blocked on you,
/// and a steady green one on a chat that finished while you weren't looking. Applied as a
/// `listRowBackground`, in one of two forms:
///   • `inset: true` (the split sidebar) — a rounded, inset `RowPlate`: the wash lives inside a
///     continuous-corner shape with a gutter around it, a needs-you row also gets a fine amber
///     outline, and `selected` adds a neutral fill and an accent outline. No hard corners.
///   • `inset: false` (grouped lists) — the group's own surface with the same wash laid over it; the
///     group's rounded corners already contain it.
struct SessionRowWash: View {
    @EnvironmentObject var store: RemoteStore
    let summary: WireSessionSummary
    var selected = false
    var inset = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        let needs = summary.needsYou(blockedWorkers: store.blockedWorkerCounts)
        let unseen = !needs && store.unseenCompletion(summary)
        // Breathing amber (0.06 → 0.16 on a 1.3 s ease); a steady mid-tint under Reduce Motion.
        // A finished-while-you-were-away row is only a hint (most of a long list can be unseen at
        // once), so its green stays well below the amber of a row that is waiting on you.
        let level: Double = needs ? (reduceMotion ? 0.12 : (pulsing ? 0.16 : 0.06)) : 0.045
        let tint: Color? = needs ? Palette.attention : (unseen ? Palette.success : nil)
        Group {
            if inset {
                RowPlate(tint: tint, tintOpacity: level, selected: selected,
                         outline: needs ? Palette.attention.opacity(0.35) : nil)
            } else {
                ZStack {
                    Color(.secondarySystemGroupedBackground)  // the list row's normal surface
                    if let tint { tint.opacity(level) }
                }
            }
        }
        .animation(
            reduceMotion || !needs ? nil
                : .easeInOut(duration: 1.3).repeatForever(autoreverses: true),
            value: pulsing)
        .onAppear { pulsing = true }
    }
}
