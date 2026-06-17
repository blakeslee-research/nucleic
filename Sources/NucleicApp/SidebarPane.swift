import SwiftUI

// Shared design pattern for the three swappable sidebar panes — Recents, Intelligence (AI),
// and Interlock (locks) — so they read and render identically. Each pane opens with a
// one-line summary header (an accent glyph, a terse status line, and an optional trailing
// control) over a divider, then a body of cards.
//
// Recents flows its session rows directly into the sidebar List's own scroll (so they keep
// their swipe actions and selection) and is hard-capped at eight rows in the data layer
// (`recentSummaries(limit:)`); it never scrolls on its own, since every session is also listed
// in the project tree just below. It therefore uses only `SidebarPaneHeader`.
//
// The queue panes are each a single List row built from `SidebarPane`: a header over a body
// (`SidebarPaneScroll`) that shrinks to fit its cards up to an eight-card cap, then scrolls
// within that cap (their contents aren't shown anywhere else). The cap is eight session-card
// heights, matching the Recents section.

/// The summary header shared by every pane: accent glyph, status line, optional trailing
/// control, and a divider beneath. Recents uses this on its own; the queue panes get it via
/// `SidebarPane`.
struct SidebarPaneHeader<Trailing: View>: View {
    @Environment(\.appPalette) private var palette
    let icon: String
    let summary: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.caption).foregroundStyle(palette.accent)
                Text(summary)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                trailing()
            }
            // Align with the session rows' content inset (8) so the line sits over the rows,
            // not in a narrow stripe.
            .padding(.horizontal, 8).padding(.vertical, 10)
            Divider()
                // Match the 10pt above the divider (the header's bottom inset) so every pane
                // has the same padding on both sides of its divider. The bodies below add no
                // top inset of their own, so this is the single source of the divider gap.
                .padding(.bottom, 10)
        }
    }
}

extension SidebarPaneHeader where Trailing == EmptyView {
    init(icon: String, summary: String) {
        self.init(icon: icon, summary: summary, trailing: { EmptyView() })
    }
}

/// A queue pane (Intelligence, Interlock): the shared header over a self-sizing body. The
/// `content` builds the body — typically `SidebarPaneScroll` for the card list or
/// `SidebarPanePlaceholder` for an idle/loading state.
struct SidebarPane<Trailing: View, Content: View>: View {
    let icon: String
    let summary: String
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            SidebarPaneHeader(icon: icon, summary: summary, trailing: trailing)
            content()
        }
    }
}

/// The scrollable card list for the queue panes. With `maxRows` rows or fewer it sizes to its
/// content (shrink-to-fit, no scroll, no empty space); with more, it scrolls within `cap` (eight
/// session-card heights, matching the Recents section) and fades its bottom edge so an
/// overflowing row trails off instead of shearing at the frame.
///
/// The scroll-vs-fit decision is driven by `rows` — a count from the snapshot — not by a
/// measured height. That's deliberate: the pane's height is then settled in a single layout pass
/// with no geometry feedback, so it can't render at one height and then jump to another (which
/// the measured version did, and which the sidebar List would sometimes freeze at the wrong
/// value — opening at a single row's height, or resizing on reopen).
struct SidebarPaneScroll<Content: View>: View {
    /// Height ceiling once the list scrolls — eight session-card heights.
    let cap: CGFloat
    /// Number of card rows in `content`; above `maxRows` the list scrolls within `cap`.
    let rows: Int
    @ViewBuilder var content: () -> Content

    /// At most eight cards show before the list starts to scroll.
    static var maxRows: Int { 8 }

    var body: some View {
        if rows > Self.maxRows {
            ScrollView { content() }
                .frame(height: cap)
                .scrollBounceBehavior(.basedOnSize)
                .mask(BottomFadeMask(clipped: true))
        } else {
            content()
        }
    }
}

/// An idle/loading placeholder for the queue panes — sized to its content (the panes shrink to
/// fit), centered horizontally with a little breathing room.
struct SidebarPanePlaceholder<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity)
            // No top inset — the header already provides the standard gap below the divider.
            .padding(.bottom, 24).padding(.horizontal, 16)
    }
}

/// Bottom fade for the queue panes' scrollable body: opaque over the list, fading to clear
/// across the last `fade` points so a row that doesn't fully fit trails off instead of shearing
/// at the frame edge. `clipped` is false to stay fully opaque when nothing can scroll.
struct BottomFadeMask: View {
    var clipped: Bool
    var fade: CGFloat = 22

    var body: some View {
        VStack(spacing: 0) {
            Color.black
            if clipped {
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: fade)
            }
        }
    }
}
