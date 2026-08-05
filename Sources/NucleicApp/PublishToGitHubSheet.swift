import SwiftUI
import NucleicCore

/// Publish an existing local project to a brand-new GitHub repository: name it, choose
/// visibility, and push. Drives `AppStore.githubPublishProject`, which refuses when the project
/// already has a GitHub origin — this sheet is only offered when the caller has already confirmed
/// that isn't the case.
struct PublishToGitHubSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let project: Project
    /// Called once publishing succeeds, so the caller can hide the "Publish to GitHub…" affordance.
    var onPublished: () -> Void = {}

    @State private var name: String
    @State private var isPrivate = true
    @State private var publishing = false
    @State private var publishedURL: String?
    @State private var errorMessage: String?

    init(project: Project, onPublished: @escaping () -> Void = {}) {
        self.project = project
        self.onPublished = onPublished
        _name = State(initialValue: (project.rootPath as NSString).lastPathComponent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Publish to GitHub").font(.title2).bold()

            if let publishedURL {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Published", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(publishedURL)
                        .font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                TextField("Repository name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .disabled(publishing)

                Toggle("Private repository", isOn: $isPrivate)
                    .disabled(publishing)

                Text("Creates a new GitHub repository, sets it as this project's origin, and "
                    + "pushes the current branch.")
                    .font(.caption).foregroundStyle(.secondary)

                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                }
            }

            HStack {
                if publishing {
                    ProgressView().controlSize(.small)
                    Text("Publishing…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(publishedURL == nil ? "Cancel" : "Close") { dismiss() }
                    .disabled(publishing)
                if publishedURL == nil {
                    Button("Publish") { Task { await publish() } }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(publishing || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func publish() async {
        publishing = true
        errorMessage = nil
        let repository = await store.githubPublishProject(
            root: project.rootPath,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            isPrivate: isPrivate)
        publishing = false
        if let repository {
            publishedURL = repository.htmlURL ?? repository.repoID?.htmlURL?.absoluteString
            onPublished()
        } else {
            errorMessage = store.lastError ?? "Publishing failed."
        }
    }
}
