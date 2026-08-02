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

    init(code: String, bodySize: CGFloat = 15) {
        self.code = code
        self.bodySize = bodySize
        _saved = State(initialValue: code)
        _draft = State(initialValue: code)
    }

    /// What the user currently sees, and what lands on the pasteboard.
    private var current: String { editing ? draft : saved }
    private var modified: Bool { current != code }
    /// Undo appears the moment editing starts and stays for as long as the block is
    /// off its original text — saved or not.
    private var showsUndo: Bool { editing || modified }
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
                .padding(4)
                .frame(minHeight: editorHeight)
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

    /// Sized to the text so short snippets don't open a tall empty editor and long ones
    /// don't push the rest of the transcript off-screen — past that, the editor scrolls.
    private var editorHeight: CGFloat {
        let lines = draft.components(separatedBy: "\n").count
        return CGFloat(min(max(lines, 1), 24)) * bodySize * 1.4 + 16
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
