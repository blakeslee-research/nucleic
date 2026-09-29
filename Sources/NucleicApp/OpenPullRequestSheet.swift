import SwiftUI
import NucleicCore
import NucleicProjection

/// "Open Pull Request…" sheet, reachable from a chat's Git menu — the sheet form behind the
/// UX_MACOS Integration-flow wireframe's "Open Pull Request ▸" alternative to a direct merge.
/// Title/Base/Body are prefilled from the session and its resolved ship base branch
/// (`Session.shipBaseBranch(in:)`, the same precedence `AppStore.openPullRequest` itself
/// falls back to — a PR needs a real branch, so a "Push" ship destination is skipped in favor of
/// the next branch in that precedence). The body is a deterministic, editable Markdown draft;
/// a future generated-description hook can replace `initialBody(session:base:)` without
/// changing the sheet's submission path.
///
/// Under nvrsion (shared trunk), a session has no redirectable merge destination — the same
/// reason `SessionDetailView` hides its branch/destination picker there — so the Base field is
/// hidden and `AppStore.openPullRequestForNvrsionSession` (which promotes the session to its own
/// side branch and derives the PR's base itself) is called instead of the worktree intent.
///
/// A chat another Mac owns gets the same sheet: its defaults come from the owner's session facet,
/// and what it collects travels to the owner as a ``NucleicPullRequestDraft``, which runs the same
/// two intents there. The owner answers with the opened URL (``NucleicPullRequestOpened``).
struct OpenPullRequestSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.appPalette) private var palette

    /// Whose chat the pull request is opened for.
    enum Owner {
        /// This Mac's chat: the store's own intents open it.
        case local(Project)
        /// A peer's chat: the sheet's fields are routed to its owner. `suggestionID` is set when
        /// the sheet came from that owner's Autoship card, so the owner retires the card on success.
        case peer(key: NucleicProjectionSessionKey, ownerLabel: String?, suggestionID: String?)
    }

    let session: Session
    let owner: Owner
    private let nvrsionActive: Bool
    /// The local project whose root the in-app pull request page is keyed by, when there is one.
    private let detailRoot: String?

    @State private var title: String
    @State private var prBody: String
    @State private var base: String
    @State private var draft: Bool
    @State private var submitting = false
    @State private var opened: OpenedPullRequest?

    private var sessionStillRunning: Bool {
        session.status != .idle && session.status != .awaitingInput
    }

    private static func initialBody(session: Session, base: String) -> String {
        let summary = session.title
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let branch = session.branch ?? "current branch"
        return """
        \(summary.isEmpty ? session.id.rawValue : summary)

        Opened from Nucleic

        - `\(branch)` → `\(base)`
        """
    }

    init(session: Session, project: Project) {
        self.init(
            session: session, owner: .local(project), nvrsionActive: project.nvrsionActive,
            base: session.shipBaseBranch(in: project).value, detailRoot: project.rootPath)
    }

    /// A peer-owned chat. `base` is the owner's published default; `detailRoot` is this Mac's copy
    /// of the same project, when it has one, so the opened PR can open in-app.
    init(
        session: Session, peer key: NucleicProjectionSessionKey, ownerLabel: String?,
        suggestionID: String?, nvrsionActive: Bool, base: String, detailRoot: String?
    ) {
        self.init(
            session: session,
            owner: .peer(key: key, ownerLabel: ownerLabel, suggestionID: suggestionID),
            nvrsionActive: nvrsionActive, base: base, detailRoot: detailRoot)
    }

    private init(
        session: Session, owner: Owner, nvrsionActive: Bool, base: String, detailRoot: String?
    ) {
        self.session = session
        self.owner = owner
        self.nvrsionActive = nvrsionActive
        self.detailRoot = detailRoot
        _title = State(initialValue: session.title)
        _prBody = State(initialValue: Self.initialBody(session: session, base: base))
        _base = State(initialValue: base)
        _draft = State(initialValue: session.status != .idle && session.status != .awaitingInput)
    }

    private var ownerSuffix: String {
        if case .peer(_, let label?, _) = owner { return " on \(label)" }
        return ""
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
            Text("Opens a PR on GitHub from “\(session.branch ?? session.title)”\(ownerSuffix).")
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
        }

        if !nvrsionActive {
            VStack(alignment: .leading, spacing: 4) {
                Text("Base branch").font(.caption).foregroundStyle(.secondary)
                TextField("Base branch", text: $base)
                    .textFieldStyle(.roundedBorder)
            }
        }

        VStack(alignment: .leading, spacing: 2) {
            Toggle("Open as draft", isOn: $draft)
            if draft && sessionStillRunning {
                Text("Draft — session still running")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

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
                    .foregroundStyle(palette.success)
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
                let github = Button("Open on GitHub") {
                    openURL(opened.url)
                    dismiss()
                }
                // The app reviews pull requests itself now, so the browser is no longer the
                // natural next step — the in-app page takes the prominent default. Without a
                // number (or, for a peer's chat, without this Mac's own copy of the project) there
                // is no page to open, and the browser keeps it.
                if let number = opened.number, let detailRoot {
                    github.buttonStyle(.bordered)
                    Button("Open Pull Request") {
                        store.openPullRequestDetail(root: detailRoot, number: number)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    github
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func submit() async {
        submitting = true
        defer { submitting = false }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleArg = trimmedTitle.isEmpty ? nil : trimmedTitle
        // An emptied-out body means "no body I wrote", not "a body made of whitespace": passing
        // nil lets the intent fall back to its own default description, which is what every other
        // caller of these two intents gets.
        let trimmedBody = prBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyArg = trimmedBody.isEmpty ? nil : prBody
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseArg = nvrsionActive || trimmedBase.isEmpty ? nil : trimmedBase
        let result: OpenedPullRequest?
        switch owner {
        case .local:
            if nvrsionActive {
                result = await store.openPullRequestForNvrsionSession(
                    session.id, title: titleArg, body: bodyArg, draft: draft)
            } else {
                result = await store.openPullRequest(
                    for: session.id, title: titleArg, body: bodyArg, base: baseArg, draft: draft)
            }
        case .peer(let key, _, let suggestionID):
            // Blank fields travel blank and mean "the owner's default" there, as nil does here.
            let pullRequest = NucleicPullRequestDraft(
                title: titleArg ?? "", body: bodyArg ?? "", base: baseArg, draft: draft)
            let command: NucleicAppCommand = suggestionID.map {
                .autoshipPRSuggestion(
                    session: key, suggestionID: $0, action: .openPullRequest,
                    pullRequest: pullRequest)
            } ?? .openPullRequest(session: key, pullRequest: pullRequest)
            let outcome = await store.ownerRouter.route(command)
            guard case .app(_, .completed(let message, _)) = outcome else {
                // A failure is already in `store.lastError` (the router records it).
                result = nil
                break
            }
            guard let url = NucleicPullRequestOpened.url(from: message) else {
                // Opened, but the owner's reply names no URL to offer — nothing left to show.
                dismiss()
                return
            }
            result = OpenedPullRequest(
                url: url, number: NucleicPullRequestOpened.number(from: url), apiModel: nil)
        }
        if let result {
            opened = result
        }
        // On failure `store.lastError` is already set by the intent and surfaces via the app's
        // global error bubble — leave the sheet open so the user can adjust and retry.
    }
}
