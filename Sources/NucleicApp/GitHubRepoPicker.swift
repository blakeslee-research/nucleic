import SwiftUI
import AppKit
import NucleicCore

/// A sheet for picking one of the signed-in user's GitHub repositories — the "Browse GitHub…"
/// affordance next to the clone-flow URL field. Selecting a row hands the repository back to the
/// caller (which fills the clone URL) and dismisses; it never drives the clone itself.
struct GitHubRepoPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let onSelect: (GitHubRepository) -> Void

    private enum LoadState: Equatable {
        case loading
        case notSignedIn
        case loaded([GitHubRepository])
        case failed
    }

    @State private var state: LoadState = .loading
    @State private var query = ""

    private var filtered: [GitHubRepository] {
        guard case .loaded(let repos) = state else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return repos }
        return repos.filter { $0.fullName.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Browse GitHub").font(.title2).bold()

            switch state {
            case .loading:
                loadingBody
            case .notSignedIn:
                notSignedInBody
            case .failed:
                failedBody
            case .loaded:
                loadedBody
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 480, height: 420)
        .task { await load() }
    }

    @ViewBuilder private var loadingBody: some View {
        VStack {
            Spacer()
            ProgressView("Loading repositories…")
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var notSignedInBody: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.largeTitle).foregroundStyle(.secondary)
            Text("Not signed in to GitHub").font(.headline)
            Text("Connect a GitHub account under Settings → Git to browse your repositories.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button("Open Settings…") { openGitSettings() }
                .buttonStyle(.borderedProminent)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var failedBody: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.secondary)
            Text(store.lastError ?? "Couldn't load repositories.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button("Retry") { Task { await load() } }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var loadedBody: some View {
        TextField("Filter repositories", text: $query)
            .textFieldStyle(.roundedBorder)

        if filtered.isEmpty {
            VStack {
                Spacer()
                Text(query.isEmpty ? "No repositories found." : "No matches.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(filtered, id: \.fullName) { repo in
                Button {
                    onSelect(repo)
                    dismiss()
                } label: {
                    repoRow(repo)
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
    }

    private func repoRow(_ repo: GitHubRepository) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(repo.fullName).font(.body)
                if repo.isPrivate == true {
                    Label("Private", systemImage: "lock.fill")
                        .labelStyle(.iconOnly)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let updatedAt = repo.updatedAt {
                    Text(GitHubRepoPickerSheet.relativeTime(updatedAt))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let description = repo.description, !description.isEmpty {
                Text(description)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func load() async {
        state = .loading
        guard let repos = await store.githubListRepositories() else {
            state = store.lastError == nil ? .notSignedIn : .failed
            return
        }
        state = .loaded(repos)
    }

    /// Points macOS at the app's Settings scene. There's no tab-targeted opener exposed from
    /// `SettingsView` (its pane selection is a private enum), so this lands on whichever pane the
    /// user last had open — good enough to get them to the sign-in affordance one click away.
    private func openGitSettings() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }

    @MainActor private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    @MainActor private static func relativeTime(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}
