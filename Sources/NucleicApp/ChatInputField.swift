import SwiftUI
import AppKit

/// Which keystroke sends a message from the chat composer. Persisted in
/// `UserDefaults` and surfaced in Settings; both the home chat bar and the session
/// composer read it so the behavior — and the send-button glyph — stay consistent.
enum SubmitKeyMode: String, CaseIterable, Identifiable {
    /// Return sends the message; Shift+Return inserts a newline. (⌘Return also sends.)
    case returnSends
    /// Return and Shift+Return both insert a newline; only ⌘Return sends.
    case modifierSends
    /// Shift+Return sends the message; Return inserts a newline. (⌘⇧Return also sends.)
    case shiftReturnSends

    var id: String { rawValue }
    static let storageKey = "nucleic.composer.submitKey"

    var label: String {
        switch self {
        case .returnSends: "Return"
        case .modifierSends: "⌘ + Return"
        case .shiftReturnSends: "⇧ + Return"
        }
    }

    var detail: String {
        switch self {
        case .returnSends: "Press Return to send. Shift+Return adds a new line."
        case .modifierSends: "Press ⌘Return to send. Return and Shift+Return add a new line."
        case .shiftReturnSends: "Press Shift+Return to send. Return adds a new line."
        }
    }

    /// Whether a Return key event with these modifiers should send the message. Kept here,
    /// separately from the text view, so every composer shares the same shortcut contract.
    func sends(command: Bool, shift: Bool) -> Bool {
        switch self {
        case .returnSends:
            command || !shift
        case .modifierSends:
            command
        case .shiftReturnSends:
            shift
        }
    }
}

/// Small glyph mirroring the keystroke that sends the message, so the send button shows
/// exactly which key fires it.
struct SubmitKeyIcon: View {
    let mode: SubmitKeyMode

    var body: some View {
        switch mode {
        case .returnSends:
            Image(systemName: "return")
                .font(.system(size: 16, weight: .semibold))
        case .modifierSends:
            HStack(spacing: 1) {
                Image(systemName: "command")
                Image(systemName: "return")
            }
            .font(.system(size: 12, weight: .semibold))
        case .shiftReturnSends:
            HStack(spacing: 1) {
                Image(systemName: "shift")
                Image(systemName: "return")
            }
            .font(.system(size: 12, weight: .semibold))
        }
    }
}

