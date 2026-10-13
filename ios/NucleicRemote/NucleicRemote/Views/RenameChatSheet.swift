import SwiftUI

/// Rename-chat prompt. A SwiftUI `.alert` text field can't select its contents, so this is a
/// sheet instead: it opens focused with the whole current title selected, so typing replaces it.
struct RenameChatSheet: View {
    let onRename: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool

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
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename", action: commit)
                }
            }
        }
        .presentationDetents([.height(220)])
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
