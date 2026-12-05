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
    // survives a fold / unfold, and so the tab bar can hide off the same state.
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
                            Section(group.title.uppercased()) {
                                ForEach(group.rows, id: \.sessionID) { summary in
                                    sessionRow(summary)
                                }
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
                                    HStack(spacing: 6) {
                                        Text("Archived (\(archivedSessions.count))")
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .rotationEffect(.degrees(archivedExpanded ? 90 : 0))
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { store.refreshSessions() }
                    .compactTabBarInset()
                }
            }
            .navigationTitle("Sessions")
            .navigationDestination(for: SessionID.self) { id in
                SessionDetailView(sessionID: id)
            }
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
        .listRowBackground(SessionRowWash(summary: summary))
        .swipeActions(edge: .leading) {
            Button {
                store.setFavorite(summary.sessionID, !summary.favorite)
            } label: {
                Label("Favorite", systemImage: summary.favorite ? "star.slash" : "star.fill")
            }.tint(.yellow)
            // "Mark Done" rides behind Favorite deliberately. The leading edge's *first* button is
            // also its full-swipe action, and marking done is the same declaration the classifier
            // makes — on an autoship-armed chat it enqueues the merge — so it must take a
            // deliberate tap, not a flick. Favorite keeps the full swipe it always had.
            if store.canMarkDone(summary) {
                Button {
                    store.markSessionDone(summary.sessionID)
                } label: {
                    Label("Mark Done", systemImage: "checkmark.circle")
                }.tint(Palette.success)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                store.deleteSession(summary.sessionID)
            } label: { Label("Delete", systemImage: "trash") }
            Button {
                store.setArchived(summary.sessionID, !summary.archived)
            } label: {
                Label(summary.archived ? "Unarchive" : "Archive",
                      systemImage: summary.archived ? "tray.and.arrow.up" : "archivebox")
            }.tint(.gray)
        }
    }
}

struct SessionRow: View {
    @EnvironmentObject var store: RemoteStore
    let summary: WireSessionSummary
    /// Show the project name as subtext. Suppressed when the row already lives inside
    /// its project's own section (e.g. `ProjectDetailView`), where the name is redundant.
    var showProjectName = true

    /// Whether Orchestra is latched on (the effort carries the sentinel).
    private var orchestra: Bool {
        guard let effort = summary.effort else { return false }
        return effort.caseInsensitiveCompare(store.modelCatalog.orchestraSentinelOrFallback) == .orderedSame
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: StatusStyle.symbol(summary.status, disposition: summary.disposition))
                .foregroundStyle(Palette.status(summary.status, disposition: summary.disposition))
                .font(.title3)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if summary.favorite {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    }
                    Text(summary.title).font(.body.weight(.medium)).lineLimit(1)
                    // The same trailing markers the Mac sidebar row carries: auto-approval
                    // bolt, Orchestra note, autoship box. Suppressed on a moved-away tombstone.
                    if summary.movedTo == nil {
                        if summary.auto {
                            Image(systemName: "bolt.fill").font(.caption2).foregroundStyle(Palette.accent)
                        }
                        if orchestra {
                            Image(systemName: "music.note.list").font(.caption2).foregroundStyle(Palette.orchestra)
                        }
                        if summary.autoShip {
                            Image(systemName: "shippingbox.fill").font(.caption2).foregroundStyle(Palette.accent)
                        }
                    }
                }
                if let moved = summary.movedTo {
                    // Moved to another Mac (mesh P5): the name is baked by the host, so the phone
                    // renders it directly without needing to know that Mac itself.
                    Label("Moved to \(moved.deviceName)", systemImage: "arrow.up.forward")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if let arrived = summary.arrivedFrom {
                    // Arrived from another Mac (mesh P5) — subtle provenance, with the project name
                    // folded in when it would otherwise show.
                    Label(showProjectName ? "\(summary.projectName) · from \(arrived.deviceName)"
                                          : "from \(arrived.deviceName)",
                          systemImage: "arrow.down.forward")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if showProjectName {
                    // With more than one Mac connected, tag the owning Mac so the merged list stays
                    // distinguishable (mesh P3); a single-Mac view just shows the project.
                    if store.connectedHostCount > 1, let host = store.hostName(forSession: summary.sessionID) {
                        Text("\(summary.projectName) · \(host)").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(summary.projectName).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                // Own requests plus those raised by this chat's blocked workers — the supervisor's
                // composer is where the user answers both, and a worker has no row to count them on.
                let requests = summary.pendingApprovalCount + (store.blockedWorkerCounts[summary.sessionID] ?? 0)
                if requests > 0 {
                    Text("\(requests)")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Palette.attention, in: Capsule())
                        .foregroundStyle(.white)
                }
                if let diff = summary.diffStat, diff.filesChanged > 0 {
                    Text("+\(diff.added)/−\(diff.removed)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// The Mac sidebar's row washes, mirrored: a breathing amber fill on a chat that's blocked on
/// you, and a steady green fill on a chat that finished while you weren't looking. Applied as
/// a `listRowBackground` so the wash sits under the whole row.
struct SessionRowWash: View {
    @EnvironmentObject var store: RemoteStore
    let summary: WireSessionSummary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Color(.secondarySystemGroupedBackground)  // the list row's normal surface
            if summary.needsYou(blockedWorkers: store.blockedWorkerCounts) {
                // Breathing amber (0.10 → 0.30 on a 1.3s ease, matching the Mac); a steady
                // mid-tint under Reduce Motion.
                Palette.attention.opacity(reduceMotion ? 0.18 : (pulsing ? 0.30 : 0.10))
                    .animation(
                        reduceMotion ? nil
                            : .easeInOut(duration: 1.3).repeatForever(autoreverses: true),
                        value: pulsing)
                    .onAppear { pulsing = true }
            } else if store.unseenCompletion(summary) {
                Palette.success.opacity(0.18)
            }
        }
    }
}
