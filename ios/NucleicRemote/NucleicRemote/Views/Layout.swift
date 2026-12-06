import SwiftUI

// MARK: - Shared layout helpers
//
// Everything the app needs to lay itself out on any window — a phone, an iPad, and Apple's
// iPhone Duo (a book-style foldable: a closed outer display, an open inner display, partially
// folded poses with an active crease) — lives here, so screens never reach for `UIScreen`, the
// idiom, the orientation or a hinge angle. The rule is simple: lay out from the size the window
// actually has, and keep floating / custom controls clear of the *reserved regions* the system
// reports (the always-visible corner camera, the crease of a half-folded display).
//
// Every iOS 27.1 symbol is wrapped here behind `#available`, so call sites stay clean and the
// app still runs on iOS 18.1 (where every helper is a no-op).

// MARK: Readable widths

/// Reading measures for wide panes. Backgrounds stay full-bleed; only the text column is capped.
enum ReadableWidth {
    /// A chat transcript / stacked diff: ~65–75 characters of body text.
    static let chat: CGFloat = 680
    /// The Home dashboard (cards, not prose), so it may run a little wider than a transcript.
    static let dashboard: CGFloat = 780
    /// The new-chat composer bar and the in-chat bar it mirrors.
    static let composer: CGFloat = 640
    /// Settings-style forms and plain lists (grouped rows read badly when a label is ~800 pt from
    /// its value).
    static let form: CGFloat = 700
}

