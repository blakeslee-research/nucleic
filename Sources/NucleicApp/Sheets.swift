import SwiftUI
import AppKit
import NucleicCore

/// Create a session: pick a project, name it, give the agent a prompt
/// (UX_MACOS "New-session sheet").
struct NewSessionSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var projectID: ProjectID?
    @State private var title = ""
    @State private var prompt = ""
    @State private var creating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Session").font(.title2).bold()
            Picker("Project", selection: $projectID) {
                ForEach(store.projects) { project in
                    Text(project.name).tag(Optional(project.id))
                }
            }
            TextField("Title (becomes the branch name)", text: $title)
            Text("Prompt").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $prompt)
                .font(.body).frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Create") { Task { await create() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(projectID == nil || title.isEmpty || prompt.isEmpty || creating)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { if projectID == nil { projectID = store.projects.first?.id } }
    }

    private func create() async {
        guard let projectID, let project = store.project(projectID) else { return }
        creating = true
        defer { creating = false }
        do {
            let id = try await store.createSession(in: project, title: title, prompt: prompt)
            store.openSessionID = id
            dismiss()
        } catch {
            store.lastError = "Create session failed: \(error)"
            dismiss()
        }
    }
}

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
