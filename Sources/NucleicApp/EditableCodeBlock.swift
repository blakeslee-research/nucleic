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
    /// Laid-out height of the draft text, measured by `editorHeightProbe`. 0 until measured.
    @State private var measuredTextHeight: CGFloat = 0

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
            TextEditor(text: $draft)
                .font(.system(size: bodySize, design: .monospaced))
                .scrollContentBackground(.hidden)
                // Only a genuinely overflowing editor scrolls. Below the cap the frame
                // grows to the text, so the block never steals the transcript's scroll
                // out from under the pointer.
                .scrollDisabled(!overflows)
                // The probe sits behind the framed editor so it measures at exactly the
                // editor's width; the outer padding goes outside both.
                .frame(height: editorHeight)
                .background(alignment: .topLeading) { editorHeightProbe }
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
            }
            // Same rule on the read-only side: a block whose code fits doesn't rubber-band
            // or claim the wheel, it just lets the transcript scroll.
            .scrollBounceBehavior(.basedOnSize)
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

    /// Rendering insets of the text view behind `TextEditor`. The probe mirrors them so it
    /// wraps at the same width and its measured height is the height the editor will need.
    private static let editorTextInset = CGSize(width: 5, height: 4)
    /// Past this the editor stops growing and starts scrolling, so one long snippet can't
    /// push the rest of the transcript off-screen.
    private static let maximumEditorLines = 24

    private var maximumEditorHeight: CGFloat {
        CGFloat(Self.maximumEditorLines) * bodySize * 1.4 + Self.editorTextInset.height * 2
    }

    /// The height the text actually wants, insets included.
    private var naturalEditorHeight: CGFloat {
        measuredTextHeight + Self.editorTextInset.height * 2
    }

    /// True only when the text genuinely runs past the bottom — the one case where the
    /// editor should own the scroll wheel.
    private var overflows: Bool {
        measuredTextHeight > 0 && naturalEditorHeight > maximumEditorHeight
    }

    /// Sized to the text so short snippets don't open a tall empty editor and long ones
    /// don't push the rest of the transcript off-screen — past that, the editor scrolls.
    private var editorHeight: CGFloat {
        guard measuredTextHeight > 0 else {
            // First frame, before the probe reports: estimate from the line count so the
            // editor opens at roughly its final height rather than snapping.
            let lines = draft.components(separatedBy: "\n").count
            let estimate = CGFloat(max(lines, 1)) * bodySize * 1.4 + Self.editorTextInset.height * 2
            return min(estimate, maximumEditorHeight)
        }
        return min(naturalEditorHeight, maximumEditorHeight)
    }

    /// A hidden copy of the text, laid out at the editor's width, whose height tells us
    /// whether the editor needs to scroll. `fixedSize` keeps it reporting its full ideal
    /// height instead of adopting the frame we're deriving from it.
    private var editorHeightProbe: some View {
        Text(draft.isEmpty ? " " : draft)
            .font(.system(size: bodySize, design: .monospaced))
            .padding(.horizontal, Self.editorTextInset.width)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredTextHeight = $0 }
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
