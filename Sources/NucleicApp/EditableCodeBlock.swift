import AppKit
import SwiftUI

/// A fenced code block in the transcript, with a hover cluster of affordances:
/// copy, edit-in-place, and undo.
///
/// A fenced block is the agent's way of handing over something copy-verbatim — but
/// the handoff is rarely *quite* right (a path, a flag, a placeholder). Editing the
/// block before copying keeps that tweak where the user is already looking instead of
/// sending them to the pasteboard and back. Edits are view-local: they change what the
/// copy button puts on the pasteboard, never the stored transcript, so undo can always
/// restore the agent's original text.
struct EditableCodeBlock: View {
    /// The agent's original code. Undo always returns here.
    let code: String
    var bodySize: CGFloat = 15

    /// The committed text — what copy uses and what the block renders when not editing.
    @State private var saved: String
    /// The in-progress buffer. Discarded on undo, promoted to `saved` on save.
    @State private var draft: String
    @State private var editing = false
    @State private var hovering = false
    /// Height the draft text needs, reported by the editor's own layout manager and already
    /// rounded up to a whole point. 0 until the editor has laid out once.
    @State private var fittedTextHeight: CGFloat = 0

    init(code: String, bodySize: CGFloat = 15) {
        self.code = code
        self.bodySize = bodySize
        _saved = State(initialValue: code)
        _draft = State(initialValue: code)
    }

    /// What the user currently sees, and what lands on the pasteboard.
    private var current: String { editing ? draft : saved }
    private var modified: Bool { current != code }
    /// Undo appears only once the text actually differs from the agent's original, and
    /// stays for as long as it does — saved or not. An untouched editor has nothing to
    /// revert, so it shows no undo.
    private var showsUndo: Bool { modified }
    /// The cluster is hover-revealed like the rest of the transcript's chrome, but an
    /// open editor keeps it pinned: the save button can't hide while it's the only way out.
    private var showsControls: Bool { hovering || editing }

    var body: some View {
        content
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 6))
            .overlay(alignment: .topTrailing) { controls }
            .onHover { hovering = $0 }
            // A streaming message re-emits the block as it grows. Track the new text
            // while it's untouched; once the user has edited, their text wins.
            .onChange(of: code) { previous, updated in
                guard !editing, saved == previous else { return }
                saved = updated
                draft = updated
            }
    }

    @ViewBuilder private var content: some View {
        if editing {
            CodeBlockEditor(
                text: $draft,
                fontSize: bodySize,
                fittedHeight: $fittedTextHeight)
                .frame(height: editorHeight)
                // Together with the editor's own text-container inset this matches the
                // read-only padding, so committing an edit doesn't shift the code.
                .padding(4)
        } else {
            ReadOnlyCodeBlock(text: current, fontSize: bodySize)
                // A transcript table row starts at an estimated height. The code surface
                // knows its exact unwrapped height and must not accept a smaller proposal:
                // doing so turns complete code into a two-line ellipsis until some unrelated
                // interaction happens to remeasure the row.
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if showsUndo {
                GlyphButton(systemName: "arrow.uturn.backward", help: "Undo edits", action: undo)
                    .transition(.opacity)
            }
            GlyphButton(
                systemName: editing ? "checkmark" : "pencil",
                help: editing ? "Save edits" : "Edit code",
                tint: editing ? Color.green : Color.secondary,
                action: toggleEditing)
            CopyButton(text: current, help: "Copy code")
        }
        .padding(6)
        .opacity(showsControls ? 1 : 0)
        .animation(.easeInOut(duration: 0.15), value: showsControls)
        .animation(.easeInOut(duration: 0.15), value: showsUndo)
        // Don't let a fully-faded cluster eat clicks meant for the text.
        .allowsHitTesting(showsControls)
    }

    // MARK: - editor sizing

    /// Sized to the text, with no ceiling: the editor grows with its content and never
    /// scrolls vertically. It renders inside the transcript's scroll surface, where an
    /// inner vertical scroller swallowed the wheel the moment the pointer crossed a long
    /// snippet, freezing transcript scrolling — a tall row is the transcript's problem to
    /// lay out, and the virtualized table sizes rows to content.
    private var editorHeight: CGFloat {
        guard fittedTextHeight > 0 else {
            // First frame, before the editor has laid out: the same font metrics it will
            // use, so an unwrapped snippet opens at exactly its final height.
            let lines = draft.components(separatedBy: "\n").count
            return CodeBlockEditor.height(forLines: lines, fontSize: bodySize)
        }
        return fittedTextHeight
    }

    private func toggleEditing() {
        if editing {
            saved = draft
            editing = false
        } else {
            draft = saved
            editing = true
        }
    }

    private func undo() {
        draft = code
        saved = code
    }
}

