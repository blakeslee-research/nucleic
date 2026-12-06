import SwiftUI
import HydrangeaProtocol

// MARK: - Chat header
//
// With the system's bars vertical (a closed iPhone Duo, and the open display in landscape) there is
// no navigation bar across the top, so the navigation title is never drawn and nothing says which
// chat — or which project — you are in; the transcript also ran straight up to the build banner
// with nothing between them. This header fills both gaps: the chat's state dot, title and project
// on one quiet line, in the transcript's own text column.
//
// It is a `safeAreaBar` (iOS 26+): a constant-height top inset that the system also uses to put a
// soft scroll-edge blur under the text, so scrolled text dissolves instead of being sliced by the
// banner. Its height is a function of the title text only — never of the scroll position or the
// bottom bar — so it cannot take part in the transcript's geometry feedback loops (see
// `TranscriptList`). When the bars are horizontal the navigation title is on screen, so the bar's
// content is simply empty (zero height) and the transcript keeps one identity in every pose.

struct ChatHeader: View {
    let title: String
    let projectName: String?
    let statusLabel: String?
    let statusColor: Color
    /// Padding inside the header, matching the transcript's text inset so the two share edges.
    let inset: CGFloat
    /// Drawn inside a toolbar item (the navigation bar's row): the bar supplies the padding and the
    /// column, so the header is just its content.
    var embedded = false
    /// Laid over the navigation bar's row instead of under it: the header is exactly that tall and
    /// centred in it, so its text lines up with the system's sidebar toggle at the row's leading end.
    var rowHeight: CGFloat? = nil
    /// Extra room at the leading edge for that toggle (a control the system draws over the row).
    var leadingClearance: CGFloat = 0

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// The window x of the header column's leading edge (measured; 0 until read).
    @State private var columnMinX: CGFloat = 0

    /// `leadingClearance` is measured from the window edge, where the system's sidebar toggle
    /// floats. A readable column that is centred on a wide window already starts well to its right,
    /// and then the title simply lines up with the transcript's text; only a column that reaches
    /// toward the toggle gives way to it.
    private var effectiveClearance: CGFloat { max(0, leadingClearance - columnMinX) }

    /// "Project · Status" — the second line when there is room for one.
    private var detail: String? {
        let parts = [projectName, statusLabel].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            if verticalSizeClass == .compact {
                // A closed Duo in landscape is very short: one line, title first, the project as a
                // quiet trailing note that is the first thing to give way.
                // The project is dropped whole when it does not fit beside the title — never shown
                // squeezed to a stray "…".
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if let projectName, !projectName.isEmpty {
                            Text(projectName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let detail {
                        Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, (embedded ? 0 : inset) + effectiveClearance)
        .padding(.trailing, embedded ? 0 : inset)
        .padding(.vertical, embedded || rowHeight != nil ? 0 : (verticalSizeClass == .compact ? 6 : 8))
        .frame(height: rowHeight)
        // Where the column starts in the window, so the toggle's clearance is only taken from a
        // column that actually reaches it (see `effectiveClearance`).
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX.rounded() } action: {
            if leadingClearance > 0 { columnMinX = $0 }
        }
        .modifier(HeaderColumn(applies: !embedded))
        // Laid over the bar row (not a `safeAreaBar`, which brings the system's own edge blur), the
        // header makes its own: the page colour fading out below the text across the whole width,
        // so scrolled prose dissolves under the title instead of running through it.
        .background(alignment: .top) {
            if let rowHeight {
                LinearGradient(
                    stops: [
                        .init(color: Color(.systemBackground), location: 0),
                        .init(color: Color(.systemBackground), location: 0.86),
                        .init(color: Color(.systemBackground).opacity(0), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom)
                    .frame(height: rowHeight + 18)
                    .allowsHitTesting(false)
            } else if !embedded {
                // The `safeAreaBar` blur alone let the first line of scrolled prose (and the edge of
                // a message bubble) show through behind the title as a ghost, overlapping the
                // project line. A solid page-colour plate under the header, fading out below it,
                // keeps the title and its caption on clean ground; the blur still softens the edge.
                Color(.systemBackground)
                    .overlay(alignment: .bottom) {
                        LinearGradient(
                            colors: [Color(.systemBackground), Color(.systemBackground).opacity(0)],
                            startPoint: .top, endPoint: .bottom)
                            .frame(height: 14)
                            .offset(y: 14)
                            .allowsHitTesting(false)
                    }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The transcript's readable column, unless the header is embedded in a bar.
private struct HeaderColumn: ViewModifier {
    let applies: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if applies { content.readableColumn() } else { content }
    }
}

extension View {
    /// The soft scroll-edge blur at the top of any scroll view inside — the system draws one under a
    /// visible bar, but not under a navigation bar row that holds only a sidebar toggle, so the
    /// header over that row asks for it. A no-op before iOS 26.
    @ViewBuilder
    func softTopScrollEdge() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    /// Pin `ChatHeader` over this view's top edge while `visible` (the bars are vertical and so no
    /// navigation title is drawn). Always the same structure, so toggling `visible` never rebuilds
    /// the view underneath.
    @ViewBuilder
    func chatHeaderBar<Header: View>(visible: Bool, @ViewBuilder header: () -> Header) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0) {
                if visible { header() }
            }
        } else {
            safeAreaInset(edge: .top, spacing: 0) {
                if visible { header().background(.bar) }
            }
        }
    }
}
