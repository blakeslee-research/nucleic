import SwiftUI
import AppKit
import os
import NucleicExceptionGuard

/// A `.popover` stand-in that survives the macOS 27 beta's stale-autofill ViewBridge crash
/// (canary build 968, `nucleic-canary-2026-08-01-230701.ips`) and does not freeze the app when
/// its content self-sizes after open (prompt stash viewer).
///
/// The OS bug: the password-autofill completion list AppKit attaches to secure text fields
/// (Settings has four) is a remote view served by `SafariPlatformSupport.Helper`, and on the
/// 27 beta its window-order observer can outlive its panel — left observing every
/// `windowWillOrderOnScreen` with a nil expected window. The next popover to open then trips
/// ViewBridge's `NSRemoteView` assertion ("notified of <_NSPopoverWindow> but expected
/// (null)"), an `NSInternalInconsistencyException`. Popovers are only the most visible
/// casualty — `windowWillOrderOnScreen` is posted for *any* window this process orders in, so
/// plain window ordering is exposed the same way; see ``GuardedWindowOrdering``, which guards
/// that side (and documents why an unguarded throw is worse than a crash).
///
/// SwiftUI's own `.popover` presents from inside the AppKit layout pass (`NSHostingView.layout` → `PopoverBridge` → `NSPopover.show`),
/// where any exception is unconditionally fatal — `+[NSApplication _crashOnException:]`.
///
/// So this presenter changes three things, any of which alone is not enough:
///   • it drives an `NSPopover` itself from a plain run-loop turn, never from layout, so a
///     throw is survivable at all;
///   • it makes the `show` call through the `NucleicExceptionGuard` ObjC shim (Swift cannot
///     catch `NSException`), and retries once — the broken ViewBridge service terminates
///     itself after the first throw (per the unified log), so the retry lands;
///   • it never mutates a shown popover's `rootView` synchronously from `updateNSView`, keeps
///     `animates = false`, and uses intrinsic-content-size hosting — so a self-sizing content
///     tree (measure height → grow popover → parent layout → `updateNSView`) cannot re-enter
///     AppKit layout on the same turn and pin the main thread. That freeze showed up opening
///     the prompt stash; same class of wedge as the old ⌘N sheet on macOS 26/27.
///
/// Presentation behavior matches the `.popover` it replaces: transient (clicking anywhere
/// else closes it), anchored to the modified view, `arrowEdge` naming the anchor edge the
/// popover opens off. Cousin of the isolation-check workaround in Package.swift (canary 889):
/// dev builds keep SwiftUI's `.popover` nowhere — this is used unconditionally, since the
/// stale observer can appear on any Mac running the beta.
extension View {
    func guardedPopover<Content: View>(
        isPresented: Binding<Bool>, arrowEdge: Edge = .top,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        background(GuardedPopoverAnchor(isPresented: isPresented, arrowEdge: arrowEdge, content: content))
    }
}

// File-scope because the coordinator that logs through it is nested in a generic type,
// where a `static let` can't be stored.
private let guardedPopoverLog = Logger(subsystem: "com.nucleic", category: "guarded-popover")