/// Selectable, read-only code with one job: preserve every line verbatim while allowing a
/// genuinely long line to scroll sideways.
///
/// SwiftUI's horizontal `ScrollView` + `Text` is deliberately not used here. In a transcript
/// table cell the text accepts the cell's estimated height and truncates, and the nested scroll
/// view claims vertical wheel gestures while the pointer is over it. An AppKit leaf gives us an
/// exact unwrapped height and lets the two axes route explicitly.
private struct ReadOnlyCodeBlock: NSViewRepresentable {
    let text: String
    let fontSize: CGFloat

    func makeNSView(context: Context) -> CodeBlockHorizontalScrollView {
        let scroll = CodeBlockHorizontalScrollView()
        scroll.configure(text: text, fontSize: fontSize)
        return scroll
    }

    func updateNSView(_ scroll: CodeBlockHorizontalScrollView, context: Context) {
        scroll.configure(text: text, fontSize: fontSize)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView scroll: CodeBlockHorizontalScrollView,
        context: Context
    ) -> CGSize? {
        let natural = scroll.layOutDocument(minimumWidth: proposal.width ?? 0)
        return CGSize(width: proposal.width ?? natural.width, height: natural.height)
    }
}

/// The native horizontal scroll surface behind `ReadOnlyCodeBlock`.
///
/// It owns no vertical range. Dominantly vertical gestures are sent straight to the enclosing
/// transcript scroll view, while horizontal/shift-wheel gestures continue to pan long code.
final class CodeBlockHorizontalScrollView: NSScrollView {
    private static let textInset = NSSize(width: 8, height: 8)
    private static let effectivelyUnbounded: CGFloat = 1_000_000

    private let codeTextView: NSTextView
    private var configuredText = ""
    private var configuredFontSize: CGFloat = 0

    override init(frame frameRect: NSRect) {
        let textView = NSTextView(frame: .zero)
        codeTextView = textView
        super.init(frame: frameRect)

        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        horizontalScrollElasticity = .automatic
        verticalScrollElasticity = .none
        autohidesScrollers = true
        scrollerStyle = .overlay

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textColor = NSColor(AppTheme.primaryText)
        textView.textContainerInset = Self.textInset
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(
            width: Self.effectivelyUnbounded, height: Self.effectivelyUnbounded)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.containerSize = NSSize(
            width: Self.effectivelyUnbounded, height: Self.effectivelyUnbounded)
        documentView = textView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, fontSize: CGFloat) {
        var changed = false
        if configuredText != text {
            configuredText = text
            codeTextView.string = text
            changed = true
        }
        if configuredFontSize != fontSize {
            configuredFontSize = fontSize
            codeTextView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
            changed = true
        }
        guard changed else { return }
        _ = layOutDocument(minimumWidth: contentSize.width)
        needsLayout = true
        invalidateIntrinsicContentSize()
    }

    /// Returns the unwrapped document size and makes the document at least as wide as its
    /// viewport. That minimum is what keeps short snippets leading-aligned instead of floating
    /// in the center of a full-width code block.
    @discardableResult
    func layOutDocument(minimumWidth: CGFloat) -> CGSize {
        guard let layoutManager = codeTextView.layoutManager,
              let container = codeTextView.textContainer else {
            return CGSize(width: minimumWidth, height: 1)
        }
        container.containerSize = NSSize(
            width: Self.effectivelyUnbounded, height: Self.effectivelyUnbounded)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        let lineHeight = layoutManager.defaultLineHeight(
            for: codeTextView.font
                ?? .monospacedSystemFont(ofSize: max(configuredFontSize, 1), weight: .regular))
        let natural = CGSize(
            width: ceil(max(used.width, 1) + Self.textInset.width * 2),
            height: ceil(max(used.height, lineHeight) + Self.textInset.height * 2))
        codeTextView.frame.size = CGSize(
            width: max(natural.width, minimumWidth), height: natural.height)
        return natural
    }

    override func layout() {
        super.layout()
        _ = layOutDocument(minimumWidth: contentSize.width)
    }

    nonisolated static func routesWheelToTranscript(deltaX: CGFloat, deltaY: CGFloat) -> Bool {
        deltaY != 0 && abs(deltaY) >= abs(deltaX)
    }

