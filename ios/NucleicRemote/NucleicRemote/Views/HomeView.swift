import SwiftUI
import HydrangeaProtocol

// MARK: - Page layout shared by Home, Projects, To-dos and Settings
//
// Radii come from `Surface` (Theme.swift) so a page card, a sidebar plate and a chip are one family.
// One rhythm for every page that is not a chat: 20 pt continuous-rounded cards on the
// secondary background, 16 pt between cards, a 20 pt page margin, and a column cap that grows with
// the window instead of centring a phone column in an open display.

enum PageLayout {
    /// Card corner radius — continuous, and concentric with the rounded glass controls and the
    /// display corners around it (a hard-cornered tinted rectangle is never used).
    static let cardRadius: CGFloat = Surface.cardRadius
    /// Gap between cards, in a column and between columns.
    static let gap: CGFloat = 16
    /// The single-column gap the phone layout always had (kept so compact pages do not shift).
    static let compactGap: CGFloat = 22
    static let margin: CGFloat = 20
    /// The narrowest a column may be before the page falls back to ONE column.
    static let minColumnWidth: CGFloat = 250
    /// The widest the page content grows: two comfortable columns on the open display.
    static let maxWidth: CGFloat = 920
}

/// Caps a grouped `Form` / `List` at `maxWidth` and centres it, never closer than a page margin to
/// either edge. (`readableScrollContent` in Layout.swift is the same cap without the minimum page
/// margin — it used to zero the content margin whenever the window was narrower than its cap, which
/// gave inset-grouped lists square, edge-to-edge rows; it now adds nothing in that case.) This keeps
/// at least `PageLayout.margin`, so the rows stay rounded cards.
private struct GroupedColumn: ViewModifier {
    let maxWidth: CGFloat
    @State private var width: CGFloat = 0
    @Environment(\.horizontalSizeClass) private var sizeClass

    @ViewBuilder
    func body(content: Content) -> some View {
        if sizeClass == .regular {
            // A horizontal safe-area padding, not a content margin: a grouped list insets its row
            // BACKGROUNDS from the safe area (that is how landscape cards clear the notch), but a
            // scroll-content margin only moved the text and left square, edge-to-edge row backgrounds.
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
                .safeAreaPadding(
                    .horizontal, max(PageLayout.margin, ((width - maxWidth) / 2).rounded(.down)))
        } else {
            // A phone / closed display: the list's own inset is already right.
            content
        }
    }
}

extension View {
    func groupedColumn(_ maxWidth: CGFloat = 640) -> some View { modifier(GroupedColumn(maxWidth: maxWidth)) }
}

/// A lifted card on a continuous rounded rectangle with a hairline edge — the page-level echo of
/// `CardBackground`, rounder and continuous.
struct PageCard: ViewModifier {
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        let shape = Surface.card
        content
            .padding(padding)
            .background(Color(.secondarySystemBackground), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
    }
}

extension View {
    func pageCard(padding: CGFloat = 16) -> some View { modifier(PageCard(padding: padding)) }
    /// Mark this child of a `ColumnFlow` as spanning every column.
    func spansColumns(_ spans: Bool = true) -> some View {
        layoutValue(key: SpansColumnsKey.self, value: spans)
    }
}

struct SpansColumnsKey: LayoutValueKey {
    static let defaultValue = false
}

/// Lays its children out in one column on a narrow page and in two even columns on a wide one,
/// flowing each child into the shorter column ("masonry"), so a dashboard of cards of different
/// heights stays balanced without hand-assigning cards to sides. A child marked `spansColumns()`
/// takes the full width on its own row. Children that resolve to nothing (a quota card with no data)
/// take no room and no gap.
///
/// A `Layout`, not a state-driven `if`: the column count follows the width the page is *proposed*,
/// so there is no first frame in the wrong shape, every child keeps its identity (and its
/// `@State` — a half-typed to-do survives a fold) when the page changes from one column to two.
struct ColumnFlow: Layout {
    var gap: CGFloat = PageLayout.gap
    var singleColumnGap: CGFloat = PageLayout.compactGap

    private func columnCount(for width: CGFloat) -> Int {
        width >= 2 * PageLayout.minColumnWidth + gap ? 2 : 1
    }

