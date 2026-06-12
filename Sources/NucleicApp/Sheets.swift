import SwiftUI
import AppKit
import NucleicCore

/// Register a git repository as a project.
struct AddProjectSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var path = ""
    @State private var defaultBranch = "main"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Project").font(.title2).bold()
            HStack {
                TextField("Repository path", text: $path)
                Button("Choose…") { chooseFolder() }
            }
            TextField("Name", text: $name)
            TextField("Default branch", text: $defaultBranch)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add") { Task { await add() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.isEmpty || path.isEmpty || defaultBranch.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
            if name.isEmpty { name = url.lastPathComponent }
        }
    }

    private func add() async {
        _ = await store.addProject(name: name, rootPath: path, defaultBranch: GitRef(defaultBranch))
        dismiss()
    }
}
