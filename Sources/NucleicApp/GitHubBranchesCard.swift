import SwiftUI
import NucleicCore

/// The repository's branches, fetched only when this compact project-overview disclosure opens.
struct GitHubBranchesCard: View {
    let root: String
    let snapshot: GitHubProjectSnapshot

    @Environment(AppStore.self) private var store

    private static let visibleBranches = 30

    @State private var expanded = false
    @State private var branches: [GitHubBranch] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var errorMessage: String?
    @State private var newBranchOpen = false

    private var defaultBranch: String? { snapshot.repository?.defaultBranch }

    private var allBranchesURL: URL? {
        snapshot.repository?.htmlURL.flatMap { URL(string: $0 + "/branches") }
            ?? snapshot.repoID.htmlURL?.appendingPathComponent("branches")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                disclosureButton
                Spacer(minLength: 8)
                if expanded, loaded {
                    Button { Task { await loadBranches() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(loading)
                    .help("Refresh branches")
                }
                newBranchButton
            }
            if expanded { content }
        }
        .task(id: expanded) {
            guard expanded, !loaded, !loading else { return }
            await loadBranches()
        }
    }

    private var disclosureButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 10)
                Text("Branches")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var newBranchButton: some View {
        Button {
            newBranchOpen = true
        } label: {
            Label("New branch…", systemImage: "plus")
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .popover(isPresented: $newBranchOpen, arrowEdge: .bottom) {
            GitHubNewBranchPopover(root: root, defaultBranch: defaultBranch) {
                await loadBranches()
            }
        }
    }

    @ViewBuilder private var content: some View {
        if loading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading branches…")
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.vertical, 4)
        } else if let errorMessage {
            HStack(spacing: 8) {
                Text(errorMessage).font(.caption).foregroundStyle(.secondary)
                Button("Retry") { Task { await loadBranches() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else if branches.isEmpty {
            Text("No branches found.")
                .font(.callout).foregroundStyle(.secondary)
                .padding(.vertical, 4)
        } else {
            let shown = Array(branches.prefix(Self.visibleBranches))
            VStack(spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.element.name) { index, branch in
                    if index > 0 { Divider() }
                    GitHubBranchRow(
                        root: root, branch: branch, defaultBranch: defaultBranch,
                        onDeleted: { await loadBranches() })
                }
            }
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            if branches.count > shown.count, let allBranchesURL {
                Link("\(branches.count - shown.count) more on GitHub", destination: allBranchesURL)
                    .font(.caption2)
            }
        }
    }

    @MainActor private func loadBranches() async {
        loading = true
        errorMessage = nil
        do {
            branches = try await store.githubListBranches(root: root)
            loaded = true
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

private struct GitHubBranchRow: View {
    let root: String
    let branch: GitHubBranch
    let defaultBranch: String?
    let onDeleted: @MainActor () async -> Void

    @Environment(AppStore.self) private var store
    @State private var confirmingDelete = false
    @State private var deleting = false

    private var deletionBlocked: Bool {
        branch.name == defaultBranch || branch.protected == true
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.caption).foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(branch.name)
                        .font(.callout.monospaced())
                        .lineLimit(1).truncationMode(.middle)
                    if branch.name == defaultBranch { GitHubPill(text: "default") }
                    if branch.protected == true { GitHubPill(text: "protected") }
                }
                if let sha = branch.commit?.sha {
                    Text(String(sha.prefix(8)))
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button { confirmingDelete = true } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.secondary)
            .disabled(deletionBlocked || deleting)
            .help(deleteHelp)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .confirmationDialog(
            "Delete branch “\(branch.name)” ?",
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Branch", role: .destructive) {
                deleting = true
                Task {
                    if await store.githubDeleteBranch(root: root, name: branch.name) {
                        await onDeleted()
                    }
                    deleting = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the branch from GitHub. Open pull requests are not deleted.")
        }
    }

    private var deleteHelp: String {
        if branch.name == defaultBranch { return "The default branch cannot be deleted." }
        if branch.protected == true { return "Protected branches cannot be deleted here." }
        return "Delete this branch"
    }
}

private struct GitHubNewBranchPopover: View {
    let root: String
    let defaultBranch: String?
    let onCreated: @MainActor () async -> Void

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var creating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New branch").font(.headline)
            TextField("Branch name", text: $name)
                .textFieldStyle(.roundedBorder)
            Text("Branches from the \(defaultBranch ?? "default") branch tip.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.disabled(creating)
                Button("Create") {
                    creating = true
                    Task {
                        let created = await store.githubCreateBranch(
                            root: root,
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            fromSHA: nil)
                        if created {
                            await onCreated()
                            name = ""
                            dismiss()
                        }
                        creating = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(creating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }
}
