import SwiftUI
import AppKit
import NucleicCore

/// The three things the sidebar column can show. Each mode owns the *entire* column below the
/// switcher, not just a block at the top: "Sessions" is the default (recent chats across every
/// project, then the per-project chat tree); "Version" is the branch / pull-request view; and
/// "Control" is the machine — Hydrangea, VMs, and containers — plus the Control subsystem's
/// autoship, file locks, and intercepted command activity.
///
/// Raw values are persisted (`nucleic.sidebar.mode`), so renaming a case renames its stored
/// value; the key itself is new, and an unrecognized stored value falls back to `.sessions`.
enum SidebarMode: String, CaseIterable, Identifiable {
    case sessions
    case version
    case control

    var id: String { rawValue }

    /// Left-to-right position in the switcher. The column's swap animation slides toward the
    /// segment you tapped, so it needs to know which side of the current tab the new one sits on.
    var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    var title: String {
        switch self {
        case .sessions: "Sessions"
        case .version: "Version"
        case .control: "Control"
        }
    }

    var icon: String {
        switch self {
        case .sessions: "square.3.layers.3d"
        case .version: "arrow.triangle.branch"
        case .control: "lock.shield"
        }
    }

    /// The omnisearch field's prompt while this tab owns the column. The search filters only
    /// what the visible tab shows, so the placeholder names that tab's own content.
    var searchPlaceholder: String {
        switch self {
        case .sessions: "Search chats & to-dos"
        case .version: "Search branches & PRs"
        case .control: "Search containers & locks"
        }
    }
}

/// A compact bordered segmented control that drives `SidebarMode` — and, with it, the whole
/// sidebar column. Every segment shows its icon *and* label at all times; the selected one gets a
/// neutral rounded-rect fill that slides between segments (`matchedGeometryEffect`). The Control
/// segment keeps the glanceable signal its old toolbar button had: its icon takes on an amber
/// alarm glow and tint on a genuine file-lock deadlock.
struct SidebarModeSwitcher: View {
    let mode: SidebarMode
    /// A wait-for cycle the lock queue can't clear itself — lights the Control segment amber.
    var deadlocked: Bool
    /// Pull requests waiting on the signed-in user across every project — the count the Version
    /// segment carries as a badge, and the same set the tab's "Needs Attention" block lists: a
    /// review requested of you, a PR handed back, one ready to land, one assigned to you. `0` (the
    /// default, and what an unresolved GitHub identity always yields) shows nothing at all: the
    /// segment never wears an empty circle.
    var needsAttention: Int = 0
    var onSelect: (SidebarMode) -> Void

    @Namespace private var pill
    @Environment(\.appPalette) private var palette

