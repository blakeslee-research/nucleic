import SwiftUI
import NucleicCore

/// Global quick-capture sheet (Cmd-T). Jot an idea — optionally tag a project —
/// and it lands in the home to-do inbox to dispatch later.
struct QuickTodoSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var projectID: ProjectID?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New idea").font(.headline)
            IdeaEditor(text: $text, onSubmit: save)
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
                .menuIndicator(.hidden)  // we draw our own chevron in the label
                .fixedSize()
                Spacer()
                Text("⌘↵ add").font(.caption2).foregroundStyle(.tertiary)
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .tint(nil)  // drop the inherited app accent; dimmed teal is hard to read in dark mode
                Button("Add") { save() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .font(.callout)
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            projectID = store.quickTodoProjectID  // pre-select when opened from a project page
        }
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

/// Edit a captured idea's text and project (from the home or project page). The
/// text is what gets dispatched as the prompt, so it edits the original — the
/// summary regenerates from the new text.
struct EditTodoSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let todoID: TodoID
    @State private var text = ""
    @State private var projectID: ProjectID?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit idea").font(.headline)
            IdeaEditor(text: $text, onSubmit: save)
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
                .menuIndicator(.hidden)  // we draw our own chevron in the label
                .fixedSize()
                Spacer()
                Text("⌘↵ to save").font(.caption2).foregroundStyle(.tertiary)
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .tint(nil)  // drop the inherited app accent; dimmed teal is hard to read in dark mode
                Button("Save") { save() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .font(.callout)
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            if let todo = store.todo(todoID) { text = todo.text; projectID = todo.projectID }
        }
    }

    private var selectedProjectName: String {
        guard let projectID, let project = store.project(projectID) else { return "No project" }
        return project.name
    }

    private func save() {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let id = todoID
        let pid = projectID
        Task { await store.updateTodo(id, text: value, projectID: pid) }
        dismiss()
    }
}

/// A roomy multi-line composer for fleshing out an idea, so a thought can grow into a
/// few paragraphs instead of a cramped one-liner. The whole thing is the dispatched
/// prompt, so there's room to explore before sending it off.
///
/// Backed by the NSTextView `ChatInputField` (not SwiftUI's `TextEditor`): a native
/// `TextEditor` is an unconstrained `NSScrollView` whose fitting width tracks its
/// longest line, which leaks past the sheet's fixed `.frame(width:)` and stretches the
/// whole panel disproportionately wide as you type. `ChatInputField` pins the text
/// container to the view width (`widthTracksTextView`, no horizontal scroller), so long
/// lines wrap instead of widening the sheet — the same reason the chat bar uses it.
private struct IdeaEditor: View {
    @Binding var text: String
    var placeholder = "What's on your mind? Jot the gist, then flesh it out…"
    /// ⌘↵ from within the field, wired to the sheet's Add/Save action.
    var onSubmit: () -> Void
    /// Grows with the text (`ChatInputField` reports the fitted height), clamped to a
    /// roomy band so an empty box still opens tall and a long idea scrolls rather than
    /// pushing the sheet off-screen.
    @State private var height = ChatInputField.restingHeight

    var body: some View {
        ChatInputField(
            text: $text,
            placeholder: placeholder,
            // ⌘↵ sends (matching the "⌘↵ add" hint); plain Return inserts newlines so a
            // multi-paragraph idea composes naturally.
            submitMode: .modifierSends,
            isEnabled: true,
            height: $height,
            onSend: { _ in onSubmit() },
            autoFocus: true)
            .frame(height: min(max(height, 160), 360))
            .padding(6)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
    }
}