    private struct Arrangement {
        var frames: [CGRect]
        var height: CGFloat
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> Arrangement {
        let n = columnCount(for: width)
        let rowGap = n == 1 ? singleColumnGap : gap
        let columnWidth = (width - gap * CGFloat(n - 1)) / CGFloat(n)
        // `bottoms[c]` is the bottom of column c's last card; -rowGap means "empty", so the first
        // card lands at y = 0 without a special case.
        var bottoms = Array(repeating: -rowGap, count: n)
        var frames = Array(repeating: CGRect.zero, count: subviews.count)
        for (index, subview) in subviews.enumerated() {
            let spans = n == 1 || subview[SpansColumnsKey.self]
            let childWidth = spans ? width : columnWidth
            let size = subview.sizeThatFits(ProposedViewSize(width: childWidth, height: nil))
            guard size.height > 0.5 else { continue }
            if spans {
                let y = (bottoms.max() ?? -rowGap) + rowGap
                frames[index] = CGRect(x: 0, y: y, width: width, height: size.height)
                bottoms = Array(repeating: y + size.height, count: n)
            } else {
                let column = bottoms.indices.min { bottoms[$0] < bottoms[$1] } ?? 0
                let y = bottoms[column] + rowGap
                frames[index] = CGRect(
                    x: CGFloat(column) * (columnWidth + gap), y: y,
                    width: columnWidth, height: size.height)
                bottoms[column] = y + size.height
            }
        }
        return Arrangement(frames: frames, height: max(0, bottoms.max() ?? 0))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 380
        return CGSize(width: width, height: arrange(width: width, subviews: subviews).height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let arrangement = arrange(width: bounds.width, subviews: subviews)
        for (index, subview) in subviews.enumerated() {
            let frame = arrangement.frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

/// The mobile home dashboard — the phone's mirror of the Mac home (UX_MACOS §2): a greeting +
/// streak, a GitHub-style activity grid, rollup stat cards, a quick to-do peek, and a
/// start-chat composer (control scope).
struct HomeView: View {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel
    @Environment(\.shellKind) private var shell
    @Environment(\.verticalBarEdge) private var verticalBarEdge
    @Environment(\.horizontalSizeClass) private var homeSizeClass

    /// Whether the picker composer is open — the shared model's state (⌘N, the sidebar's compose
    /// button and every page's "New Chat" toolbar item set it), so it survives a fold / unfold.
    private var showNewChat: Binding<Bool> {
        Binding(
            get: { nav.newChat != nil && nav.newChat?.project == nil },
            set: { on in
                if on { nav.beginNewChat() } else if nav.newChat?.project == nil { nav.endNewChat() }
            })
    }

    private var counts: DashboardCounts { store.dashboard.counts }

    /// Sessions blocking on a human — the dashboard's "which session needs me?" answer (the Mac
    /// home §2). Uses turn disposition so a finished-the-work chat doesn't count; archived hidden.
    private var needsAttention: [WireSessionSummary] {
        let blockedWorkers = store.blockedWorkerCounts
        return store.liveSessions
            .filter { $0.needsYou(blockedWorkers: blockedWorkers) }
            .sorted { $0.lastTurnAt > $1.lastTurnAt }
    }
    /// Sessions actively working a turn — drives both the "In progress" stat card and the
    /// live list pinned above the to-dos.
    private var running: [WireSessionSummary] {
        store.liveSessions.filter { $0.status == .running }.sorted { $0.lastTurnAt > $1.lastTurnAt }
    }
    /// Outstanding to-dos — everything not yet done (open + dispatched), matching the count the
    /// To-dos tab lists. The Mac surfaces this elsewhere on its home; the phone gets a stat card.
    private var openTodoCount: Int { store.dashboard.todos.filter { $0.status != .done }.count }
    private var activityByDay: [Date: Int] {
        Dictionary(store.dashboard.activity.map { (Calendar.current.startOfDay(for: $0.day), $0.count) },
                   uniquingKeysWith: +)
    }
    /// Tokens used per day — the activity grid's primary intensity signal (falls back to message
    /// count for days without recorded usage). Mirrors the Mac home.
    private var tokensByDay: [Date: Int] {
        Dictionary(store.dashboard.activity.map { (Calendar.current.startOfDay(for: $0.day), $0.tokens) },
                   uniquingKeysWith: +)
    }

    /// Current activity streak with streak freezes folded in — the run of consecutive active
    /// days, where a banked freeze (one earned per five days) bridges a missed day. Shared with
    /// the Mac via `StreakState`, so both devices report the same streak and frozen days.
    private var streakState: StreakState {
        StreakState.compute(activityByDay: activityByDay)
    }

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        case 17..<22: "Good evening"
        default: "Hello"
        }
    }

    var body: some View {
        // Computed once and threaded down so the badge and grid agree on the streak and which
        // days a freeze bridged.
        let streak = streakState
        return NavigationStack(path: $nav.homePath) {
            ScrollView {
                VStack(alignment: .leading, spacing: PageLayout.compactGap) {
                    // Greeting + subtitle beside the streak badge and the service-status pill. On a
                    // narrow window (a closed Duo, ~380 pt) the greeting used to wrap to two lines
                    // beside the badge ("Good / afternoon"); it now keeps one line and the badges
                    // drop beneath it whenever the two don't fit side by side.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(greeting).font(.largeTitle.bold()).lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }
                            Spacer(minLength: 12)
                            VStack(alignment: .trailing, spacing: 8) {
                                if streak.streak > 0 { StreakBadge(days: streak.streak, freezes: streak.availableFreezes) }
                                // The Mac's service-status pill, fed by the dashboard projection.
                                StatusFeedPill(feeds: store.dashboard.statusFeeds)
                            }
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(greeting).font(.largeTitle.bold()).lineLimit(1).minimumScaleFactor(0.7)
                                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                            }
                            HStack(alignment: .center, spacing: 12) {
                                if streak.streak > 0 { StreakBadge(days: streak.streak, freezes: streak.availableFreezes) }
                                StatusFeedPill(feeds: store.dashboard.statusFeeds)
                                Spacer(minLength: 0)
                            }
                        }
                    }

                    // The dashboard's cards. One column on a phone and a closed display; two even
                    // columns once the page is wide enough for them (the open display, beside the
                    // sidebar or with it hidden) — see `ColumnFlow`. What needs you, and what is
                    // running, read as full-width rows (a chat title deserves the width) above the
                    // two columns of glanceable cards.
                    ColumnFlow {
                        // "Which session needs me?" — pinned above everything when a chat is blocking
                        // on you (an approval or your next prompt), so it leads the dashboard.
                        if !needsAttention.isEmpty {
                            NeedsAttentionSection(sessions: needsAttention).spansColumns()
                        }

                        if !running.isEmpty { InProgressSessions(sessions: running).spansColumns() }

                        statCards.spansColumns()

                        // The Mac's usage gauges (5-hour / weekly windows); hidden when the host
                        // doesn't project usage. Codex's card follows, shown once a Codex chat
                        // reports, then Grok's once the host's poll finds a grok login.
                        QuotaCard(usage: store.dashboard.usage)
                        CodexQuotaCard(usage: store.dashboard.codexUsage)
                        GrokQuotaCard(usage: store.dashboard.grokUsage)

                        VStack(alignment: .leading, spacing: 12) {
                            Text("Activity").font(.headline)
                            ActivityGrid(
                                activityByDay: activityByDay, tokensByDay: tokensByDay,
                                frozenDays: streak.frozenDays)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .pageCard()

                        // Fleet activity (mesh casting): the merged cross-host feed's newest three
                        // rows, with "See all" pushing the full list. Renders offline from the cache.
                        RecentActivitySection()

                        QuickTodos()
                    }
                }
                .padding(.horizontal, PageLayout.margin)
                .padding(.bottom, PageLayout.margin)
                // The greeting stands in for the page's large title (same 34pt bold font), and the
                // page's "New Chat" toolbar item keeps a real bar row above it, so the greeting
                // follows that row directly, as the other pages' large titles do. With the bars
                // vertical on a closed Duo there is no row above the page (the toolbar is in the
                // side column), so it keeps the deliberate top margin instead of starting at the
                // display's rounded corners; on the open display the sidebar toggle's row sits above
                // it, so it follows that row closely.
                .padding(.top, verticalBarEdge != nil ? (homeSizeClass == .regular ? 12 : TopMargin.barless) : 20)
                // Cap + center the dashboard so it reads like the Mac home rather than a stretched
                // phone; wide enough for two columns, a no-op at phone width.
                .readableColumn(PageLayout.maxWidth)
            }
            // The greeting is the page's visual title, but the bar needs a real (inline) title of
            // its own: a title-less bar is not drawn, and with it the "New Chat" toolbar item.
            .navigationTitle("Home")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { store.refreshSessions() }
            // Chats opened from this page push on the Home stack (compact); the regular shell
            // selects them in the sidebar instead (see `SessionLink`).
            .navigationDestination(for: SessionID.self) { id in
                SessionDetailView(sessionID: id)
            }
            // "New Chat" (a toolbar item on every pose) opens the glass composer; ⌘N opens the same.
            // The structure is identical in every shell — only whether it is *enabled* changes — so
            // a fold / unfold never swaps this page's identity. Enabled in the split; the compact
            // shell hosts the composer itself, over its tab view.
            .toolbar { NewChatToolbarItem() }
            .newChatAffordance(isPresented: showNewChat, enabled: shell == .regular)
        }
    }

