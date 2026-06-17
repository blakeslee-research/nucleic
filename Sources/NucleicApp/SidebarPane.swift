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

/// The scrollable card list for the queue panes: it shrinks to fit its cards when they are
/// shorter than `cap` (eight session-card heights) and scrolls within `cap` when they overflow.
/// The bottom edge fades only while scrollable, so an overflowing row trails off instead of
/// shearing at the frame edge.
///
/// The height is driven by a measured natural height (`measured`) seeded so the pane renders at
/// the full `cap` first, then *shrinks* once a clean measurement arrives. That direction is
/// deliberate: a too-early or stale measurement can only leave the pane at full height (the safe
/// fallback), never the half-height the old content-fed frame produced inside the sidebar List.
/// The measurement is taken from a hidden copy of the content at its natural (`fixedSize`)
/// height, so it reflects the true card-stack height regardless of the scroll frame around it.
struct SidebarPaneScroll<Content: View>: View {
    let cap: CGFloat
    @ViewBuilder var content: () -> Content
    /// Natural height of the card stack; 0 until measured, which renders at the full `cap`.
    @State private var measured: CGFloat = 0

    private var height: CGFloat { measured > 0 ? min(measured, cap) : cap }
    private var scrollable: Bool { measured > cap }

    var body: some View {
        ScrollView { content() }
            .frame(height: height)
            .scrollBounceBehavior(.basedOnSize)
            .mask(BottomFadeMask(clipped: scrollable))
            .background(measurer)
    }

    /// A hidden copy of the content, laid out at its natural height, whose geometry feeds
    /// `measured`. `fixedSize` makes it ignore the (capped) frame it sits behind and report the
    /// stack's true height.
    private var measurer: some View {
        content()
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .allowsHitTesting(false)
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { measured = geo.size.height }
                    .onChange(of: geo.size.height) { _, h in measured = h }
            })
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
