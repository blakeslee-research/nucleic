import AppKit
import SwiftUI

/// Ground-truth user-scroll sensing for the transcript's scroll surface.
///
/// SwiftUI's `onScrollPhaseChange` reports trackpad gestures but stays `.idle` for scroll-wheel
/// ticks and scrollbar-knob drags, and inferring those from scroll geometry (offset deltas vs.
/// height deltas) goes blind whenever chunk hydration churns the layout mid-scroll. AppKit has
/// the truth: every wheel/trackpad displacement — including momentum — arrives as an
/// `NSEvent.scrollWheel` over the surface, and scroller-knob tracking posts the scroll view's
/// live-scroll notifications. Programmatic scrolls produce neither, so this signal never
/// confuses the app's own pinning with the user.
///
/// Install as a `.background` of the scroll container: the invisible view's frame matches the
/// surface, which is all the filtering needs — wheel events are matched by window + location,
/// notifications by window + frame overlap, so the one enclosing scroll view never has to be
/// resolved by hierarchy walking. Activity is a pulse stream debounced into a boolean:
/// `onActivity(true)` at the first pulse, `onActivity(false)` once no pulse has arrived for a
/// short tail.
struct TranscriptScrollActivityMonitor: NSViewRepresentable {
    let onActivity: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onActivity: onActivity)
    }

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        context.coordinator.install(on: view)
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        context.coordinator.onActivity = onActivity
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    /// Invisible and untouchable: sensing only.
    final class MonitorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        var onActivity: @MainActor (Bool) -> Void
        private weak var view: MonitorView?
        private var eventMonitor: Any?
        private var notificationTokens: [NSObjectProtocol] = []
        private var active = false
        private var endWork: DispatchWorkItem?

        init(onActivity: @escaping @MainActor (Bool) -> Void) {
            self.onActivity = onActivity
        }

        func install(on view: MonitorView) {
            self.view = view
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
                [weak self] event in
                // Local monitors run on the main thread, but the handler type is
                // nonisolated and `NSEvent` is not `Sendable` — lift the two sendable
                // facts out, hop isolation, and pass the event through untouched.
                let eventWindow = event.window.map(ObjectIdentifier.init)
                let location = event.locationInWindow
                MainActor.assumeIsolated {
                    guard let self, let view = self.view, let window = view.window,
                          eventWindow == ObjectIdentifier(window)
                    else { return }
                    let point = view.convert(location, from: nil)
                    if view.bounds.contains(point) { self.pulse() }
                }
                return event
            }
            // Scroller-knob tracking never generates scrollWheel events; the scroll view posts
            // live-scroll notifications instead. Observed unkeyed and filtered by frame overlap
            // so the transcript's own NSScrollView (private to SwiftUI's List) needn't be found.
            let center = NotificationCenter.default
            for name in [
                NSScrollView.willStartLiveScrollNotification,
                NSScrollView.didLiveScrollNotification,
                NSScrollView.didEndLiveScrollNotification,
            ] {
                notificationTokens.append(center.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] notification in
                    // The observer closure is @Sendable and `Notification`/`NSScrollView`
                    // are not — but it runs on the main queue, so lift the sendable facts
                    // (window identity, frame in window coords) out before hopping.
                    guard let scrollView = notification.object as? NSScrollView,
                          let scrollWindow = scrollView.window
                    else { return }
                    let windowID = ObjectIdentifier(scrollWindow)
                    let scrollFrame = scrollView.convert(scrollView.bounds, to: nil)
                    MainActor.assumeIsolated {
                        guard let self, let view = self.view, let window = view.window,
                              windowID == ObjectIdentifier(window)
                        else { return }
                        let surfaceFrame = view.convert(view.bounds, to: nil)
                        if scrollFrame.intersects(surfaceFrame) { self.pulse() }
                    }
                })
            }
        }

        func uninstall() {
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            for token in notificationTokens {
                NotificationCenter.default.removeObserver(token)
            }
            notificationTokens = []
            endWork?.cancel()
            endWork = nil
        }

        /// One user scroll displacement, from any device. The 200ms tail spans the gap
        /// between discrete wheel ticks and between momentum events, so a continuous scroll
        /// reads as one activity span.
        private func pulse() {
            if !active {
                active = true
                onActivity(true)
            }
            endWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.active else { return }
                self.active = false
                self.onActivity(false)
            }
            endWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
        }
    }
}