/// A multiline chat input backed by `NSTextView` so the composer can grow with the
/// text, scroll once it reaches its max height, and distinguish Return /
/// Shift+Return / ⌘Return for sending vs. inserting a newline — none of which the
/// SwiftUI `TextField` exposes on macOS. Visual chrome (padding, background) is
/// applied by the caller; this view draws only the text and placeholder.
struct ChatInputField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var submitMode: SubmitKeyMode
    var isEnabled: Bool
    /// The fitted height (one line at rest, growing with the text, capped at half the
    /// window). The caller applies it via `.frame(height:)`; past the cap the text
    /// view scrolls inside that frame. A binding rather than `intrinsicContentSize`
    /// because SwiftUI lets an unconstrained `NSScrollView` grow to fill its parent.
    @Binding var height: CGFloat
    /// Fires when the send keystroke is pressed. The `background` flag carries whether both
    /// Command and Shift were held (⌘⇧Return), so the host can choose to fire off in the
    /// background vs. follow into the result; hosts that don't distinguish simply ignore it.
    var onSend: (_ background: Bool) -> Void
    /// Files/images pasted into or dropped onto the field, handed up so the composer can stage
    /// them as attachment chips. Defaulted so callers that don't accept attachments are unaffected.
    var onAttach: ([ComposerAttachment]) -> Void = { _ in }
    /// Fires true while a file/image drag hovers the field and false when it leaves or drops, so
    /// the composer can light up the drop zone.
    var onDropTargetedChanged: (Bool) -> Void = { _ in }
    /// Fires when Escape is pressed while the field is first responder. Set by hosts that close
    /// on Escape (the floating new-chat overlay): an in-window overlay has no sheet cancel
    /// action, and the text view would otherwise swallow Escape itself. `nil` leaves the text
    /// view's default Escape behavior untouched.
    var onEscape: (() -> Void)?
    /// Moves the Intelligence rail one detent: ⌘⌥↑/⌘⌥→ pass `+1`, ⌘⌥↓/⌘⌥← pass `-1`. Lets the
    /// level be adjusted mid-sentence without leaving the field or reaching for the rail. `nil`
    /// for hosts with no rail (the quick-capture box), which leaves the chord untouched there.
    var onIntelligenceStep: ((Int) -> Void)?
    /// A recognized `/override:<model>-<effort>` token. Its UTF-16 range is rendered as a muted,
    /// monospaced chunk so the control syntax is visually distinct from the prompt it controls.
    var modelOverride: ComposerModelOverride? = nil
    /// When true, the field grabs first-responder focus once it's on-screen — for sheets/panels
    /// (e.g. the quick-capture idea box) that should be ready to type into the moment they open.
    /// Off by default so an inline composer doesn't steal focus on appear.
    var autoFocus = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// Resting height when no window is available yet — one line plus insets, so the
    /// composer starts at its prior single-line size instead of flashing tall/short.
    /// Computed from the same font metrics `recomputeHeight()` uses for `minH`
    /// (`defaultLineHeight` + the top/bottom `textContainerInset`), so an empty field
    /// starts at the exact height it settles to and never visibly shrinks on open.
    static let restingHeight: CGFloat = {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        return lineHeight + 2 * 2  // textContainerInset.height (2) on top and bottom
    }()

    func makeNSView(context: Context) -> HeightTrackingScrollView {
        let textView = ComposerTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        // Match the transcript's prose exactly rather than using `.labelColor`, which is a
        // full-strength black in light mode — noticeably darker than the messages above, so a
        // draft read heavier than the conversation it was about to join.
        textView.textColor = AppTheme.primaryTextNSColor
        textView.insertionPointColor = AppTheme.primaryTextNSColor
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.lineFragmentPadding = 0
        textView.string = text
        textView.placeholderString = placeholder
        // Accept file/image drags in addition to the text view's own drag types (don't replace
        // them — that would break dragging text into the field). Whichever type fires, the drop
        // handler re-reads the pasteboard for files or images.
        let mediaTypes: [NSPasteboard.PasteboardType] = [
            .fileURL, .png, .tiff, .pdf, NSPasteboard.PasteboardType("public.jpeg"),
        ]
        textView.registerForDraggedTypes(textView.registeredDraggedTypes + mediaTypes)

        let scroll = HeightTrackingScrollView()
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        // Overlay from the start; the override above keeps AppKit from switching it back.
        scroll.scrollerStyle = .overlay
        // The field never scrolls horizontally (the container tracks the view's width), so a
        // trackpad swipe must not rubber-band sideways either. Vertical elasticity is managed
        // dynamically in `recomputeHeight()` — none until the text actually overflows, so a
        // fitted field doesn't scroll or bounce at all.
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none

        context.coordinator.textView = textView
        context.coordinator.scrollView = scroll
        context.coordinator.pendingAutoFocus = autoFocus
        scroll.onLayout = { [weak coordinator = context.coordinator] in
            coordinator?.recomputeHeight()
            // Deliberately *not* `focusIfNeeded()`: this closure runs inside the window's
            // display cycle, which is no place to change the first responder.
            coordinator?.scheduleFocusIfNeeded()
        }
        apply(to: textView, coordinator: context.coordinator, forceStyle: true)
        context.coordinator.recomputeHeight()
        // The window isn't attached yet in makeNSView; try once on the next runloop (and again
        // from onLayout above) so focus lands as soon as the field is on-screen.
        if autoFocus {
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                coordinator?.focusIfNeeded()
            }
        }
        return scroll
    }

    /// Drop the field's undo history before the text view goes away, so no action can outlive
    /// the view it would act on. See `Coordinator.fieldUndoManager`.
    static func dismantleNSView(_ scroll: HeightTrackingScrollView, coordinator: Coordinator) {
        coordinator.fieldUndoManager.removeAllActions()
    }

    func updateNSView(_ scroll: HeightTrackingScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? ComposerTextView else { return }
        let textChanged = textView.string != text
        if textChanged {
            // `NSTextView.string =` always collapses its selection to the end, even when the
            // replacement is only SwiftUI catching up with a native edit. Parent invalidations
            // can land while a mouse click is moving the caret, so keep the active editor's
            // selection stable across the model-to-view reconciliation.
            let isActiveEditor = textView.window?.firstResponder === textView
            textView.replaceString(text, preservingSelection: isActiveEditor)
        }
        apply(to: textView, coordinator: context.coordinator, forceStyle: textChanged)
        // The composer re-renders with every parent update — every streamed transcript
        // event — so the height pass (a full `ensureLayout`) runs only when this update
        // actually replaced the text. Typing recomputes via `textDidChange`, and window
        // resizes via the scroll view's `onLayout`; nothing else can change the height.
        //
        // This path only ever fires for a *replacement* the user didn't type — a chat
        // switch, a reverted message, a clear-after-send, a mesh draft landing — never for
        // organic growth while typing. Write the resulting height back without animation:
        // the ancestor `.animation(value: composerHeight)` in `SessionDetailView` otherwise
        // still applies its spring to a same-frame write, and an unrelated timing race with
        // that view's own settle window intermittently let a session switch's height jump
        // ride the spring, visibly sliding the field instead of snapping to the new chat's.
        if textChanged { context.coordinator.recomputeHeight(animated: false) }
        // A locked field is mirroring another device's live draft: keep its tail — where that
        // typing is happening — in view once the text outgrows the field.
        if textChanged, !isEnabled {
            textView.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0))
        }
    }

    /// Push the current SwiftUI-side configuration onto the text view. Called from
    /// both make/update so the two paths can't drift. Each display-affecting property
    /// is written only on change — an unconditional set (notably `placeholderString`,
    /// whose didSet marks the view dirty) forced a redraw on every SwiftUI re-render.
    private func apply(
        to textView: ComposerTextView,
        coordinator: Coordinator,
        forceStyle: Bool
    ) {
        if textView.placeholderString != placeholder { textView.placeholderString = placeholder }
        if textView.isEditable != isEnabled {
            textView.isEditable = isEnabled
            textView.isSelectable = isEnabled
            textView.alphaValue = isEnabled ? 1 : 0.5
        }
        textView.submitMode = submitMode
        textView.onSend = { [weak textView, weak coordinator] background in
            guard let textView, textView.isEditable else { return }
            coordinator?.parent.onSend(background)
        }
        // Route through the coordinator's live `parent` so these never capture a stale closure.
        textView.onAttach = { [weak coordinator] attachments in
            coordinator?.parent.onAttach(attachments)
        }
        textView.onDropTargetedChanged = { [weak coordinator] targeted in
            coordinator?.parent.onDropTargetedChanged(targeted)
        }
        // Nil-ness gates the text view's Escape interception (see `cancelOperation`), so only
        // install a closure when the host actually handles Escape.
        textView.onEscape = onEscape == nil ? nil : { [weak coordinator] in
            coordinator?.parent.onEscape?()
        }
        // Same gating: nil leaves ⌘⌥-arrow unclaimed, so the field ignores it as it did before.
        textView.onIntelligenceStep = onIntelligenceStep == nil ? nil : { [weak coordinator] delta in
            coordinator?.parent.onIntelligenceStep?(delta)
        }
        let overrideRange = modelOverride?.range
        if forceStyle || !coordinator.hasAppliedModelOverrideStyle
            || coordinator.appliedModelOverrideRange != overrideRange
        {
            textView.applyModelOverrideStyle(range: overrideRange)
            coordinator.appliedModelOverrideRange = overrideRange
            coordinator.hasAppliedModelOverrideStyle = true
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputField
        weak var textView: ComposerTextView?
        weak var scrollView: HeightTrackingScrollView?
        /// Set when `autoFocus` is on; cleared once focus actually lands (the field needs a
        /// window first, which it lacks in `makeNSView`), so it fires exactly once.
        var pendingAutoFocus = false
        /// Full attributed-storage styling is needed only when the directive range changes (or an
        /// external replacement resets the storage). Parent transcript updates must not restyle
        /// the entire draft at streaming cadence.
        var hasAppliedModelOverrideStyle = false
        var appliedModelOverrideRange: NSRange?
        /// Coalesces TextKit fitting to the next run-loop turn. Native text insertion completes
        /// immediately; a burst of key events pays at most one `ensureLayout` pass per turn.
        private var heightRecomputeScheduled = false
        /// Coalesces the auto-focus hop out of the layout pass; see `scheduleFocusIfNeeded()`.
        private var focusHopScheduled = false
        /// Undo history private to this field, handed to the text view by `undoManager(for:)`.
        ///
        /// Left to itself an `NSTextView` registers its edits with the *window's* undo manager —
        /// one stack shared by every composer, code block, and file editor in that window — and
        /// AppKit's registrations neither retain the text view they act on nor unregister when it
        /// goes away. A composer torn down by SwiftUI (switching sessions, closing the ⌘N overlay,
        /// dismissing the quick-capture box) therefore left live actions behind pointing at freed
        /// memory, and pressing ⌘Z past the current field's own edits popped one and messaged that
        /// dangling pointer: `-[_NSUndoStack popAndInvoke]` → `EXC_BAD_ACCESS`.
        ///
        /// Owning the stack here scopes undo to the field being typed in — which is also what the
        /// user means by ⌘Z in a composer — and lets it die with the view that registered it.
        let fieldUndoManager = UndoManager()

        init(_ parent: ChatInputField) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { fieldUndoManager }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            scheduleHeightRecompute()
        }

        private func scheduleHeightRecompute() {
            guard !heightRecomputeScheduled else { return }
            heightRecomputeScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.heightRecomputeScheduled = false
                self.recomputeHeight()
            }
        }

        /// Make the text view first responder once it has a window — the auto-focus path for a
        /// freshly presented sheet/panel. No-ops after it succeeds so later layout passes (window
        /// resize, text growth) don't yank focus back.
        func focusIfNeeded() {
            guard pendingAutoFocus, let textView, let window = textView.window else { return }
            window.makeFirstResponder(textView)
            pendingAutoFocus = false
        }

        /// `focusIfNeeded()` from a context that may be inside the window's display cycle.
        ///
        /// `NSView.layout()` runs under `-[NSWindow displayIfNeeded]`, and changing the first
        /// responder there re-enters AppKit in the middle of a pass it has not finished:
        /// resigning and becoming first responder invalidates the text view's display, and the
        /// SwiftUI focus handlers it can run are free to mutate the very hierarchy AppKit is
        /// walking. That is how a view ends up dirtied against an ancestor it no longer has —
        /// the shape of the `NSViewGetTransformToDescendant` assertion (an abort inside
        /// `_updateLayerBackedness` → `-[NSTextView setNeedsDisplayInRect:]` → `_dirtyRect`)
        /// seen in the 0.7.0 (985) crash report. One runloop hop puts the responder change back
        /// outside the display cycle, where it belongs.
        ///
        /// Coalesced, and a no-op once focus has landed, so the layout passes that follow every
        /// keystroke cost nothing.
        func scheduleFocusIfNeeded() {
            guard pendingAutoFocus, !focusHopScheduled else { return }
            focusHopScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.focusHopScheduled = false
                self.focusIfNeeded()
            }
        }

        /// Report the fitted height: one line at rest, growing with the text, capped
        /// at half the window's height (beyond which the text view scrolls).
        ///
        /// `animated` distinguishes organic growth (typing, a window resize) — which should
        /// ride whatever spring the caller has armed for `composerHeight` — from a height
        /// change caused by text the user didn't type (see the `updateNSView` call site),
        /// which must snap instantly regardless of that ambient animation.
        func recomputeHeight(animated: Bool = true) {
            guard let textView,
                  let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let font = textView.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let lineHeight = layoutManager.defaultLineHeight(for: font)
            let inset = textView.textContainerInset.height * 2
            let content = layoutManager.usedRect(for: container).height + inset
            let minH = lineHeight + inset
            // No taller than half the window; fall back to ~6 lines before it's onscreen.
            // For a field hosted in a sheet (e.g. the quick-capture to-do box), measuring
            // "half the window" against `textView.window` would be self-referential — the
            // sheet window's own size derives from this field — so cap against the sheet's
            // parent, the real app window, a stable reference. Fields hosted in the app
            // window itself (the inline composers, and the floating ⌘N panel, which is an
            // in-window overlay — see `NewChatComposerOverlay` — precisely so no window ever
            // resizes with the text) have no sheet parent and use their own window; the
            // floating panel layers its own pane-derived ceiling on top via `maxEntryHeight`.
            let referenceWindow = textView.window?.sheetParent ?? textView.window
            let windowHalf = referenceWindow.map { $0.contentLayoutRect.height / 2 }
            let maxH = max(minH, windowHalf ?? (lineHeight * 6 + inset))
            let clamped = min(max(content, minH), maxH)
            // Scrolling (and its rubber-band) becomes available only once the text overflows
            // the field's visible frame; a fitted field must not scroll or bounce at all.
            // Compare against the clip view's real laid-out height, not `clamped`: the caller
            // can frame the field shorter than the fitted height (the floating panel's
            // `maxEntryHeight`, the home hero's floor), and the clip bounds are the one
            // ground truth for what is actually visible. Runs ahead of the height guard
            // below — overflow can change while the fitted height stays pinned at its cap.
            if let scrollView {
                let overflows = content > scrollView.contentView.bounds.height + 0.5
                scrollView.verticalScrollElasticity = overflows ? .automatic : .none
            }
            guard abs(parent.height - clamped) > 0.5 else { return }
            // Defer the binding write: recompute can fire from inside a SwiftUI
            // update (updateNSView) or AppKit layout pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard animated else {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        self.parent.height = clamped
                    }
                    return
                }
                self.parent.height = clamped
            }
        }
    }
}

