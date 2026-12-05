import SwiftUI

/// Rename-chat prompt. A SwiftUI `.alert` text field can't select its contents, so this is a
/// sheet instead: it opens focused with the whole current title selected, so typing replaces it.
struct RenameChatSheet: View {
    let onRename: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool
    @State private var detent: PresentationDetent = .height(220)
    @Environment(\.reservedLayout) private var layout
    /// Below this window height the compact sheet can't hold the field above the keyboard.
    private static let shortWindow: CGFloat = 560

    init(initialTitle: String, onRename: @escaping (String) -> Void) {
        self.onRename = onRename
        _draft = State(initialValue: initialTitle)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $draft, selection: $selection)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(commit)
            }
            .navigationTitle("Rename chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label("Cancel", systemImage: "xmark") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: commit) { Label("Rename", systemImage: "checkmark") }
                }
            }
        }
        // A short sheet on a tall window; the full height when the window is too short for the
        // field AND the keyboard (a closed Duo in landscape is Compact × Compact and ~460 pt tall).
        // Re-applied whenever the window's height changes, because a sheet opened on one pose can
        // keep its old size after a fold.
        .presentationDetents([.height(220), .large], selection: $detent)
        .onChange(of: layout.size.height, initial: true) { _, height in
            detent = height > 0 && height < Self.shortWindow ? .large : .height(220)
        }
        .task {
            focused = true
            selection = TextSelection(range: draft.startIndex..<draft.endIndex)
        }
    }

    private func commit() {
        onRename(draft)
        dismiss()
    }
}