    private var subtitle: String {
        if counts.chats == 0 { return "Start a chat below to get going." }
        let p = counts.projects == 1 ? "project" : "projects"
        return "\(counts.activeChats) active of \(counts.chats) chats · \(counts.projects) \(p)"
    }

    /// The six rollups as ONE grouped card, divided by hairlines, rather than six separate tiles:
    /// one row of six when the page is wide, and the phone's two rows of three when it is narrow —
    /// enough room per cell for "In progress" and full token counts to render without wrapping.
    /// `ViewThatFits` picks the first arrangement whose minimum width fits (no state in here, so
    /// choosing between them loses nothing).
    private var statCards: some View {
        ViewThatFits(in: .horizontal) {
            statStrip(columns: 6).frame(minWidth: 520)
            statStrip(columns: 3)
        }
        .pageCard(padding: 4)
    }

    private var stats: [StatCell] {
        [
            StatCell(values: ["\(counts.projects)"], label: "Projects", icon: "folder"),
            StatCell(values: ["\(running.count)"], label: "In progress", icon: "circle.lefthalf.filled"),
            StatCell(values: ["\(counts.activeChats)"], label: "Active", icon: "bolt"),
            StatCell(values: ["\(openTodoCount)"], label: "To-dos", icon: "checklist"),
            StatCell(values: ["\(counts.messages)"], label: "Messages", icon: "paperplane"),
            StatCell(values: TokenCount.adaptiveCandidates(counts.tokens), label: "Tokens",
                     icon: "text.word.spacing"),
        ]
    }