extension View {
    /// Cap the view's width and centre it. A no-op wherever the available width is already below
    /// the cap — so a phone, and an iPad in a narrow split, are unchanged.
    func readableColumn(_ maxWidth: CGFloat = ReadableWidth.chat) -> some View {
        frame(maxWidth: maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

// MARK: Pane budget

/// The width budget for "list + chat" or "chat + side pane" arrangements. These are *comfort
/// minimums for a pane*, never device sizes: the question is always "does this window have room",
/// answered from the measured width.
enum PaneBudget {
    /// The narrowest chat column that still reads well next to something else.
    static let minChatWidth: CGFloat = 440
    /// The narrowest side pane (diff, plan, files …) that stays useful.
    static let minSidePaneWidth: CGFloat = 360
    /// Breathing room between two panes.
    static let paneGap: CGFloat = 16

    /// Whether a window `containerWidth` points wide has room for a chat AND a side pane (with the
    /// sidebar collapsed — the rule is sidebar + chat OR chat + pane, never three).
    static func fitsSidePane(containerWidth: CGFloat) -> Bool {
        containerWidth >= minChatWidth + paneGap + minSidePaneWidth
    }
}

/// The split view's sidebar column. Chosen from the room it leaves, not from a device: the ideal
/// leaves a 951 pt open-Duo landscape window ~610 pt of chat (above `PaneBudget.minChatWidth`) while
/// giving a long session title ~two lines of ~28 characters; the minimum is the narrowest column the
/// row's metadata line still fits (three badges drop to two at ~236 pt of text column, to none at
/// ~188). A half-folded book pose splits the window ~50/50 (~460 pt each); the column may grow to
/// `maxWidth` there, the system decides, and the row design works anywhere in the range.
enum SidebarMetrics {
    static let minWidth: CGFloat = 270
    static let idealWidth: CGFloat = 340
    static let maxWidth: CGFloat = 480
    /// The gap kept between the sidebar and the detail's content when they sit side by side.
    static let detailGap: CGFloat = 12
}

// MARK: Reserved regions (camera occlusion, fold crease)

/// A value copy of the system's `ReservedRegion`, free of availability so any view can store and
/// compare it. Frames are in **global** (window) coordinates, rounded to whole points.
struct LayoutRegion: Equatable, Identifiable {
    enum Kind: Hashable { case occlusion, division }
    let id: Int
    var kind: Kind
    var frame: CGRect
    var margins: EdgeInsets
    var isActive: Bool

    /// The frame grown by the region's own margins — the area controls must stay out of.
    var paddedFrame: CGRect {
        CGRect(x: frame.minX - margins.leading, y: frame.minY - margins.top,
               width: frame.width + margins.leading + margins.trailing,
               height: frame.height + margins.top + margins.bottom)
    }

    /// Whether controls must avoid it right now. The camera is always visible, so an occlusion
    /// region reserves space whether or not the system marks it active (and keeping it reserved
    /// stops a control jumping as the pose changes); a division only while the display is folded
    /// enough to have a crease.
    var reservesSpace: Bool { kind == .occlusion || isActive }
}

/// What the system reports about the window: its size, its safe-area insets and its reserved
/// regions. Published by `reservedLayoutTracking()` at the app root and read anywhere through
/// `@Environment(\.reservedLayout)`. Sizes and insets are whole points, and the value is
/// debounced (see `ReservedLayoutTracker`) because safe-area values are transient mid-fold.
struct ReservedLayout: Equatable {
    var size: CGSize = .zero
    var safeInsets = EdgeInsets()
    var regions: [LayoutRegion] = []

    static let empty = ReservedLayout()

    /// Regions that reserve space right now.
    var reserving: [LayoutRegion] { regions.filter(\.reservesSpace) }

    /// The camera / other occluded areas.
    var occlusions: [LayoutRegion] { regions.filter { $0.kind == .occlusion } }

    /// The active crease(s), if the display is folded enough to have one.
    var divisions: [LayoutRegion] { regions.filter { $0.kind == .division && $0.isActive } }

    /// The horizontal stretches of `frame` (global coordinates) not cut by an active crease that
    /// spans most of its height — where a wide custom control (a composer bar, a toast) can sit
    /// without straddling the fold. Falls back to the whole width when there is no crease.
    func clearHorizontalSegments(in frame: CGRect) -> [ClosedRange<CGFloat>] {
        let cuts = divisions
            .map(\.paddedFrame)
            .filter { $0.intersects(frame) && $0.height >= frame.height * 0.5 }
            .map { ($0.minX, $0.maxX) }
            .sorted { $0.0 < $1.0 }
        var segments: [ClosedRange<CGFloat>] = []
        var cursor = frame.minX
        for (lo, hi) in cuts {
            if lo > cursor { segments.append(cursor...lo) }
            cursor = max(cursor, hi)
        }
        if cursor < frame.maxX { segments.append(cursor...frame.maxX) }
        return segments.isEmpty ? [frame.minX...frame.maxX] : segments
    }

    /// Read the window's current layout from `proxy`. `proxy` should belong to a view that fills
    /// the window and ignores the safe area (see `reservedLayoutTracking`).
    static func measure(_ proxy: GeometryProxy) -> ReservedLayout {
        var layout = ReservedLayout()
        layout.size = CGSize(width: proxy.size.width.rounded(), height: proxy.size.height.rounded())
        let insets = proxy.safeAreaInsets
        layout.safeInsets = EdgeInsets(
            top: insets.top.rounded(), leading: insets.leading.rounded(),
            bottom: insets.bottom.rounded(), trailing: insets.trailing.rounded())
        if #available(iOS 27.1, *) {
            var next = 0
            func collect(_ regions: [ReservedRegion], as kind: LayoutRegion.Kind) {
                for region in regions {
                    let f = region.frame
                    let m = region.margins
                    layout.regions.append(LayoutRegion(
                        id: next, kind: kind,
                        frame: CGRect(x: f.minX.rounded(), y: f.minY.rounded(),
                                      width: f.width.rounded(), height: f.height.rounded()),
                        margins: EdgeInsets(top: m.top.rounded(), leading: m.leading.rounded(),
                                            bottom: m.bottom.rounded(), trailing: m.trailing.rounded()),
                        isActive: region.isActive))
                    next += 1
                }
            }
            collect(proxy.reservedRegions(kind: .occlusion, options: .includeInactive), as: .occlusion)
            collect(proxy.reservedRegions(kind: .division, options: .includeInactive), as: .division)
        }
        return layout
    }
}

private struct ReservedLayoutKey: EnvironmentKey {
    static let defaultValue = ReservedLayout.empty
}

extension EnvironmentValues {
    /// The window's size, safe-area insets and reserved regions — published by the app root.
    var reservedLayout: ReservedLayout {
        get { self[ReservedLayoutKey.self] }
        set { self[ReservedLayoutKey.self] = newValue }
    }

    /// The edge the system's bars sit on when they have gone vertical (`toolbarVerticalEdge`, iOS
    /// 27.1+): non-nil on a closed iPhone Duo, and on the open display in landscape. `nil` when the
    /// bars are horizontal — every ordinary iPhone / iPad — and before iOS 27.1. This, not the
    /// orientation or the hinge, is the signal for "the bars are at the side".
    var verticalBarEdge: HorizontalEdge? {
        if #available(iOS 27.1, *) { return toolbarVerticalEdge }
        return nil
    }
}

extension HorizontalEdge {
    /// The matching alignment (layout-direction aware, like the edge itself).
    var alignment: Alignment { self == .leading ? .leading : .trailing }
    var edgeSet: Edge.Set { self == .leading ? .leading : .trailing }
    var opposite: HorizontalEdge { self == .leading ? .trailing : .leading }
}

extension EdgeInsets {
    /// The inset on a single horizontal edge.
    func value(on edge: HorizontalEdge) -> CGFloat { edge == .leading ? leading : trailing }
}

/// Publishes `ReservedLayout` to the environment, measured from a full-window background that
/// ignores the safe area (so its proxy reports the real insets). The first reading applies at
/// once; later ones are debounced ~0.15 s, because safe-area values pass through transient
/// readings mid-fold (84 → 0 → 88 → 84) that must never reach layout. Apply once, at the root,
/// AFTER any overlay that wants to read it.
private struct ReservedLayoutTracker: ViewModifier {
    @State private var layout = ReservedLayout.empty
    @State private var settled = false
    @State private var pending: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .environment(\.reservedLayout, layout)
            .background {
                Color.clear
                    .ignoresSafeArea()
                    .onGeometryChange(for: ReservedLayout.self) { ReservedLayout.measure($0) } action: { new in
                        receive(new)
                    }
            }
    }

    private func receive(_ new: ReservedLayout) {
        pending?.cancel()
        guard settled else {
            settled = true
            layout = new
            return
        }
        guard new != layout else { return }
        pending = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            layout = new
        }
    }
}