/// Scroll view that notifies on relayout (e.g. width changes from a window resize)
/// so the fitted height can be recomputed for the new text wrapping.
final class HeightTrackingScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    /// `NSTextView` installs the I-beam directly when it handles a click. In a normal AppKit
    /// hierarchy the next cursor rect under the pointer replaces it as soon as the pointer leaves,
    /// but the SwiftUI views surrounding this representable do not consistently install an arrow
    /// rect. That is especially visible in Home's tall, otherwise-empty hero field: the I-beam can
    /// remain current across the whole window until AppKit's next cursor-rect rebuild.
    ///
    /// Track the scroll view rather than its document view so this covers the field's exact visible
    /// bounds even when an empty `NSTextView` is shorter than the Home composer's minimum height.
    private var cursorExitTrackingArea: NSTrackingArea?

    /// Force overlay-style scrollers, rejecting the system's legacy style ("Show scroll
    /// bars: Always", common with a mouse attached). A legacy scroller consumes layout
    /// width when it appears, which re-wraps the text one line taller, which grows the
    /// fitted height, which makes the content fit so the auto-hiding scroller disappears,
    /// which widens the text back, re-wraps it shorter, shrinks the height, and brings the
    /// scroller back — an endless oscillation that reads as the floating (⌘N/⌘⇧N) composer
    /// bouncing/creeping downward with its text squashed (the sheet window resizes with
    /// every cycle), and as a subtler jitter in the inline composers. Overlay scrollers
    /// take no layout width, so scroller visibility can never feed back into text wrap.
    /// AppKit re-applies the user's preferred style after init and on preference changes
    /// through this setter, so coercing it here keeps the style pinned for good.
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { _ = newValue; super.scrollerStyle = .overlay }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorExitTrackingArea { removeTrackingArea(cursorExitTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        cursorExitTrackingArea = area
    }

    override func mouseExited(with event: NSEvent) {
        // `set()` is intentional: the text view also sets (rather than pushes) its cursor, so
        // there is no balanced cursor-stack entry to pop here.
        NSCursor.arrow.set()
        super.mouseExited(with: event)
    }

    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// Text view that routes Return/Shift+Return/⌘Return to send-or-newline per the
/// active `SubmitKeyMode`, and paints a placeholder when empty.
final class ComposerTextView: NSTextView {
    var placeholderString: String = "" { didSet { needsDisplay = true } }
    var submitMode: SubmitKeyMode = .modifierSends
    /// Send callback; the flag is true when Command and Shift were held (⌘⇧Return).
    var onSend: ((_ background: Bool) -> Void)?
    /// Files/images pasted or dropped onto the field. Set by `ChatInputField`.
    var onAttach: (([ComposerAttachment]) -> Void)?
    /// Drag-hover state for the field's drop-zone highlight.
    var onDropTargetedChanged: ((Bool) -> Void)?
    /// Escape handler for hosts that close on Escape (the floating new-chat overlay). When set,
    /// Escape runs it instead of the text view's default `cancelOperation` handling.
    var onEscape: (() -> Void)?
    /// Intelligence-rail step for ⌘⌥-arrow (see `ChatInputField.onIntelligenceStep`). When set,
    /// it claims ⌘⌥↑/⌘⌥↓/⌘⌥←/⌘⌥→, a chord the field has no motion of its own bound to.
    var onIntelligenceStep: ((Int) -> Void)?

    /// Repaint only the composer-control token while keeping the backing string plain text. The
    /// token therefore remains freely editable and undoable, but reads as its own muted chunk.
    func applyModelOverrideStyle(range: NSRange?) {
        guard let storage = textStorage else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        if fullRange.length > 0 {
            storage.addAttributes([
                .foregroundColor: AppTheme.primaryTextNSColor,
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                .backgroundColor: NSColor.clear,
            ], range: fullRange)
        }
        if let range,
           range.location != NSNotFound,
           range.location >= 0,
           NSMaxRange(range) <= storage.length
        {
            storage.addAttributes([
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.monospacedSystemFont(
                    ofSize: NSFont.systemFontSize - 0.5, weight: .medium),
                .backgroundColor: NSColor.tertiaryLabelColor.withAlphaComponent(0.12),
            ], range: range)
        }
        storage.endEditing()
        typingAttributes = [
            .foregroundColor: AppTheme.primaryTextNSColor,
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
        ]
    }

    /// Escape reaches the text view as `cancelOperation` (via the standard key binding). With
    /// no host handler installed, defer to the superclass so inline composers keep the default
    /// behavior (e.g. dismissing an in-progress completion).
    override func cancelOperation(_ sender: Any?) {
        if let onEscape {
            onEscape()
        } else {
            super.cancelOperation(sender)
        }
    }

    /// Replace externally-owned text without letting AppKit throw away a selection the user is
    /// actively moving. `NSTextView.string =` unconditionally moves the insertion point to the
    /// end; clamping also makes this safe when the replacement is shorter than the old draft.
    func replaceString(_ replacement: String, preservingSelection: Bool) {
        let ranges = selectedRanges
        // Assigning `string` bypasses the undo machinery, so every action already on the stack
        // describes a buffer that no longer exists — replaying one would apply a stale range to
        // different (often shorter) text. An external replacement — the draft cleared after send,
        // or swapped when SwiftUI reuses this field for another session — ends the undo history.
        undoManager?.removeAllActions()
        string = replacement
        guard preservingSelection else { return }

        let upperBound = (replacement as NSString).length
        selectedRanges = ranges.map { value in
            let range = value.rangeValue
            let location = min(range.location, upperBound)
            let length = min(range.length, upperBound - location)
            return NSValue(range: NSRange(location: location, length: length))
        }
    }

    // MARK: Paste

    /// Intercept ⌘V when the clipboard holds files or an image, staging them as attachments
    /// instead of pasting a path/picture into the text. Ordinary text (including rich text that
    /// merely carries an image rep) falls through to the normal paste.
    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        if let onAttach, ComposerAttachment.pasteboardHasAttachments(pasteboard) {
            let attachments = ComposerAttachment.fromPasteboard(pasteboard)
            if !attachments.isEmpty {
                onAttach(attachments)
                return
            }
        }
        super.paste(sender)
    }

    // MARK: Drag & drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if ComposerAttachment.pasteboardHasDraggableMedia(sender.draggingPasteboard) {
            onDropTargetedChanged?(true)
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if ComposerAttachment.pasteboardHasDraggableMedia(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDropTargetedChanged?(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if ComposerAttachment.pasteboardHasDraggableMedia(sender.draggingPasteboard) { return true }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDropTargetedChanged?(false)
        let pasteboard = sender.draggingPasteboard
        if let onAttach, ComposerAttachment.pasteboardHasDraggableMedia(pasteboard) {
            let attachments = ComposerAttachment.fromPasteboard(pasteboard)
            if !attachments.isEmpty {
                onAttach(attachments)
                return true
            }
        }
        return super.performDragOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        // Escape closes the hosting overlay when a handler is installed. Never while an input
        // method is composing — there Escape must keep cancelling the marked text.
        if event.keyCode == 53, let onEscape, !hasMarkedText() {  // Escape
            onEscape()
            return
        }
        // ⌘⌥-arrow moves the Intelligence rail instead of the insertion point.
        //
        // The chord is ⌘⌥ because the obvious alternatives are all taken: bare ⌥-arrow is
        // by-word/by-paragraph motion and ⌘-arrow is line/document motion (both of which the
        // field must keep), while ⌃-arrow is Mission Control and ⌃⌥-arrow is window tiling —
        // those two never even reach the app, since the WindowServer claims them first.
        // Matched exactly, so every other combination keeps its standard meaning. Not while an
        // input method is composing, where the arrows still pick a candidate.
        if let onIntelligenceStep, !hasMarkedText(),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .option]
        {
            switch event.keyCode {
            case 126, 124: onIntelligenceStep(+1); return  // Up, Right
            case 125, 123: onIntelligenceStep(-1); return  // Down, Left
            default: break
            }
        }
        let isReturn = event.keyCode == 36 || event.keyCode == 76  // Return, numeric-keypad Enter
        // Don't hijack Return while an input method is composing (e.g. confirming
        // a Pinyin/Kana candidate), and never send from a disabled composer.
        if isReturn, isEditable, !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let shift = flags.contains(.shift)
            let command = flags.contains(.command)
            if submitMode.sends(command: command, shift: shift) {
                // ⌘⇧Return asks the host to fire off in the background rather than follow into
                // the result. In Shift+Return mode, Shift alone is the normal foreground send.
                onSend?(command && shift)
                return
            }
            // Otherwise fall through so AppKit inserts the newline.
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderString.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.placeholderTextColor,
            .font: font ?? .systemFont(ofSize: NSFont.systemFontSize),
        ]
        let padding = textContainer?.lineFragmentPadding ?? 0
        let point = NSPoint(x: textContainerInset.width + padding, y: textContainerInset.height)
        placeholderString.draw(at: point, withAttributes: attrs)
    }
}
