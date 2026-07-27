import AppKit
import Observation
import SwiftUI

/// Where a pane would land if it were dropped right now: which region, and which
/// index within that region's stack.
struct PanelDropTarget: Equatable, Hashable, Sendable {
    var slot: PanelSlot
    var index: Int
}

/// The window-wide state of an in-flight panel drag.
///
/// AppKit's drag-and-drop hands SwiftUI the payload only at the moment of the drop, but
/// three things need to know about a drag *while it is happening*: the pane being moved
/// (so it can fade back and leave a legible hole), every empty edge rail (so the places
/// a pane can go light up before the cursor gets there), and the receiving stack (so the
/// insertion bar can track the cursor). So the drag source records itself here the
/// instant the drag begins, and the drop delegates read it back.
///
/// Kept as view state on `PaneledChatView` and handed down through the environment
/// rather than living in `PanelLayoutStore`: none of it is part of the arrangement, and
/// none of it should ever be persisted.
@MainActor
@Observable
final class PanelDragState {
    /// The pane currently being dragged, or `nil` when no drag is in flight.
    private(set) var dragging: PanelDrag?
    /// The drop point the cursor is currently over. Written by the stack drop delegates.
    var target: PanelDropTarget?

    /// See ``begin(_:)`` — the poll that stands in for the drag-ended callback AppKit
    /// never gives us.
    @ObservationIgnored private var endWatcher: Task<Void, Never>?

    nonisolated init() {}

    func begin(_ drag: PanelDrag) {
        dragging = drag
        endWatcher?.cancel()
        // A drop clears this state itself, but a *cancelled* drag — released over the
        // desktop, or over the chat, or Esc'd — reports nothing at all: AppKit runs the
        // session in a nested event loop and SwiftUI surfaces no "session ended" hook.
        // Without this the source pane would stay faded and every rail stay lit until
        // the next drag. Polling the physical button is crude but exact, and only runs
        // while a drag is actually live.
        endWatcher = Task { [weak self] in
            while !Task.isCancelled, NSEvent.pressedMouseButtons & 0x1 != 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            self?.end()
        }
    }

    /// Forget the in-flight drag. Safe to call from inside ``endWatcher`` — cancelling
    /// an already-running task only stops its next suspension.
    func end() {
        endWatcher?.cancel()
        endWatcher = nil
        dragging = nil
        target = nil
    }

    /// Whether `instanceID` is the pane being dragged right now.
    func isDragging(_ instanceID: UUID) -> Bool {
        dragging?.instanceID == instanceID
    }
}