extension View {
    /// Measure the window (size, safe insets, reserved regions) and publish it as
    /// `@Environment(\.reservedLayout)`. Applied once by `RootView`.
    func reservedLayoutTracking() -> some View { modifier(ReservedLayoutTracker()) }
}

// MARK: Readable scroll content

private struct ReadableScrollContent: ViewModifier {
    let maxWidth: CGFloat
    @State private var width: CGFloat = 0

    /// What each side must give up for the content column to be `maxWidth` wide: nothing at all
    /// (not a zero margin) while the window is already narrower than the cap.
    private var excess: CGFloat { max(0, ((width - maxWidth) / 2).rounded(.down)) }

    func body(content: Content) -> some View {
        content
            // Measured on the scroll view's own frame; the padding only moves its CONTENT, so this
            // cannot feed back into the measurement.
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
            // A horizontal safe-area padding, not a content margin: a grouped list / form insets its
            // row BACKGROUNDS from the safe area, so they stay rounded cards inside the column, and a
            // padding of zero adds nothing to the list's own inset. (`contentMargins(.horizontal, 0,
            // for: .scrollContent)` — what this did while the window was narrower than the cap —
            // REPLACED that inset with zero and left flat, square-cornered rows edge to edge.)
            .safeAreaPadding(.horizontal, excess)
    }
}

