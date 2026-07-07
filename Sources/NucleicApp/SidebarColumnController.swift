import SwiftUI
import AppKit
import ObjectiveC

/// An `NSSplitView` that installs no divider cursor rects, so hovering the sidebar edge shows the
/// normal arrow rather than the "move divider" resize cursor. The settings sidebar is a fixed width
/// (see `SidebarColumnController`), so the resize affordance is misleading — the divider can't move.
/// Applied to SwiftUI's live split view via `object_setClass` in `SidebarColumnConfigurator`.
final class FixedDividerSplitView: NSSplitView {
    override func resetCursorRects() {
        // Intentionally empty: skip NSSplitView's default divider resize-cursor rects.
    }
}

/// Owns the AppKit sidebar split-view item behind `NavigationSplitView` so the
/// column only opens or closes on an explicit toggle — never on its own when the
/// window resizes.
///
/// On macOS, `NavigationSplitView` auto-collapses its sidebar whenever the window
/// narrows past the point where the sidebar and detail minimum widths both fit,
/// then re-expands it on widening. With our wide detail (chat / project views)
/// that threshold sits near the 900pt window minimum, so ordinary resizes flip
/// the column open and shut. Setting `canCollapse = false` removes AppKit's
/// automatic (and divider-drag) collapsing; we still collapse/expand on demand by
/// driving `isCollapsed` directly, which is honoured regardless of `canCollapse`.
@MainActor
final class SidebarColumnController {
    /// Fixed sidebar width. Pinned as both the AppKit item's minimum and maximum thickness so
    /// the divider can't be dragged to resize the column.
    static let fixedWidth: CGFloat = 378

    private weak var item: NSSplitViewItem?
    private var resizeObserver: NSObjectProtocol?

    /// Adopt the sidebar item once SwiftUI has built the split view, and pin it
    /// open against window-driven collapsing. Re-asserted on every window resize
    /// in case SwiftUI re-enables collapsing during a layout pass.
    func adopt(_ item: NSSplitViewItem, in window: NSWindow?) {
        self.item = item
        lockCollapse()
        guard resizeObserver == nil, let window else { return }
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.lockCollapse() }
        }
    }

    private func lockCollapse() {
        guard let item else { return }
        // Remove AppKit's automatic/divider collapsing…
        if item.canCollapse { item.canCollapse = false }
        // …and undo any collapse that already slipped through (e.g. a layout pass that
        // narrowed the window before we pinned the item), so the column can never be stuck shut.
        if item.isCollapsed { item.isCollapsed = false }
        // Pin the column to a single width. Equal minimum/maximum thickness makes AppKit refuse
        // to move the divider, so the sidebar can't be resized by dragging. A high holding
        // priority keeps the fixed width even as the window (and detail pane) resize.
        if item.minimumThickness != Self.fixedWidth { item.minimumThickness = Self.fixedWidth }
        if item.maximumThickness != Self.fixedWidth { item.maximumThickness = Self.fixedWidth }
        item.holdingPriority = .defaultHigh + 1
    }

    var hasItem: Bool { item != nil }

    /// Collapse or expand the sidebar in response to the toolbar button. Driving
    /// `isCollapsed` directly works even though `canCollapse` is false — that flag
    /// only governs automatic and user-divider collapsing, not programmatic intent.
    func toggle() {
        guard let item else { return }
        item.animator().isCollapsed.toggle()
    }
}

/// Locates the `NSSplitView` backing the enclosing `NavigationSplitView` and hands
/// its sidebar item to `controller`. Rendered invisibly in the sidebar background.
struct SidebarColumnConfigurator: NSViewRepresentable {
    let controller: SidebarColumnController

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        Task { @MainActor in configure(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor in configure(from: nsView) }
    }

    @MainActor
    private func configure(from view: NSView) {
        guard let splitView = enclosingSplitView(of: view),
              let splitController = splitView.delegate as? NSSplitViewController,
              let sidebar = splitController.splitViewItems.first
        else { return }
        // Swap in a subclass that draws no divider resize cursor. Idempotent: only reclass once,
        // then refresh so the (now absent) cursor rects take effect immediately.
        if !(splitView is FixedDividerSplitView) {
            object_setClass(splitView, FixedDividerSplitView.self)
            splitView.window?.invalidateCursorRects(for: splitView)
        }
        controller.adopt(sidebar, in: view.window)
    }

    private func enclosingSplitView(of view: NSView) -> NSSplitView? {
        var current: NSView? = view.superview
        while let candidate = current {
            if let split = candidate as? NSSplitView { return split }
            current = candidate.superview
        }
        return nil
    }
}
