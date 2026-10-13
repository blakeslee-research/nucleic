import SwiftUI

/// Rename-chat prompt. A SwiftUI `.alert` text field can't select its contents, so this is a
/// small sheet instead: it opens focused with the whole current title selected, so typing
/// replaces it.
struct RenameChatSheet: View {
    let initialTitle: String
    let onRename: (String) -> Void
    let onCancel: () -> Void

    @State private var draft: String
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool

    init(initialTitle: String, onRename: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.initialTitle = initialTitle
        self.onRename = onRename
        self.onCancel = onCancel
        _draft = State(initialValue: initialTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename chat").font(.headline)
            TextField("Name", text: $draft, selection: $selection)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(commit)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Rename", action: commit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
        .task {
            focused = true
            selection = TextSelection(range: draft.startIndex..<draft.endIndex)
        }
    }

    private func commit() { onRename(draft) }
}