    private func statStrip(columns: Int) -> some View {
        let cells = stats
        return VStack(spacing: 0) {
            ForEach(Array(stride(from: 0, to: cells.count, by: columns)), id: \.self) { start in
                if start > 0 { Divider().padding(.horizontal, 12) }
                HStack(spacing: 0) {
                    ForEach(Array(cells[start..<min(start + columns, cells.count)].enumerated()),
                            id: \.element.label) { offset, cell in
                        if offset > 0 { Divider().frame(height: 40) }
                        cell
                    }
                }
            }
        }
    }
}

/// The dashboard's attention list: chats blocking on you (an approval or your next prompt),
/// pinned at the very top. Tapping a row drops into that session. Header tinted in the attention
/// colour so it reads as urgent, matching the Mac home's "Needs attention" lead.
private struct NeedsAttentionSection: View {
    let sessions: [WireSessionSummary]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Needs you", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(Palette.attention)
                Spacer()
                Text("\(sessions.count)")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Palette.attention)
            }
            ForEach(sessions.prefix(6), id: \.sessionID) { summary in
                SessionLink(sessionID: summary.sessionID, compactValue: summary.sessionID) {
                    SessionRow(summary: summary)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
        .overlay(
            RoundedRectangle(cornerRadius: PageLayout.cardRadius, style: .continuous)
                .strokeBorder(Palette.attention.opacity(0.35), lineWidth: 1))
    }
}

/// Live peek at sessions actively running a turn, pinned above the to-do list on Home. Tapping
/// a row drops into the session transcript.
private struct InProgressSessions: View {
    let sessions: [WireSessionSummary]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("In progress").font(.headline)
                Spacer()
                Text("\(sessions.count)").foregroundStyle(.secondary)
            }
            ForEach(sessions.prefix(4), id: \.sessionID) { summary in
                SessionLink(sessionID: summary.sessionID, compactValue: summary.sessionID) {
                    SessionRow(summary: summary)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
    }
}