extension View {
    /// Cap a `List` / `Form` / `ScrollView`'s content column at `maxWidth` on a wide window, keeping
    /// its background full-bleed — the scrolling-content form of `readableColumn`, done with
    /// a horizontal safe-area padding rather than by wrapping the list in a frame. A
    /// no-op wherever the window is already narrower.
    func readableScrollContent(_ maxWidth: CGFloat = ReadableWidth.form) -> some View {
        modifier(ReadableScrollContent(maxWidth: maxWidth))
    }
}

// MARK: Floating controls

/// Which reserved regions a floating control keeps out of.
struct ReservedRegionKinds: OptionSet {
    let rawValue: Int
    static let occlusion = ReservedRegionKinds(rawValue: 1)
    static let division = ReservedRegionKinds(rawValue: 2)
    static let all: ReservedRegionKinds = [.occlusion, .division]

    fileprivate func covers(_ kind: LayoutRegion.Kind) -> Bool {
        switch kind {
        case .occlusion: contains(.occlusion)
        case .division: contains(.division)
        }
    }
}

enum FloatingPlacement {
    /// The gap kept between a floating control and the camera cut-out, beyond the region's margins.
    static let cameraClearance: CGFloat = 12

    /// Where a control of `size` pinned at `alignment` inside `container` (+ `padding`) lands.
    /// All rects are in one coordinate space; `rtl` flips leading/trailing.
    static func frame(size: CGSize, in container: CGRect, alignment: Alignment,
                      padding: EdgeInsets, rtl: Bool) -> CGRect {
        let inner = CGRect(
            x: container.minX + (rtl ? padding.trailing : padding.leading),
            y: container.minY + padding.top,
            width: max(0, container.width - padding.leading - padding.trailing),
            height: max(0, container.height - padding.top - padding.bottom))
        var x = inner.midX - size.width / 2
        if alignment.horizontal == .leading { x = rtl ? inner.maxX - size.width : inner.minX }
        if alignment.horizontal == .trailing { x = rtl ? inner.minX : inner.maxX - size.width }
        var y = inner.midY - size.height / 2
        if alignment.vertical == .top { y = inner.minY }
        if alignment.vertical == .bottom { y = inner.maxY - size.height }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// The smallest shift that moves `rect` out of every region while keeping it inside
    /// `container`. A region it cannot dodge (the control is wider than the room beside a crease)
    /// is left alone rather than pushing the control off screen.
    static func avoidanceOffset(for rect: CGRect, regions: [CGRect], container: CGRect) -> CGSize {
        var rect = rect
        var total = CGSize.zero
        for _ in 0..<3 {
            var moved = false
            for region in regions where rect.intersects(region) && !rect.intersection(region).isEmpty {
                let options: [CGSize] = [
                    CGSize(width: region.minX - rect.maxX, height: 0),
                    CGSize(width: region.maxX - rect.minX, height: 0),
                    CGSize(width: 0, height: region.minY - rect.maxY),
                    CGSize(width: 0, height: region.maxY - rect.minY),
                ].filter { shift in
                    let shifted = rect.offsetBy(dx: shift.width, dy: shift.height)
                    return shifted.minX >= container.minX - 0.5 && shifted.maxX <= container.maxX + 0.5
                        && shifted.minY >= container.minY - 0.5 && shifted.maxY <= container.maxY + 0.5
                }
                guard let best = options.min(by: {
                    abs($0.width) + abs($0.height) < abs($1.width) + abs($1.height)
                }) else { continue }
                rect = rect.offsetBy(dx: best.width, dy: best.height)
                total.width += best.width
                total.height += best.height
                moved = true
            }
            if !moved { break }
        }
        return total
    }
}

private struct FloatingControlHost<Control: View>: ViewModifier {
    let alignment: Alignment
    let padding: EdgeInsets
    let kinds: ReservedRegionKinds
    let safeAreaEdges: Edge.Set
    let control: Control

    @Environment(\.reservedLayout) private var layout
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var containerFrame = CGRect.zero
    @State private var controlSize = CGSize.zero