    override func scrollWheel(with event: NSEvent) {
        guard Self.routesWheelToTranscript(
            deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY)
        else {
            super.scrollWheel(with: event)
            return
        }
        if let transcript = enclosingScrollView {
            transcript.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

/// The text view behind an editing `EditableCodeBlock`.
///
/// An `NSTextView` rather than SwiftUI's `TextEditor`, for the two things the transcript
/// makes visible (the same reason the composer drops to AppKit — see `ChatInputField`):
///
/// * **Scrolling.** `TextEditor` is an `NSScrollView` that claims the wheel whether or not
///   its text overflows, so hovering a code block stranded the transcript behind it. Here
///   the editor grows to its full height and always hands the wheel back to the transcript.
/// * **Height.** `TextEditor`'s height can only be guessed at from outside, and a guess
///   drifts a fraction of a point per line — enough that a tall block was fractionally
///   taller than its frame (hence scrollable while looking like it fit) and enough to land
///   the block, and every row below it, off the pixel grid, which is what made text look
///   soft. Measuring with the layout manager that actually draws the text is exact, and
///   the result is rounded up to a whole point.
private struct CodeBlockEditor: NSViewRepresentable {
    @Binding var text: String
    let fontSize: CGFloat
    /// Height the text needs, insets included, rounded up to a whole point.
    @Binding var fittedHeight: CGFloat

    /// Paired with the caller's 4pt padding this reproduces the read-only block's 8pt
    /// inset, so the code sits in the same place in both states.
    private static let textInset = NSSize(width: 4, height: 4)

    static func font(_ size: CGFloat) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The height `lines` unwrapped lines occupy, from the same metrics the text view uses.
    static func height(forLines lines: Int, fontSize: CGFloat) -> CGFloat {
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font(fontSize))
        return ceil(CGFloat(max(lines, 1)) * lineHeight + textInset.height * 2)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> CodeBlockScrollView {
        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        // It's code — none of AppKit's prose conveniences belong here.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.font = Self.font(fontSize)
        textView.textColor = NSColor(AppTheme.primaryText)
        textView.insertionPointColor = NSColor(AppTheme.primaryText)
        textView.drawsBackground = false
        textView.textContainerInset = Self.textInset
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        // Wrap at the block's width instead of scrolling sideways, and let the inset above
        // be the whole of the leading gap so the text lines up with the rendered block.
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.string = text

        let scroll = CodeBlockScrollView()
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        // The editor never scrolls: it is sized to its text (see `editorHeight`), and the
        // scroll view exists only as the text view's conventional container.
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .none

        context.coordinator.textView = textView
        scroll.onLayout = { [weak coordinator = context.coordinator] in
            coordinator?.recomputeHeight()
        }
        context.coordinator.recomputeHeight()
        return scroll
    }

    /// Drop the block's undo history before the text view goes away, so no action can outlive
    /// the view it would act on. See `Coordinator.blockUndoManager`.
    static func dismantleNSView(_ scroll: CodeBlockScrollView, coordinator: Coordinator) {
        coordinator.blockUndoManager.removeAllActions()
    }

    func updateNSView(_ scroll: CodeBlockScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.font != Self.font(fontSize) { textView.font = Self.font(fontSize) }
        // The binding changed from outside — an undo, or a save-then-reopen. Keep the caret
        // in range rather than letting AppKit fling it to the end of a shorter buffer.
        if textView.string != text {
            let caret = textView.selectedRange()
            // Assigning `string` bypasses the undo machinery, so the stack now describes a buffer
            // that is gone. Notably this is the block's own Undo button reverting to the agent's
            // original: ⌘Z afterwards must not replay edits recorded against the discarded text.
            textView.undoManager?.removeAllActions()
            textView.string = text
            let length = (text as NSString).length
            textView.setSelectedRange(NSRange(location: min(caret.location, length), length: 0))
            context.coordinator.recomputeHeight()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeBlockEditor
        weak var textView: NSTextView?
        /// Undo history private to this block rather than the window's shared stack — the same
        /// reason the composer owns its own; see `ChatInputField.Coordinator.fieldUndoManager`.
        /// A transcript scrolls editable blocks in and out of existence constantly, so this is
        /// the biggest source of undo actions that would otherwise outlive their text view.
        let blockUndoManager = UndoManager()

        init(_ parent: CodeBlockEditor) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { blockUndoManager }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            recomputeHeight()
        }

        /// Report the height the text actually occupies.
        func recomputeHeight() {
            guard let textView,
                  let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            // Whole points only: this height flows into the transcript's layout, and a
            // fractional one puts this row and everything under it off the pixel grid.
            let fitted = ceil(used + textView.textContainerInset.height * 2)
            guard abs(parent.fittedHeight - fitted) > 0.5 else { return }
            // Defer the binding write: this can fire from inside a SwiftUI update or an
            // AppKit layout pass.
            DispatchQueue.main.async { [weak self] in
                self?.parent.fittedHeight = fitted
            }
        }
    }
}

/// Scroll view for the code editor. It reports relayout (a window resize rewraps the text,
/// changing the fitted height) and never takes the scroll wheel: the editor is sized to its
/// text, so there is never anywhere to scroll to, and the wheel always belongs to the
/// transcript — hovering a code block on the way past must not swallow the scroll.
final class CodeBlockScrollView: NSScrollView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func scrollWheel(with event: NSEvent) {
        // Hand the event to the transcript's scroll view directly. Walking the responder
        // chain instead can dead-end on a SwiftUI host view that neither scrolls nor
        // forwards, which reads to the user as scrolling being dead over a code block.
        if let transcript = enclosingScrollView {
            transcript.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}