/// One cell of the rollup strip: an accent glyph, the value, and what it counts.
private struct StatCell: View {
    /// Candidate renderings of the value, widest first: the cell shows the fullest one its width
    /// allows (via `ViewThatFits`) and falls back to the narrowest. A single entry for the plain
    /// integer cells; several for the token cell, so a wide cell shows more digits than "1.6B".
    let values: [String]
    let label: String
    let icon: String

    init(values: [String], label: String, icon: String) {
        self.values = values.isEmpty ? [""] : values
        self.label = label
        self.icon = icon
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: icon).font(.callout).foregroundStyle(Palette.accent)
            // Show the fullest value the cell's width fits, shrinking toward the compact form when
            // narrow; ViewThatFits renders the last candidate if none fit, so it never overflows.
            ViewThatFits(in: .horizontal) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    Text(value).font(.title2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                }
            }
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

/// A lightning bolt whose charge grows with the streak (mirrors the Mac StreakBadge).
struct StreakBadge: View {
    let days: Int
    /// Streak freezes in reserve (one per five days), shown as a small snowflake tally.
    var freezes: Int = 0
    private var intensity: Double { min(1, Double(max(0, days - 1)) / 20) }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 18 + 8 * intensity))
                .foregroundStyle(
                    LinearGradient(colors: [
                        Color(hue: 0.55 - 0.05 * intensity, saturation: 0.5 + 0.2 * intensity, brightness: 1),
                        Color(hue: 0.60, saturation: 0.85 + 0.15 * intensity, brightness: 1),
                    ], startPoint: .top, endPoint: .bottom))
                .shadow(color: Color(hue: 0.56, saturation: 0.85, brightness: 1).opacity(0.3 + 0.5 * intensity),
                        radius: 1 + 6 * intensity)
            VStack(alignment: .leading, spacing: -2) {
                Text("\(days)").font(.headline.monospacedDigit())
                Text("day streak").font(.caption2).foregroundStyle(.secondary)
            }
            if freezes > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "snowflake")
                    Text("\(freezes)").monospacedDigit()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.frozen)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color(.secondarySystemBackground), in: Capsule())
    }
}

/// GitHub-style activity grid: columns = weeks (old→new), rows = Sun…Sat.
struct ActivityGrid: View {
    let activityByDay: [Date: Int]
    /// Tokens used per day — the primary intensity signal; days absent here fall back to their
    /// message count (mirrors the Mac grid via `ActivityShading`).
    var tokensByDay: [Date: Int] = [:]
    /// Missed days a streak freeze kept alive — drawn in the frozen blue rather than the
    /// empty-day gray (mirrors the Mac grid).
    var frozenDays: Set<Date> = []
    private let cell: CGFloat = 13
    private let gap: CGFloat = 3

    var body: some View {
        GeometryReader { geo in
            let weeks = max(8, Int((geo.size.width + gap) / (cell + gap)))
            grid(weeks: weeks)
        }
        .frame(height: cell * 7 + gap * 6)
    }

    private func grid(weeks: Int) -> some View {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today)
        let startOfWeek = cal.date(byAdding: .day, value: -(weekday - 1), to: today)!
        let gridStart = cal.date(byAdding: .day, value: -7 * (weeks - 1), to: startOfWeek)!
        // Brightness relative to *this user's* activity, outliers excluded so a few marathon
        // days don't crush the everyday range. Shades by tokens-per-day, falling back to message
        // count for days without recorded usage. Computed once for the whole grid (mirrors Mac).
        let shading = ActivityShading(tokensByDay: tokensByDay, messagesByDay: activityByDay)
        return HStack(alignment: .top, spacing: gap) {
            ForEach(0..<weeks, id: \.self) { col in
                VStack(spacing: gap) {
                    ForEach(0..<7, id: \.self) { row in
                        let date = cal.date(byAdding: .day, value: col * 7 + row, to: gridStart)!
                        let isFuture = date > today
                        let isFrozen = !isFuture && frozenDays.contains(date)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(isFuture ? Color.clear
                                : isFrozen ? Palette.frozen
                                : Palette.activity(intensity: shading.intensity(
                                    tokens: tokensByDay[date] ?? 0, messages: activityByDay[date] ?? 0)))
                            .frame(width: cell, height: cell)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
