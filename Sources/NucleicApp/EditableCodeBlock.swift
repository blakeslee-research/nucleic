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
                fittedHeight: $fittedTextHeight,
                maximumHeight: maximumEditorHeight)
                .frame(height: editorHeight)
                // Together with the editor's own text-container inset this matches the
                // read-only padding, so committing an edit doesn't shift the code.
                .padding(4)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(current)
                    // Same point size as body/inline code, just monospaced — so code
                    // doesn't shrink relative to the prose.
                    .font(.system(size: bodySize, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // This block scrolls sideways only; vertical wheel events belong to
                    // the transcript behind it.
                    .background(CrossAxisScrollPassthrough())
            }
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

    /// Past this the editor stops growing and starts scrolling, so one long snippet can't
    /// push the rest of the transcript off-screen.
    private static let maximumEditorLines = 24

    private var maximumEditorHeight: CGFloat {
        CodeBlockEditor.height(forLines: Self.maximumEditorLines, fontSize: bodySize)
    }

    /// Sized to the text so short snippets don't open a tall empty editor and long ones
    /// don't push the rest of the transcript off-screen — past that, the editor scrolls.
    private var editorHeight: CGFloat {
        guard fittedTextHeight > 0 else {
            // First frame, before the editor has laid out: the same font metrics it will
            // use, so an unwrapped snippet opens at exactly its final height.
            let lines = draft.components(separatedBy: "\n").count
            return min(CodeBlockEditor.height(forLines: lines, fontSize: bodySize), maximumEditorHeight)
        }
        return min(fittedTextHeight, maximumEditorHeight)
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

/// The text view behind an editing `EditableCodeBlock`.
///
/// An `NSTextView` rather than SwiftUI's `TextEditor`, for the two things the transcript
/// makes visible (the same reason the composer drops to AppKit — see `ChatInputField`):
///
/// * **Scrolling.** `TextEditor` is an `NSScrollView` that claims the wheel whether or not
///   its text overflows, so hovering a code block stranded the transcript behind it. Here
///   the wheel is handed back up unless the code genuinely runs past the bottom.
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
    /// The block's ceiling. Only text taller than this may scroll.
    let maximumHeight: CGFloat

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
        // Starts fitted; `scrollsVertically` turns these on if the text outgrows the block.
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .none

        context.coordinator.textView = textView
        context.coordinator.scrollView = scroll
        scroll.onLayout = { [weak coordinator = context.coordinator] in
            coordinator?.recomputeHeight()
        }
        context.coordinator.recomputeHeight()
        return scroll
    }

    func updateNSView(_ scroll: CodeBlockScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.font != Self.font(fontSize) { textView.font = Self.font(fontSize) }
        // The binding changed from outside — an undo, or a save-then-reopen. Keep the caret
        // in range rather than letting AppKit fling it to the end of a shorter buffer.
        if textView.string != text {
            let caret = textView.selectedRange()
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
        weak var scrollView: CodeBlockScrollView?

        init(_ parent: CodeBlockEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            recomputeHeight()
        }

        /// Report the height the text actually occupies, and tell the scroll view whether
        /// there is anything to scroll.
        func recomputeHeight() {
            guard let textView,
                  let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            // Whole points only: this height flows into the transcript's layout, and a
            // fractional one puts this row and everything under it off the pixel grid.
            let fitted = ceil(used + textView.textContainerInset.height * 2)
            scrollView?.scrollsVertically = fitted > parent.maximumHeight + 0.5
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
/// changing the fitted height) and, crucially, only takes the scroll wheel when the code
/// really overflows — otherwise the wheel goes back to the transcript, so hovering a code
/// block on the way past doesn't swallow the scroll.
final class CodeBlockScrollView: NSScrollView {
    var onLayout: (() -> Void)?

    /// Set from the height pass: true only when the text is taller than the block's ceiling
    /// and there is somewhere to scroll to.
    var scrollsVertically = false {
        didSet {
            guard scrollsVertically != oldValue else { return }
            hasVerticalScroller = scrollsVertically
            verticalScrollElasticity = scrollsVertically ? .automatic : .none
        }
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard scrollsVertically else {
            // Hand the event to the transcript's scroll view directly. Walking the responder
            // chain instead can dead-end on a SwiftUI host view that neither scrolls nor
            // forwards, which reads to the user as scrolling being dead over a code block.
            if let transcript = enclosingScrollView {
                transcript.scrollWheel(with: event)
            } else {
                nextResponder?.scrollWheel(with: event)
            }
            return
        }
        super.scrollWheel(with: event)
    }
}

/// Stops a horizontally-scrolling block from swallowing vertical scrolls.
///
/// A SwiftUI `ScrollView(.horizontal)` is an `NSScrollView` that, left alone, keeps elastic
/// bounce on *both* axes — so it accepts a vertical wheel event, rubber-bands a few points,
/// and the transcript underneath never moves. Turning off vertical elasticity leaves it with
/// nothing to do on that axis, and AppKit passes the event up to the enclosing scroll view.
/// Sideways scrolling through a long line is untouched.
///
/// Reaches its scroll view the way `SidebarScrollElasticityConfigurator` does: an invisible
/// host inside the content walks up to the nearest enclosing `NSScrollView`.
private struct CrossAxisScrollPassthrough: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        // Not in the view tree yet during makeNSView; the MainActor hop lets it resolve first.
        Task { @MainActor in configure(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Reassert in case SwiftUI rebuilt the scroll view under us.
        Task { @MainActor in configure(from: nsView) }
    }

    @MainActor
    private func configure(from view: NSView) {
        guard let scrollView = view.enclosingScrollView else { return }
        if scrollView.verticalScrollElasticity != .none {
            scrollView.verticalScrollElasticity = .none
        }
        if scrollView.hasVerticalScroller { scrollView.hasVerticalScroller = false }
    }
}