/// The invisible AppKit view the popover anchors to, sized by `.background` to match the
/// modified view — so `show(relativeTo: bounds)` points at the same rect `.popover` would.
private struct GuardedPopoverAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var arrowEdge: Edge
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.setPresented = { isPresented = $0 }
        if isPresented {
            coordinator.present(from: view, edge: nsEdge, content: content())
        } else {
            coordinator.dismiss()
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.dismiss()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// `NSRectEdge` is screen-oriented once AppKit converts the anchor rect (maxY is up), so
    /// SwiftUI's `.top` — "open off the anchor's top edge" — is `.maxY`.
    private var nsEdge: NSRectEdge {
        switch arrowEdge {
        case .top: .maxY
        case .bottom: .minY
        case .leading: .minX
        case .trailing: .maxX
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSPopoverDelegate {
        var setPresented: (Bool) -> Void = { _ in }

        private var popover: NSPopover?
        /// Guards the deferred first show: `present` is called from `updateNSView` (inside
        /// SwiftUI's render), so the actual `show` hops to the next run-loop turn — this keeps
        /// a second update in between from queueing a duplicate.
        private var showPending = false
        /// Coalesces content refreshes while the popover is already up: every parent body
        /// re-evaluation calls `present`, but only the latest content needs to land, and never
        /// from inside the layout pass that produced it (see `present`).
        private var contentRefreshPending = false
        private var pendingContent: Content?

        func present(from anchor: NSView, edge: NSRectEdge, content: Content) {
            if let popover, popover.isShown {
                // Already up — flow the latest SwiftUI content through on the *next* turn,
                // never synchronously from `updateNSView`. Replacing `rootView` during the
                // parent's layout pass re-enters AppKit layout (popover content size → window
                // layout → `updateNSView` again) and can pin the main thread when the content
                // is also self-sizing (the stash viewer's measured list height).
                pendingContent = content
                guard !contentRefreshPending else { return }
                contentRefreshPending = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.contentRefreshPending = false
                    guard let popover = self.popover, popover.isShown,
                          let content = self.pendingContent,
                          let hosting = popover.contentViewController as? NSHostingController<Content>
                    else { return }
                    self.pendingContent = nil
                    hosting.rootView = content
                }
                return
            }
            guard !showPending else { return }
            showPending = true
            DispatchQueue.main.async { [weak self, weak anchor] in
                guard let self, let anchor else { return }
                self.show(from: anchor, edge: edge, content: content, retriesLeft: 1)
            }
        }

        private func show(from anchor: NSView, edge: NSRectEdge, content: Content, retriesLeft: Int) {
            // The user may have clicked the popover closed (or the window away) during the hop.
            guard showPending, anchor.window != nil else {
                showPending = false
                return
            }
            let popover = self.popover ?? {
                let created = NSPopover()
                created.behavior = .transient
                // Live-animated show/resize of an `NSPopover` hosting self-sizing SwiftUI is
                // the same wedge class as the old ⌘N sheet on macOS 26/27 (window size freezes
                // while layout keeps chasing the animated ideal). Instant presentation keeps
                // content-size updates to one discrete step per content change.
                created.animates = false
                created.delegate = self
                self.popover = created
                return created
            }()
            let hosting = NSHostingController(rootView: content)
            // Let the SwiftUI tree publish its intrinsic size; without this the popover can
            // stick at a stale contentSize after the stash list measures itself.
            hosting.sizingOptions = [.intrinsicContentSize]
            popover.contentViewController = hosting
            let exception = NUCCatchException {
                popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: edge)
            }
            guard let exception else {
                showPending = false
                return
            }
            // The macOS 27 beta ViewBridge assertion (see the type comment). The throwing
            // service tears itself down on the first throw, so one delayed retry recovers;
            // a second failure means something else is wrong — give up and reset the binding
            // so the button doesn't read as open.
            guardedPopoverLog.fault(
                "NSPopover.show raised \(exception.name.rawValue, privacy: .public): \(exception.reason ?? "no reason", privacy: .public) — \(retriesLeft > 0 ? "retrying" : "giving up", privacy: .public)")
            // Close before dropping it. `show` throws *after* NSPopover has built its
            // `_NSPopoverWindow` and added it to our window as a child, so releasing the popover
            // without closing it leaves that child attached to the main window for the rest of
            // the session — an invisible window we no longer own, still participating in the
            // window's ordering. `close` can throw from the same broken ViewBridge path that got
            // us here, so it goes through the guard too; a failure there leaves us no worse off.
            _ = NUCCatchException { popover.close() }
            self.popover = nil
            guard retriesLeft > 0 else {
                showPending = false
                setPresented(false)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak anchor] in
                guard let self, let anchor else { return }
                self.show(from: anchor, edge: edge, content: content, retriesLeft: retriesLeft - 1)
            }
        }

        func dismiss() {
            showPending = false
            contentRefreshPending = false
            pendingContent = nil
            guard let popover, popover.isShown else { return }
            popover.close()
        }

        nonisolated func popoverDidClose(_ notification: Notification) {
            MainActor.assumeIsolated {
                showPending = false
                contentRefreshPending = false
                pendingContent = nil
                setPresented(false)
            }
        }
    }
}