    /// How far the system's reserved regions push the control from where it would naturally sit.
    /// The camera cut-out is dodged with a visible gap on top of the system's own margins (which
    /// can be as small as a couple of points): a control hugging the camera reads as clipped.
    private var offset: CGSize {
        let regions = layout.reserving.filter { kinds.covers($0.kind) }.map { region in
            region.kind == .occlusion
                ? region.paddedFrame.insetBy(dx: -FloatingPlacement.cameraClearance,
                                             dy: -FloatingPlacement.cameraClearance)
                : region.paddedFrame
        }
        guard !regions.isEmpty, containerFrame.width > 0, controlSize != .zero else { return .zero }
        let natural = FloatingPlacement.frame(
            size: controlSize, in: containerFrame, alignment: alignment, padding: padding,
            rtl: layoutDirection == .rightToLeft)
        return FloatingPlacement.avoidanceOffset(for: natural, regions: regions, container: containerFrame)
    }

    func body(content: Content) -> some View {
        content.overlay {
            // The host surface never takes touches itself — only the control inside it does.
            Color.clear
                .allowsHitTesting(false)
                .overlay(alignment: alignment) {
                    control
                        .padding(padding)
                        .onGeometryChange(for: CGSize.self) {
                            CGSize(width: $0.size.width.rounded(), height: $0.size.height.rounded())
                        } action: { controlSize = $0 }
                        // `offset` is in physical (window) coordinates, but a horizontal `.offset`
                        // follows the layout direction on iOS — flip it in right-to-left so a
                        // crease / camera push moves the control the way it was computed.
                        .offset(x: layoutDirection == .rightToLeft ? -offset.width : offset.width,
                                y: offset.height)
                }
                .ignoresSafeArea(.container, edges: safeAreaEdges)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global).integral } action: {
                    containerFrame = $0
                }
        }
    }
}

extension View {
    /// Pin a floating / custom control at `alignment` over this view and keep it clear of the
    /// reserved regions (the camera cut-out, an active fold crease). Use it for anything that
    /// floats — a "+" disc, a toast, a custom bar — instead of `.overlay(alignment:)`. A no-op
    /// pre iOS 27.1 and on every display with no reserved region, where it is exactly an overlay.
    ///
    /// - Parameters:
    ///   - padding: the control's resting inset from the container's edges.
    ///   - kinds: which regions to dodge (default: camera and crease).
    ///   - safeAreaEdges: edges where the container extends into the safe area — a custom *side
    ///     bar* lives in the column the system reserves for its own bars, so it passes the
    ///     horizontal edges; ordinary controls pass nothing.
    func floatingControl<Control: View>(
        alignment: Alignment, padding: EdgeInsets = EdgeInsets(),
        kinds: ReservedRegionKinds = .all, safeAreaEdges: Edge.Set = [],
        @ViewBuilder control: () -> Control
    ) -> some View {
        modifier(FloatingControlHost(
            alignment: alignment, padding: padding, kinds: kinds,
            safeAreaEdges: safeAreaEdges, control: control()))
    }
}

// MARK: Toolbars

extension ToolbarItemPlacement {
    /// The placement for a screen's primary action (new chat, add project): pinned to the trailing
    /// edge of the bar where the SDK supports it (so it is never folded into the overflow menu on
    /// a cramped or vertical bar), the ordinary primary action before that.
    static var primaryPinned: ToolbarItemPlacement {
        if #available(iOS 27.0, *) { return .topBarPinnedTrailing }
        return .primaryAction
    }
}

extension ToolbarContent {
    /// Keep this item out of the overflow menu as long as possible — for a screen's primary
    /// action. A no-op before iOS 27.0. Every item should be a `Label` with title AND symbol, so
    /// it can go vertical; text-only items never do.
    @ToolbarContentBuilder
    func primaryActionPriority() -> some ToolbarContent {
        if #available(iOS 27.0, *) {
            self.visibilityPriority(.high)
        } else {
            self
        }
    }
}
