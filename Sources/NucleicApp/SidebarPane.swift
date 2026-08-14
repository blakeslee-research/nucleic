import SwiftUI

// Shared section chrome for the sidebar's three tabs — Sessions, Version, and Control — so they
// read and render identically. Each section opens with a one-line summary header (an accent
// glyph, a terse status line, and an optional trailing control) over a divider, then its rows.
//
// Every tab flows its rows directly into the sidebar List's own scroll, so they keep their swipe
// actions, selection, and flush-edge `.sidebar` styling: a tab is a set of ordinary List rows,
// never a nested ScrollView. `SidebarPaneHeader` (plus `sidebarPlainRow()` below) is all the
// chrome that takes.
//
// There used to be a `SidebarPane` here too: a single self-scrolling List row, height-capped to
// eight session cards with a bottom fade, from when the modes only swapped a block at the top of
// the column. The tabs own the whole column now, so nothing is capped and nothing nests a scroll
// view — that type, its `SidebarPanePlaceholder`, and its `BottomFadeMask` are gone with it.

/// Strips a sidebar List row down to bare content: no row insets (the tab's own 8pt content
/// inset lines rows up with the session rows), no row fill, no separator. The one place this
/// chrome is spelled out, so every tab's rows match.
extension View {
    func sidebarPlainRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

/// The summary header shared by every tab and section: accent glyph, status line, optional
/// trailing control, and a divider beneath. Sessions, Version, and Control each render it as
/// their own List row (see `sidebarPlainRow()`).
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
                    .font(.caption).foregroundStyle(AppTheme.softText)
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