    var body: some View {
        // `SegmentWidths`, not a plain `HStack`: an HStack of `maxWidth: .infinity` segments splits
        // the bar into exact thirds, and a third isn't wide enough for "Version" *plus* its
        // attention badge — the label truncated to "Versi…" the moment a count appeared, while the
        // two segments beside it sat on slack they weren't using. The layout hands that slack to
        // whichever segment needs it and otherwise lays out identical thirds.
        SegmentWidths(spacing: 2) {
            ForEach(SidebarMode.allCases) { segment($0) }
        }
        // Resolve the bar's own frame *before* its segments are laid out inside it. Everything
        // above this bar can animate — the update banner opening above the header, the tab
        // carousel's slide, any `withAnimation` in the sidebar — and an in-flight ancestor
        // animation is otherwise resolved by every descendant that reads ancestor geometry, which
        // is how the segments came to launch in from wherever the bar used to be. With the group,
        // the bar moves as one piece and its contents are simply drawn at the frame it landed on.
        .geometryGroup()
        // `.frame(maxWidth: .infinity)` goes *after* the padding, not before it. Before it, the
        // frame takes the full offered width and then `.padding(3)` grows the box 3pt beyond it on
        // each side — a bleed the enclosing List row used to clip away, and which paints over the
        // column's edges now that the switcher is pinned above the lists instead of inside one.
        .padding(3)
        .frame(maxWidth: .infinity)
        .background(AppTheme.surface, in: .rect(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    @ViewBuilder
    private func segment(_ m: SidebarMode) -> some View {
        let selected = mode == m
        Button { onSelect(m) } label: {
            HStack(spacing: 5) {
                icon(m)
                // `.subheadline` rather than `.caption`: at caption's 10pt these three labels
                // land on sub-pixel stem widths once a non-Retina external display scales them,
                // which reads as a soft blur. A point larger puts them back on a weight the
                // rasterizer can render crisply, and still sits below the row titles below.
                // Truncating, not `.fixedSize()`: three labels share a fixed-width column, and a
                // label that refuses to compress doesn't shrink the bar — it makes the bar wider
                // than the column it sits in. `SegmentWidths` keeps that a last resort by giving
                // each segment its full ideal width whenever the three of them fit.
                Text(m.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                badge(m)
            }
            .padding(.vertical, 5)
            // Deliberately tighter than the vertical padding: at a comfortable column width the
            // segment's `maxWidth: .infinity` frame swallows it and it's invisible, so all it
            // really sets is how narrow the column can get before the labels start truncating.
            .padding(.horizontal, 6)
            // Fills whatever width `SegmentWidths` hands this segment — an equal share of the bar
            // unless a badge pushes this one past it — so the three of them span the column and
            // line their edges up with the session rows below.
            //
            // Under an *unspecified* proposal (which is how the layout measures each segment's
            // ideal width) this frame is transparent and reports the content's own width, so
            // adding it here doesn't make every segment claim infinite ideal width.
            .frame(maxWidth: .infinity)
            .foregroundStyle(selected ? AppTheme.switcherSelectedText : tint(m))
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.12))
                        .matchedGeometryEffect(id: "switcherPill", in: pill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText(m))
    }

    private func icon(_ m: SidebarMode) -> some View {
        // A file-lock deadlock lights the Control segment with an amber bloom, so the glow + tint
        // carry the signal without replacing its normal lock-shield glyph.
        SidebarSwitcherIcon(
            symbol: m.icon, alarm: m == .control && deadlocked, glow: palette.attention)
    }

    /// The Version segment's attention count. Sized like the pills in the tab below it (caption2 in
    /// a tinted capsule) and capped at "9+": the segment shares a fixed-width column with two
    /// others, and while `SegmentWidths` now buys this one the room its badge needs, that room
    /// comes out of its neighbours — a count that grows without bound would eventually spend more
    /// than they have and put every label into truncation.
    @ViewBuilder
    private func badge(_ m: SidebarMode) -> some View {
        if m == .version, needsAttention > 0 {
            Text(needsAttention > 9 ? "9+" : "\(needsAttention)")
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(palette.attention.opacity(0.16), in: .capsule)
                // Set inside the segment's own `foregroundStyle`, so the count keeps its amber
                // whether or not the segment is selected.
                .foregroundStyle(palette.attention)
        }
    }

    /// Idle-segment tint: amber on a lock deadlock, otherwise the sidebar's soft label gray.
    private func tint(_ m: SidebarMode) -> Color {
        if m == .control, deadlocked { return palette.attention }
        return AppTheme.softText
    }

    private func helpText(_ m: SidebarMode) -> String {
        switch m {
        case .sessions:
            return "Recent chats and every project's chats"
        case .version:
            // "waiting on you", not "waiting on your review": the count covers everything the
            // Needs Attention block does, and three of those four states aren't reviews.
            return needsAttention > 0
                ? "Branches and pull requests — \(needsAttention) waiting on you"
                : "Branches, pull requests, and promotion"
        case .control:
            return deadlocked
                ? "Nucleic Control — file-lock deadlock detected; release one holder to break it"
                : "Nucleic Control — Hydrangea, VMs, containers, autoship, file locks, and git activity"
        }
    }
}

/// One segment's glyph, plus the amber bloom the Control segment wears while a file-lock deadlock
/// is outstanding.
///
/// The bloom is computed per frame from `TimelineView`'s date rather than run as an animation, and
/// the view refuses any animation arriving from an ancestor, so no animatable attribute exists
/// anywhere in this subtree. That is the whole point, and it is the same lesson `OrchestraHalo`
/// records: a forever-repeating pulse — here `.phaseAnimator([false, true])`, which cycles whether
/// or not there is anything to report — stays in flight permanently, and an in-flight animation
/// attaches to every animatable property below it, *including the glyph's own position*. Every
/// relayout of the bar was therefore swept into that 1.6s ease: on a window opening, and on a live
/// resize while the split view settled the column, the labels snapped to their new positions while
/// the three icons slid after them from wherever they had been. Off the clock there is nothing to
/// interpolate — the glyph is drawn wherever the layout put it, on the frame the layout put it on.
///
/// The clock is stopped outright whenever there is no deadlock (and under Reduce Motion), so the
/// ordinary sidebar costs no timeline wakeups at all.
private struct SidebarSwitcherIcon: View {
    let symbol: String
    /// A wait-for cycle the lock queue can't clear itself.
    let alarm: Bool
    /// The palette's attention amber — passed in rather than read here so the environment lookup
    /// stays with the switcher that owns the rest of the segment's styling.
    let glow: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One full breath and back, matching the 1.6s ease each half of the old phase animator ran.
    private static let period: TimeInterval = 3.2
    /// How bright the bloom gets at the crest. Its floor is 0 — the icon itself never dims, so the
    /// glow only ever adds light on top of the glyph's normal brightness.
    private static let peak: Double = 0.5

    /// When the current deadlock started, so the breath begins at the resting baseline as the
    /// alarm arrives rather than cutting in wherever the wall clock happens to be.
    @State private var armed = Date()

    var body: some View {
        // 30fps reads as continuous for a slow ambient glow (the same reasoning as the orchestra
        // halo) at half the timeline wakeups.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !alarm || reduceMotion)) { context in
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .shadow(color: alarm ? glow.opacity(bloom(at: context.date)) : .clear,
                        radius: alarm ? 1 : 0)
        }
        // Refuse animations inherited from an ancestor transaction too: nothing elsewhere in the
        // sidebar may interpolate this glyph's position, whatever transaction it opens.
        .transaction { $0.animation = nil }
        .onChange(of: alarm) { _, nowAlarmed in if nowAlarmed { armed = Date() } }
    }

    /// Where the bloom is in its breath: 0 at the glyph's normal brightness, `peak` at the crest.
    /// A smoothstep triangle, which eases into and out of both ends the way the `easeInOut`
    /// autoreverse it replaced did, and so lingers at the baseline between breaths.
    private func bloom(at date: Date) -> Double {
        guard alarm else { return 0 }
        // Under Reduce Motion the deadlock still reads amber — the bloom just holds mid-breath
        // instead of moving.
        guard !reduceMotion else { return Self.peak / 2 }
        let elapsed = max(0, date.timeIntervalSince(armed))
        let phase = elapsed.truncatingRemainder(dividingBy: Self.period) / Self.period
        let triangle = phase < 0.5 ? phase * 2 : (1 - phase) * 2
        return triangle * triangle * (3 - 2 * triangle) * Self.peak
    }
}

/// A row of segments that share the full width, but *not* blindly equally: a segment wanting more
/// than its equal share — the Version tab once its attention badge appears — is topped up out of
/// the slack its neighbours aren't using.
///
/// Equal shares are still the resting state, so a bar whose segments all fit lays out exactly as
/// `HStack { … .frame(maxWidth: .infinity) }` did. Only when a segment overflows its share does
/// anything move, and then only as far as the surplus allows: if the segments genuinely can't all
/// fit, every one of them lands on its own ideal width or below and the labels truncate as before.
struct SegmentWidths: Layout {
    var spacing: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        let gaps = spacing * CGFloat(max(0, subviews.count - 1))
        let ideal = ideals.reduce(0) { $0 + $1.width } + gaps
        // Span the offered width when there is one — this bar is meant to fill the sidebar column,
        // not shrink to its labels. `.infinity` (an unspecified-width proposal is nil, but an
        // `.infinity` one isn't) would otherwise be reported straight back as an ideal size.
        let width = proposal.width.map { $0.isFinite ? $0 : ideal } ?? ideal
        return CGSize(width: width, height: ideals.map(\.height).max() ?? 0)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        let gaps = spacing * CGFloat(subviews.count - 1)
        let widths = Self.widths(
            ideals: subviews.map { $0.sizeThatFits(.unspecified).width },
            available: max(0, bounds.width - gaps))
        for (subview, slot) in zip(subviews, Self.slots(widths: widths, from: bounds.minX, spacing: spacing)) {
            subview.place(
                at: CGPoint(x: slot.x, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: slot.width, height: bounds.height))
        }
    }

    /// One segment's placed frame: where its leading edge sits, and how wide it was proposed.
    struct Slot: Equatable {
        var x: CGFloat
        var width: CGFloat
    }

    /// Turns the split above into placed slots, snapped to whole points.
    ///
    /// The bar's width is not guaranteed to be integral: the sidebar column is pinned to a fixed
    /// width, but a window can be resized to a fractional one and the split view hands its panes
    /// whatever is left over while it settles. An even three-way split of a fractional bar puts
    /// every segment's *centred* contents on a fractional offset, and since each segment's icon and
    /// label are centred in their share, that lands the glyphs between pixels — they shimmer, and
    /// they drift by a fraction of a point as the width changes under them. Snapping each edge
    /// makes any two bar widths inside the same one-point band lay out identically, so the icons
    /// hold still through a resize instead of creeping with it.
    ///
    /// Edges are snapped, not widths, so the slots stay flush: one segment's trailing edge is the
    /// next one's leading edge less the gap, and rounding can never open a seam or an overlap.
    /// (That holds for a whole-point `spacing`, which is the only kind this bar uses.)
    static func slots(widths: [CGFloat], from origin: CGFloat, spacing: CGFloat) -> [Slot] {
        var edge = origin
        return widths.map { width in
            let leading = edge.rounded()
            let trailing = (edge + width).rounded()
            edge += width + spacing
            return Slot(x: leading, width: max(0, trailing - leading))
        }
    }

    /// Splits `available` across segments of the given ideal widths. Everyone starts on an equal
    /// share; segments that overflow theirs are then topped up, in proportion to how much they're
    /// short, out of what the segments sitting below their share have spare. The widths always sum
    /// to `available`, so the bar spans its column whichever branch is taken.
    ///
    /// Split out of `placeSubviews` because it's the whole behaviour and it's testable on its own —
    /// `SegmentWidthsTests` pins the "badge steals from its neighbours" case that motivated it.
    static func widths(ideals: [CGFloat], available: CGFloat) -> [CGFloat] {
        guard !ideals.isEmpty else { return [] }
        let equal = available / CGFloat(ideals.count)
        var widths = Array(repeating: equal, count: ideals.count)

        // Per segment these are mutually exclusive: it either wants more than its share or has
        // some of its share going spare.
        let shortfalls = ideals.map { max(0, $0 - equal) }
        let spares = ideals.map { max(0, equal - $0) }
        let wanted = shortfalls.reduce(0, +)
        let spare = spares.reduce(0, +)
        // `min` is what makes the no-room case degrade gracefully rather than overflow the bar:
        // the needy segments divide up the surplus that actually exists and truncate from there.
        let moved = min(wanted, spare)
        guard moved > 0 else { return widths }

        for i in widths.indices {
            if shortfalls[i] > 0 { widths[i] += moved * (shortfalls[i] / wanted) }
            if spares[i] > 0 { widths[i] -= moved * (spares[i] / spare) }
        }
        return widths
    }
}
