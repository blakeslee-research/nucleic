import SwiftUI
import NucleicCore

/// A lazy, compact release list with a composer for the release fields GitHub accepts directly.
struct GitHubReleasesCard: View {
    let root: String
    let snapshot: GitHubProjectSnapshot

    @Environment(AppStore.self) private var store

    private static let visibleReleases = 10

    @State private var expanded = false
    @State private var releases: [GitHubRelease] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var errorMessage: String?
    @State private var newReleaseOpen = false

    private var defaultBranch: String { snapshot.repository?.defaultBranch ?? "" }

    private var allReleasesURL: URL? {
        snapshot.repository?.htmlURL.flatMap { URL(string: $0 + "/releases") }
            ?? snapshot.repoID.htmlURL?.appendingPathComponent("releases")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                disclosureButton
                Spacer(minLength: 8)
                if expanded, loaded {
                    Button { Task { await loadReleases() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(loading)
                    .help("Refresh releases")
                }
                Button { newReleaseOpen = true } label: {
                    Label("New release…", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            if expanded { content }
        }
        .sheet(isPresented: $newReleaseOpen) {
            GitHubNewReleaseSheet(root: root, defaultBranch: defaultBranch) {
                await loadReleases()
            }
        }
        .task(id: expanded) {
            guard expanded, !loaded, !loading else { return }
            await loadReleases()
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
                Text("Releases")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var content: some View {
        if loading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading releases…")
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.vertical, 4)
        } else if let errorMessage {
            HStack(spacing: 8) {
                Text(errorMessage).font(.caption).foregroundStyle(.secondary)
                Button("Retry") { Task { await loadReleases() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else if releases.isEmpty {
            Text("No releases yet.")
                .font(.callout).foregroundStyle(.secondary)
                .padding(.vertical, 4)
        } else {
            let shown = Array(releases.prefix(Self.visibleReleases))
            VStack(spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, release in
                    if index > 0 { Divider() }
                    GitHubReleaseRow(release: release)
                }
            }
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            if releases.count > shown.count, let allReleasesURL {
                Link("\(releases.count - shown.count) more on GitHub", destination: allReleasesURL)
                    .font(.caption2)
            }
        }
    }

    @MainActor private func loadReleases() async {
        loading = true
        errorMessage = nil
        do {
            releases = try await store.githubListReleases(root: root)
            loaded = true
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

private struct GitHubReleaseRow: View {
    let release: GitHubRelease

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(release.tagName)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.6), in: .capsule)
                        .foregroundStyle(.secondary)
                    Text(release.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                        ?? release.tagName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1).truncationMode(.middle)
                    if release.draft { GitHubPill(text: "draft") }
                    if release.prerelease { GitHubPill(text: "prerelease") }
                }
                HStack(spacing: 6) {
                    if let date = release.publishedAt ?? release.createdAt {
                        Text(release.publishedAt == nil ? "created \(githubRelativeTime(date))"
                            : "published \(githubRelativeTime(date))")
                    }
                    if let author = release.authorLogin {
                        if release.publishedAt != nil || release.createdAt != nil { Text("·") }
                        Text(author)
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let url = release.htmlURL.flatMap(URL.init(string:)) {
                Link(destination: url) { Image(systemName: "arrow.up.forward.app") }
                    .font(.caption).foregroundStyle(.secondary)
                    .help("Open release on GitHub")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct GitHubNewReleaseSheet: View {
    let root: String
    let defaultBranch: String
    let onCreated: @MainActor () async -> Void

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var tags: [GitHubTag] = []
    @State private var loadingTags = false
    @State private var tagName = ""
    @State private var targetCommitish = ""
    @State private var title = ""
    @State private var notes = ""
    @State private var draft = false
    @State private var prerelease = false
    @State private var generateReleaseNotes = false
    @State private var creating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New release").font(.title2).bold()

            HStack(spacing: 8) {
                TextField("Tag name", text: $tagName)
                    .textFieldStyle(.roundedBorder)
                Menu {
                    if loadingTags {
                        Text("Loading tags…")
                    } else if tags.isEmpty {
                        Text("No existing tags")
                    } else {
                        ForEach(tags, id: \.name) { tag in
                            Button(tag.name) { tagName = tag.name }
                        }
                    }
                } label: {
                    Label("Suggestions", systemImage: "tag")
                }
                .menuStyle(.borderedButton)
            }

            TextField("Target (default branch)", text: $targetCommitish)
                .textFieldStyle(.roundedBorder)
            TextField("Release title (optional)", text: $title)
                .textFieldStyle(.roundedBorder)
            VStack(alignment: .leading, spacing: 5) {
                Text("Release notes").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $notes)
                    .font(.callout)
                    .frame(minHeight: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
            }
            Toggle("Draft release", isOn: $draft)
            Toggle("This is a pre-release", isOn: $prerelease)
            Toggle("Generate release notes", isOn: $generateReleaseNotes)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.disabled(creating)
                Button("Create release") { create() }
                    .buttonStyle(.borderedProminent)
                    .disabled(creating || tagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460, alignment: .leading)
        .task {
            targetCommitish = defaultBranch
            guard tags.isEmpty else { return }
            loadingTags = true
            tags = (try? await store.githubListTags(root: root)) ?? []
            loadingTags = false
        }
    }

    private func create() {
        creating = true
        Task {
            let created = await store.githubCreateRelease(
                root: root,
                tagName: tagName.trimmingCharacters(in: .whitespacesAndNewlines),
                targetCommitish: targetCommitish.trimmingCharacters(in: .whitespacesAndNewlines)
                    .nonEmpty,
                name: title.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty,
                body: notes.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty,
                draft: draft,
                prerelease: prerelease,
                generateReleaseNotes: generateReleaseNotes)
            if created {
                await onCreated()
                tagName = ""
                targetCommitish = ""
                title = ""
                notes = ""
                draft = false
                prerelease = false
                generateReleaseNotes = false
                dismiss()
            }
            creating = false
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
