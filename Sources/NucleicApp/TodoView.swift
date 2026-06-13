import SwiftUI
import NucleicCore

/// Global quick-capture sheet (Cmd-T). Jot an idea — optionally tag a project —
/// and it lands in the home to-do inbox to dispatch later.
struct QuickTodoSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var projectID: ProjectID?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New idea").font(.headline)
            TextField("What's on your mind?", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(2...6)
                .padding(10)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                .focused($focused)
                .onSubmit(save)
            HStack {
                Menu {
                    Button("No project") { projectID = nil }
                    if !store.projects.isEmpty { Divider() }
                    ForEach(store.projects) { project in
                        Button(project.name) { projectID = project.id }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                        Text(selectedProjectName)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                }
                .menuStyle(.button)
                .fixedSize()
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .font(.callout)
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { focused = true }
    }

    private var selectedProjectName: String {
        guard let projectID, let project = store.project(projectID) else { return "No project" }
        return project.name
    }

    private func save() {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let pid = projectID
        Task { await store.addTodo(value, projectID: pid) }
        dismiss()
    }
}

/// The home dashboard's to-do inbox: open ideas, each dispatchable as an agent run
/// when the user chooses (pick the project from the Dispatch menu).
struct TodoSection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    var body: some View {
        let todos = store.openTodos
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("To-Do").font(.headline)
                Spacer()
                Button {
                    store.quickTodoPresented = true
                } label: {
                    Label("Add idea", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .help("Capture a new idea (⌘T)")
            }
            if todos.isEmpty {
                Text("No ideas yet — press ⌘T to jot one down.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(todos) { todo in
                        TodoRow(todo: todo)
                        if todo.id != todos.last?.id { Divider() }
                    }
                }
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
        }
    }
}

private struct TodoRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    let todo: Todo

    private var taggedProject: Project? {
        todo.projectID.flatMap { store.project($0) }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lightbulb")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(todo.text).lineLimit(2)
                if let project = taggedProject {
                    Label(project.name, systemImage: "folder")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            dispatchControl
            Button {
                Task { await store.setTodoStatus(todo.id, .done) }
            } label: {
                Image(systemName: "checkmark.circle")
            }
            .buttonStyle(.borderless)
            .help("Mark done")
            Button {
                Task { await store.deleteTodo(todo.id) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete idea")
        }
        .padding(12)
    }

    /// "Dispatch" fires an agent on the idea. If a project is tagged, one click runs
    /// it there; otherwise the user picks a project from the menu.
    @ViewBuilder
    private var dispatchControl: some View {
        if let project = taggedProject {
            Button {
                Task { await store.dispatchTodo(todo.id, in: project) }
            } label: {
                Label("Dispatch", systemImage: "paperplane.fill")
            }
            .buttonStyle(.borderedProminent)
            .help("Start an agent on this in \(project.name)")
        } else if store.projects.isEmpty {
            Button {} label: { Label("Dispatch", systemImage: "paperplane.fill") }
                .buttonStyle(.bordered)
                .disabled(true)
                .help("Add a project first")
        } else {
            Menu {
                ForEach(store.projects) { project in
                    Button(project.name) {
                        Task { await store.dispatchTodo(todo.id, in: project) }
                    }
                }
            } label: {
                Label("Dispatch", systemImage: "paperplane.fill")
            }
            .menuStyle(.button)
            .fixedSize()
            .help("Pick a project to start an agent on this idea")
        }
    }
}
