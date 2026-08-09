import SwiftUI
import NucleicCore

/// "Open Pull Request…" sheet, reachable from a chat's Git menu — the sheet form behind the
/// UX_MACOS Integration-flow wireframe's "Open Pull Request ▸" alternative to a direct merge.
/// Title/Base are prefilled from the session and its resolved ship base branch
/// (`Session.shipBaseBranch(in:)`, the same precedence `AppStore.openPullRequest` itself
/// falls back to — a PR needs a real branch, so a "Push" ship destination is skipped in favor of
/// the next branch in that precedence); Body is left to the intent's own default unless the user types one, so a
/// blank field here doesn't clobber that default with an empty PR body.
///
/// Under nvrsion (shared trunk), a session has no redirectable merge destination — the same
/// reason `SessionDetailView` hides its branch/destination picker there — so the Base field is
/// hidden and `AppStore.openPullRequestForNvrsionSession` (which promotes the session to its own
/// side branch and derives the PR's base itself) is called instead of the worktree intent.
struct OpenPullRequestSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    let session: Session
    let project: Project

    @State private var title: String
    @State private var prBody = ""
    @State private var bodyEdited = false
    @State private var base: String
    @State private var draft = false
    @State private var submitting = false
    @State private var opened: OpenedPullRequest?

    private var nvrsionActive: Bool { project.nvrsionActive }

    init(session: Session, project: Project) {
        self.session = session
        self.project = project
        _title = State(initialValue: session.title)
        _base = State(initialValue: session.shipBaseBranch(in: project).value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let opened {
                successView(opened)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled(submitting)
    }

    @ViewBuilder
    private var form: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Open Pull Request").font(.title2).bold()
            Text("Opens a PR on GitHub from “\(session.branch ?? session.title)”.")
                .font(.callout).foregroundStyle(.secondary)
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Title").font(.caption).foregroundStyle(.secondary)
            TextField("Title", text: $title)
                .textFieldStyle(.roundedBorder)
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Body").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $prBody)
                .font(.callout)
                .frame(height: 100)
                .padding(6)
                .background(AppTheme.surface, in: .rect(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hairline, lineWidth: 1))
                .onChange(of: prBody) { bodyEdited = true }
        }

        if !nvrsionActive {
            VStack(alignment: .leading, spacing: 4) {
                Text("Base branch").font(.caption).foregroundStyle(.secondary)
                TextField("Base branch", text: $base)
                    .textFieldStyle(.roundedBorder)
            }
        }

        Toggle("Open as draft", isOn: $draft)

        Divider()

        HStack(spacing: 10) {
            if submitting {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button("Cancel") { dismiss() }.disabled(submitting)
            Button("Open Pull Request") { Task { await submit() } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(submitting || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func successView(_ opened: OpenedPullRequest) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pull request opened").font(.title2).bold()
                    Text(opened.number.map { "#\($0)" } ?? opened.url.absoluteString)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                Button("Open on GitHub") {
                    openURL(opened.url)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func submit() async {
        submitting = true
        defer { submitting = false }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleArg = trimmedTitle.isEmpty ? nil : trimmedTitle
        let bodyArg = bodyEdited ? prBody : nil
        let result: OpenedPullRequest?
        if nvrsionActive {
            result = await store.openPullRequestForNvrsionSession(
                session.id, title: titleArg, body: bodyArg, draft: draft)
        } else {
            let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
            result = await store.openPullRequest(
                for: session.id,
                title: titleArg,
                body: bodyArg,
                base: trimmedBase.isEmpty ? nil : trimmedBase,
                draft: draft)
        }
        if let result {
            opened = result
        }
        // On failure `store.lastError` is already set by the intent and surfaces via the app's
        // global error bubble — leave the sheet open so the user can adjust and retry.
    }
}