/// The home dashboard's to-do inbox: open ideas grouped by project, each group
/// with a one-line summary, and each idea dispatchable as an agent run when the
/// user chooses (pick the project from the Dispatch menu).
///
/// The whole inbox lives in one card — the same surface + hairline chrome as the
/// dashboard's other panels — with a titled header bar (count, filter, triage, add) over
/// hairline-separated project groups. It used to be a bare section whose every project
/// carried its own bordered card, which read as a pile of loose boxes rather than one list.
///
/// It's a *peek*, not the whole inbox: only the first `peekLimit` ideas render until the
/// footer is clicked, and each row is a single line (see `TodoRow`'s `compact`). An inbox
/// of a hundred-odd captured ideas otherwise ran for screens and buried the dashboard.
struct TodoSection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    /// Filters the to-do inbox against the separate to-do index (text + summary), independent
    /// of the sidebar omnisearch.
    @State private var searchText = ""
    /// Whether the full inbox is showing. Collapsed to `peekLimit` rows by default so the
    /// home page stays a dashboard; the footer button toggles it.
    @State private var expanded = false
    /// Ideas shown while collapsed, counted across all project groups.
    private let peekLimit = 6

    var body: some View {
        let allGroups = store.todoGroups
        let query = SearchQuery(searchText)
        // Filter each group's ideas to the search, dropping groups left with nothing.
        let matching: [TodoGroup] = query.isEmpty ? allGroups : allGroups.compactMap { group in
            let matched = group.todos.filter { store.todoMatches($0, query) }
            guard !matched.isEmpty else { return nil }
            var copy = group
            copy.todos = matched
            return copy
        }
        // The count in the header tracks what the filter matched, so it agrees with the
        // rows below it rather than reporting the unfiltered inbox.
        let total = matching.reduce(0) { $0 + $1.todos.count }
        let groups = expanded ? matching : Self.peek(matching, limit: peekLimit)
        VStack(alignment: .leading, spacing: 0) {
            header(total: total, hasIdeas: !allGroups.isEmpty)
            Divider()
            if allGroups.isEmpty {
                placeholder("No ideas yet — press ⌘T to jot one down.")
            } else if groups.isEmpty {
                placeholder("No to-dos match “\(searchText)”.")
            } else {
                // Lazy so the home page doesn't build every group's rows (each carrying
                // NSMenu-backed controls) up front — the render cost no longer scales with
                // the total to-do count.
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        if index > 0 { Divider() }
                        // Peeked groups are truncated, so the header count comes from the
                        // untruncated group rather than from the rows on screen.
                        TodoGroupView(group: group, totalCount: matching[index].todos.count)
                    }
                }
                if total > peekLimit { footer(total: total) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    /// The first `limit` ideas in group order — each group keeps its own ordering, and the
    /// groups past the cut drop out entirely.
    private static func peek(_ groups: [TodoGroup], limit: Int) -> [TodoGroup] {
        var remaining = limit
        var kept: [TodoGroup] = []
        for group in groups {
            guard remaining > 0 else { break }
            var copy = group
            copy.todos = Array(group.todos.prefix(remaining))
            remaining -= copy.todos.count
            kept.append(copy)
        }
        return kept
    }

    /// Expands the peek to the whole inbox and back.
    private func footer(total: Int) -> some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(expanded ? "Show fewer" : "Show all \(total)")
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The card's title bar: the section name with a total count, and — once there's
    /// anything to act on — the filter box, the triage toggle, and Add idea.
    private func header(total: Int, hasIdeas: Bool) -> some View {
        HStack(spacing: 10) {
            Text("To-Do").font(.headline)
            if total > 0 {
                Text("\(total)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary.opacity(0.6), in: .capsule)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            // The filter rides in the header rather than as a full-width bar below it, so
            // the card opens straight onto the ideas themselves.
            if hasIdeas {
                SearchField(text: $searchText, placeholder: "Search to-dos")
                    .frame(maxWidth: 220)
                TriageButton()
            }
            Button {
                store.presentQuickTodo()
            } label: {
                Label("Add idea", systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .help("Capture a new idea (⌘T)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 14)
    }
}

/// The to-do inbox scoped to a single project, for the project overview page:
/// just that project's open ideas (with the group summary), and an add button
/// that pre-tags the project.
struct ProjectTodoSection: View {
    @Environment(AppStore.self) private var store
    let projectID: ProjectID
    /// Filters this project's ideas against the to-do index (text + summary).
    @State private var searchText = ""

    private var group: TodoGroup? {
        store.todoGroups.first { $0.projectID == projectID }
    }

    var body: some View {
        let allTodos = group?.todos ?? []
        let query = SearchQuery(searchText)
        let todos = query.isEmpty ? allTodos : allTodos.filter { store.todoMatches($0, query) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("To-Do").font(.headline)
                if !allTodos.isEmpty {
                    Text("\(allTodos.count)")
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.quaternary.opacity(0.6), in: .capsule)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !allTodos.isEmpty { TriageButton() }
                Button {
                    store.presentQuickTodo(projectID: projectID)
                } label: {
                    Label("Add idea", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .help("Capture an idea for this project (⌘T)")
            }
            if !allTodos.isEmpty {
                SearchField(text: $searchText, placeholder: "Search to-dos")
            }
            if allTodos.isEmpty {
                Text("No ideas for this project yet — press ⌘T to jot one down.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if todos.isEmpty {
                Text("No to-dos match “\(searchText)”.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                if query.isEmpty, let summary = group?.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LazyVStack(spacing: 0) {
                    ForEach(todos) { todo in
                        TodoRow(todo: todo)
                        if todo.id != todos.last?.id { Divider() }
                    }
                }
                // Slide rows into place when the order changes (triage toggle or a
                // background re-rank), so it's visible they actually reorganized.
                .animation(.spring(response: 0.38, dampingFraction: 0.82), value: todos.map(\.id))
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
        }
    }
}

private struct TodoGroupView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    let group: TodoGroup
    /// Ideas in the *whole* group, which is more than `group.todos` holds when the home
    /// peek truncated it — so the header pill still reports the real total.
    let totalCount: Int
    @State private var dropTargeted = false

    /// The elided group summary in full, on hover — bounded, since a summary that came back
    /// malformed can run to thousands of characters and would open as a wall of a tooltip.
    private var summaryTooltip: String {
        group.summary.count <= 400 ? group.summary : group.summary.prefix(400) + "…"
    }

    var body: some View {
        // A group is a titled band inside the inbox card (`TodoSection`), not a card of its
        // own: a project header over its rows, with the parent drawing the hairlines between
        // groups. The drop target is cued by tinting the band rather than by a border, since
        // there is no longer one to thicken.
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: group.projectID == nil ? "tray" : "folder")
                    .font(.caption).foregroundStyle(.secondary)
                Text(group.projectName).font(.subheadline.weight(.semibold))
                Text("\(totalCount)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary.opacity(0.6), in: .capsule)
                    .foregroundStyle(.secondary)
                // One line, ellipsized: the group blurb is a nicety, and a long (or
                // malformed) summary must not be allowed to push the rows off the page.
                if !group.summary.isEmpty {
                    Text(group.summary)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(summaryTooltip)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 5)
            LazyVStack(spacing: 0) {
                ForEach(group.todos) { todo in
                    TodoRow(todo: todo, compact: true)
                    // Inset from the leading edge so the separators read as row dividers
                    // within the group rather than as breaks between groups.
                    if todo.id != group.todos.last?.id { Divider().padding(.leading, 12) }
                }
            }
            // Slide rows into place when the order changes (triage toggle or a
            // background re-rank), so it's visible they actually reorganized.
            .animation(.spring(response: 0.38, dampingFraction: 0.82), value: group.todos.map(\.id))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(dropTargeted ? palette.accent.opacity(0.12) : .clear)
        // Drop a dragged todo here to reassign it to this group's project.
        .dropDestination(for: String.self) { ids, _ in
            guard !ids.isEmpty else { return false }
            let target = group.projectID
            for raw in ids {
                Task { await store.moveTodo(TodoID(rawValue: raw), toProject: target) }
            }
            return true
        } isTargeted: { dropTargeted = $0 }
    }
}

private struct TodoRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    let todo: Todo
    /// One-line rendering for the home dashboard's inbox peek: the idea's title only (no
    /// second line of raw prompt text) and no inline model chevron — that moves into the
    /// overflow menu. The project page keeps the roomier two-line form.
    var compact = false

    private var taggedProject: Project? {
        todo.projectID.flatMap { store.project($0) }
    }

    /// A model/heuristic summary distinct from the raw text (nil/"" → none).
    private var summary: String? {
        guard let summary = todo.summary, !summary.isEmpty else { return nil }
        return summary
    }

    var body: some View {
        HStack(spacing: 10) {
            // Leading content is the drag handle — drop a todo onto another project
            // group (home screen) to reassign it. The trailing buttons stay tappable.
            HStack(spacing: 10) {
                // The triage badge replaces the lightbulb once the inbox is triaged, so
                // the impact level reads at a glance down the left edge. When triaged the
                // badge sits in a fixed-width column (see TriageLabelCell) so every row's
                // title and subtext line up like a table, regardless of label length.
                if store.triageSortEnabled, let item = store.triageItem(for: todo.id) {
                    TriageLabelCell(item: item)
                } else {
                    Image(systemName: "lightbulb")
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if let summary {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(palette.accent)
                                .help("Summarized — the full text below is used as the prompt")
                            Text(summary).lineLimit(compact ? 1 : 2)
                        }
                        // The original prompt text: smaller and dimmer, but still shown
                        // since it's what gets dispatched as the agent's prompt. Dropped
                        // from the compact row — the summary already says what this is,
                        // and the raw text is a paragraph often enough to triple its height.
                        if !compact {
                            Text(todo.text)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    } else {
                        Text(todo.text).lineLimit(compact ? 1 : 2)
                    }
                }
            }
            .contentShape(Rectangle())
            .draggable(todo.id.rawValue)
            Spacer()
            dispatchControl
            overflowMenu
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 6 : 12)
    }

    /// Secondary actions folded into a single "…" menu so the row stays uncluttered
    /// with only Dispatch prominent: edit, move to another project, mark done, delete.
    private var overflowMenu: some View {
        Menu {
            // The compact row drops the inline model chevron, so the pick-a-model dispatch
            // lands here instead of disappearing.
            if compact, let project = taggedProject {
                Menu {
                    modelItems { model in
                        Task { await store.dispatchTodo(todo.id, in: project, model: model, follow: false) }
                    }
                } label: {
                    Label("Dispatch with…", systemImage: "paperplane")
                }
                Divider()
            }
            Button {
                store.editingTodoID = todo.id
            } label: {
                Label("Edit…", systemImage: "pencil")
            }
            Menu {
                Button {
                    Task { await store.moveTodo(todo.id, toProject: nil) }
                } label: {
                    Label("Unassigned", systemImage: todo.projectID == nil ? "checkmark" : "tray")
                }
                if !store.projects.isEmpty { Divider() }
                ForEach(store.projects) { project in
                    Button {
                        Task { await store.moveTodo(todo.id, toProject: project.id) }
                    } label: {
                        Label(project.name, systemImage: todo.projectID == project.id ? "checkmark" : "folder")
                    }
                }
            } label: {
                Label("Move to", systemImage: "folder")
            }
            Button {
                Task { await store.setTodoStatus(todo.id, .done) }
            } label: {
                Label("Mark done", systemImage: "checkmark.circle")
            }
            Divider()
            Button(role: .destructive) {
                Task { await store.deleteTodo(todo.id) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
    }

    /// "Dispatch" fires an agent on the idea. If a project is tagged, one click runs
    /// it there; otherwise the user picks a project from the menu. A trailing chevron
    /// lets the user override the model for just this dispatch (see `modelItems`) —
    /// except on the compact row, where it lives in the overflow menu instead so the
    /// list isn't three controls wide on every line.
    @ViewBuilder
    private var dispatchControl: some View {
        if let project = taggedProject {
            // Split control: the button fires the agent in the tagged project with the
            // default model and stays put; the chevron picks a specific model instead.
            HStack(spacing: 4) {
                Button {
                    Task { await store.dispatchTodo(todo.id, in: project, follow: false) }
                } label: {
                    Label("Dispatch", systemImage: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                // Pin to gray: .borderedProminent otherwise inherits the teal accent. It read
                // gray for a while because the old .menuStyle(.button) override suppressed the
                // prominent tint; that override went away when this stopped being a menu, so the
                // teal crept back. Tinting gray restores the intended look.
                .tint(.gray)
                .controlSize(compact ? .small : .regular)
                .help("Start an agent on this in \(project.name)")
                if !compact {
                    Menu {
                        modelItems { model in
                            Task { await store.dispatchTodo(todo.id, in: project, model: model, follow: false) }
                        }
                    } label: {
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .help("Dispatch to \(project.name) with a specific model")
                }
            }
            .fixedSize()
        } else if store.projects.isEmpty {
            Button {} label: { Label("Dispatch", systemImage: "paperplane.fill") }
                .buttonStyle(.bordered)
                .controlSize(compact ? .small : .regular)
                .disabled(true)
                .help("Add a project first")
        } else {
            Menu {
                // Pick a project, then a model for that dispatch. Each project's submenu
                // leads with the app default so the common path stays a quick two clicks.
                ForEach(store.projects) { project in
                    Menu(project.name) {
                        modelItems { model in
                            Task { await store.dispatchTodo(todo.id, in: project, model: model) }
                        }
                    }
                }
            } label: {
                // Custom chevron with the built-in indicator hidden, so the disclosure sits
                // inside the button's trailing inset with breathing room instead of jammed
                // against the right edge the way the system indicator renders.
                HStack(spacing: 6) {
                    Label("Dispatch", systemImage: "paperplane.fill")
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .controlSize(compact ? .small : .regular)
            .fixedSize()
            .help("Pick a project and model to start an agent on this idea")
        }
    }

    /// The app-wide default model, resolved the same way `startChat` does when no override
    /// is passed — shown marked in the model menu so the default is discoverable.
    private var defaultModel: String { store.defaultModel ?? ModelCatalog.fallbackModel }

    /// Menu items for choosing which model to dispatch with. The first entry uses the
    /// project/app default (`nil`); the rest are the catalog SKUs grouped by provider.
    /// `dispatch` runs immediately with the picked model, so the chevron reads as
    /// "dispatch with…" rather than a sticky setting.
    @ViewBuilder
    private func modelItems(dispatch: @escaping (String?) -> Void) -> some View {
        Button {
            dispatch(nil)
        } label: {
            Label("Default (\(ModelCatalog.displayName(defaultModel)))", systemImage: "house")
        }
        Divider()
        ForEach(Array(ModelCatalog.modelGroups.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            ForEach(group, id: \.self) { sku in
                Button {
                    dispatch(sku)
                } label: {
                    modelChoiceLabel(sku)
                }
            }
        }
    }

    /// A model menu row: display name plus its context badge (e.g. "1M"), with a house
    /// glyph marking the current app default.
    @ViewBuilder
    private func modelChoiceLabel(_ sku: String) -> some View {
        let title = Text(ModelCatalog.displayName(sku))
            + (ModelCatalog.contextBadge(for: sku).map { Text(" \($0)").foregroundColor(.secondary) } ?? Text(""))
        if sku == defaultModel {
            Label { title } icon: { Image(systemName: "house") }
        } else {
            title
        }
    }
}

/// Toggles the inbox between FIFO and the AI impact ranking. Reads as a state, not an
/// action, so the label names the *current* state: "Triage" (off) vs "Triaged"
/// (on, accent-tinted with a check). A spinner rides alongside while a background pass
/// refreshes the stored verdicts.
private struct TriageButton: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    var body: some View {
        Button {
            store.toggleTriageSort()
        } label: {
            // Baseline-align (like Label does) so the icon sits level with the text
            // instead of riding low on the row's vertical center.
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if store.triaging {
                    ProgressView().controlSize(.small)
                        // The spinner has no text baseline; pin its center to the baseline
                        // so it stays visually centered next to the label.
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
                }
                // Only the icon animates the state flip — it morphs (replace) while the
                // text and tint switch instantly. Scoping the animation to the Image
                // keeps the text from crossfading.
                Image(systemName: store.triageSortEnabled ? "checkmark.circle.fill" : "wand.and.stars")
                    .contentTransition(.symbolEffect(.replace))
                    .animation(.smooth(duration: 0.09), value: store.triageSortEnabled)
                Text(store.triageSortEnabled ? "Triaged" : "Triage")
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .tint(store.triageSortEnabled ? palette.accent : nil)
        .help(store.triageSortEnabled
              ? "Ideas are in impact order — click to go back to oldest-first"
              : "Sort ideas by impact (AI-ranked as you add them)")
    }
}

/// The triage badge sized into a fixed-width column so every triaged row's title and
/// subtext start at the same x — the inbox reads like a table. The column width tracks
/// the widest level label automatically (hidden sizer badges, one per level), so it
/// stays correct if the labels change. The visible badge is leading-aligned and snug,
/// keeping the colored dots aligned down the left edge.
private struct TriageLabelCell: View {
    let item: TriageItem

    var body: some View {
        ZStack(alignment: .leading) {
            ForEach(TriageLevel.allCases, id: \.self) { level in
                TriageBadge(item: TriageItem(id: item.id, level: level, rank: item.rank))
                    .hidden()
            }
            TriageBadge(item: item)
        }
    }
}

/// A small colored badge showing an idea's triage level. The dot carries the hue (so
/// any level reads clearly, even on light backgrounds); the reason shows on hover.
private struct TriageBadge: View {
    let item: TriageItem
    // Encouraging vs classic severity wording (Settings → Appearance). The hidden
    // sizers in TriageLabelCell read the same key, so the column width tracks whichever
    // labels are active.
    @AppStorage(TriageLabelStyle.encouragingKey) private var encouraging = true

    private var label: String { item.level.label(encouraging: encouraging) }
    private var tint: Color { item.level.tint(encouraging: encouraging) }

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(tint.opacity(0.14), in: .capsule)
        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 0.5))
        .fixedSize()
        .help(item.reason.map { "\(label): \($0)" } ?? "Impact: \(label)")
    }
}

extension TriageLevel {
    /// The badge hue per level, matched to the labeling mode:
    ///
    /// - Classic (`encouraging == false`): a red → orange → yellow → gray urgency
    ///   scale, matching the Critical/High/Medium/Low severity words.
    /// - Encouraging (`encouraging == true`): a reward scale across four distinct hue
    ///   families — slate → green → blue → magenta — with saturation climbing toward
    ///   the top, so the tiers stay easy to tell apart (even at the 7pt dot) and the
    ///   top tier (Max Impact) pops as a prize rather than an emergency.
    func tint(encouraging: Bool) -> Color {
        if !encouraging {
            switch self {
            case .critical: return .red
            case .high: return .orange
            case .medium: return .yellow
            case .low: return .gray
            }
        }
        switch self {
        case .critical: return Color(red: 0.95, green: 0.33, blue: 0.78)  // vivid magenta — the standout
        case .high: return Color(red: 0.26, green: 0.54, blue: 1.00)       // bright blue
        case .medium: return Color(red: 0.18, green: 0.78, blue: 0.45)     // green
        case .low: return Color(red: 0.56, green: 0.60, blue: 0.67)        // calm slate
        }
    }
}
