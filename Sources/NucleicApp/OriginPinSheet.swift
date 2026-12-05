import NucleicCore
import SwiftUI

// H3 landing 1b, the origin pin's user interface (plan sections 1.2 item 6, 3.9, 3.10).
//
// Three views live here, all driven by the `AppStore` pin API and the one text source `HostGitSettingsCaption`:
//  - `OriginPinSheet`: "Where does <project> live?" — the confirmation sheet for an `OriginPinRequest`;
//  - `OriginPinStrip`: the standing banner for an automatic action that was held back for want of a pin (M101);
//  - `OriginPinText`: the small helpers both this file and the Remotes card use to show the API's Markdown texts.
//
// No text of M100 to M113 is spelled in a view: each comes from `HostGitSettingsCaption`. An address is only ever shown
// in its shown form (`HostGitOriginPinRules.shownForm`), and the field's contents never reach a log or an error.
//
// Who presents the sheet (F4): ONE request has ONE presenter (`OriginPinRequest.presenter`). A request that starts in the
// Remotes card, which lives inside Project Settings (itself a sheet), is presented by `ProjectSettingsSheet`, as that
// sheet presents Move and Publish; every other request (the banner, an automatic action, a chat's own action) by
// `RootView`. Each presenter attaches `.sheet(item:)` to `OriginPinText.binding(...)`, which is non-nil only for requests
// of its own presenter (and, for the settings sheet, only for its own project), so no request is ever presented twice.

/// How the pin's texts are drawn. The API's texts mark a host in bold with Markdown (`**host**`) and escape every
/// character of an address, a name or a host that Markdown would read (F9).
enum OriginPinText {
    /// `markdown` as one `Text`, bold host included; falls back to the plain string if it does not parse.
    static func text(_ markdown: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        {
            return Text(attributed)
        }
        return Text(markdown)
    }

    /// The project with `id`, active or archived.
    @MainActor
    static func project(_ id: ProjectID, in store: AppStore) -> Project? {
        store.projects.first { $0.id == id } ?? store.archivedProjects.first { $0.id == id }
    }

    /// The sheet binding of one presenter: the store's request while it is that presenter's (and, with `projectID`, for that
    /// project), nil otherwise; setting nil dismisses it only when the request is still that presenter's.
    @MainActor
    static func binding(
        _ store: AppStore, presenter: OriginPinPresenter, projectID: ProjectID? = nil
    ) -> Binding<OriginPinRequest?> {
        Binding(
            get: {
                guard let request = store.originPinRequest, request.presenter == presenter,
                      projectID == nil || request.projectID == projectID
                else { return nil }
                return request
            },
            set: { newValue in
                if newValue == nil, store.originPinRequest?.presenter == presenter { store.originPinRequest = nil }
            })
    }
}

/// The confirmation sheet (M100): shown at an existing project's first network action (a manual one) and from the
/// Remotes card's "Confirm Address…", "Change…" and "Use the New Address…". It changes nothing until the user presses
/// "Use This Address"; Cancel leaves the project as it was.
struct OriginPinSheet: View {
    @Environment(AppStore.self) private var store

    let request: OriginPinRequest

    @State private var address: String
    /// The Git LFS controls start from the current pin (B1, `OriginPinLFSControls`): the checkbox for the file's server is
    /// ticked when the pin stores exactly that address, and a stored address the file does not offer is kept unless the user
    /// unticks it, so "Change…" never drops or alters one without an act of the user.
    private let lfsControls: OriginPinLFSControls
    @State private var useLFSServer: Bool
    @State private var keepStoredLFS: Bool
    @State private var saving = false
    /// What `confirmOriginPin` said when it refused (M104 or M105, or why the pin could not be saved), shown under the field.
    @State private var refusal: String?

    init(request: OriginPinRequest) {
        self.request = request
        // What the request says the field holds: the pin as it is now for "Change…", the repository's own address (without
        // any password) for a first confirmation and for "Use the New Address…". Empty when there is none to offer.
        _address = State(initialValue: request.prefill)
        let controls = OriginPinLFSControls(proposal: request.proposal)
        lfsControls = controls
        _useLFSServer = State(initialValue: controls.offerTicked)
        _keepStoredLFS = State(initialValue: controls.keepTicked)
    }

    private var projectName: String {
        OriginPinText.project(request.projectID, in: store)?.name ?? "this project"
    }

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What is wrong with the typed address (nil: nothing, or nothing typed yet).
    private var problem: HostGitPinnedURLProblem? {
        trimmed.isEmpty ? nil : HostGitOriginPinRules.problem(with: trimmed)
    }

    /// The address that is saved: the typed one, minus a password it carries (Q2: nothing secret is stored; the note under
    /// the field says which address is used).
    private var addressToSave: String? {
        guard !trimmed.isEmpty else { return nil }
        switch problem {
        case nil: return trimmed
        case .carriesPassword?: return HostGitOriginPinRules.withoutPassword(trimmed)
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(HostGitSettingsCaption.originPinSheetTitle(project: projectName))
                .font(.title3.bold())
                .fixedSize(horizontal: false, vertical: true)

            Text(HostGitSettingsCaption.originPinSheetMessage)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            if let action = request.action {
                // Why the sheet opened: what was not done for want of an address (M101).
                Text(HostGitSettingsCaption.originPinRequired(project: projectName, action: action))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            repositoryLines

            addressField

            if lfsControls.offer != nil || lfsControls.storedShown != nil || request.proposal.lfsUnusableReason != nil {
                lfsSection
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { store.originPinRequest = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Use This Address") { Task { await confirm() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(addressToSave == nil || saving)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    // MARK: - What the repository names

    /// M100's line, built from the very address that is prefilled (`proposal.suggested`) and the remote it came from (S2);
    /// F11: when the repository's address cannot be used, the reason under it (the field stays empty).
    @ViewBuilder
    private var repositoryLines: some View {
        let proposal = request.proposal
        VStack(alignment: .leading, spacing: 4) {
            OriginPinText.text(
                HostGitSettingsCaption.originPinRepositoryNames(
                    address: proposal.suggested ?? proposal.suggestedRemote?.shownFetchURL,
                    remoteName: proposal.suggestedRemote?.name))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if proposal.suggested == nil, let reason = proposal.suggestedProblem {
                Text(HostGitSettingsCaption.originPinProblem(reason))
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let host = proposal.usersOwnRewriteHost {
                OriginPinText.text(HostGitSettingsCaption.originPinUsersRewrite(host: host))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The Git LFS part (B1, A5): the checkbox for the file's server (M100c, the whole address, host in bold; M111 when the
    /// file names another upload server), the "keep" control for a stored address the file does not offer (M116), or, when the
    /// file names a server that cannot be offered, no checkbox and the reason (M115). The two controls are alternatives.
    @ViewBuilder
    private var lfsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let offer = lfsControls.offer {
                Toggle(isOn: Binding(get: { useLFSServer }, set: { on in
                    useLFSServer = on
                    if on { keepStoredLFS = false }
                })) {
                    OriginPinText.text(HostGitSettingsCaption.originPinLFSCheckbox(address: offer.shown))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                if offer.namesAnotherUploadServer {
                    Text(HostGitSettingsCaption.originPinLFSOtherUploadServer)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let reason = request.proposal.lfsUnusableReason, lfsControls.storedShown == nil || !keepStoredLFS {
                // M115 says large files go to the Git LFS server of the address above: true only while no stored Git LFS
                // address is kept (with one kept, the control below says where large files go).
                Text(HostGitSettingsCaption.originPinLFSCannotBeUsed(reason: reason))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let stored = lfsControls.storedShown {
                Toggle(isOn: Binding(get: { keepStoredLFS }, set: { on in
                    keepStoredLFS = on
                    if on { useLFSServer = false }
                })) {
                    OriginPinText.text(HostGitSettingsCaption.originPinLFSKeepStored(address: stored))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    // MARK: - The field

    @ViewBuilder
    private var addressField: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("https://github.com/org/repo.git", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .onSubmit { if addressToSave != nil, !saving { Task { await confirm() } } }
                    .onChange(of: address) { refusal = nil }
                if saving { ProgressView().controlSize(.small) }
            }
            // When editing, the way back to the address as it is confirmed now.
            if let current = request.proposal.current, trimmed != current.fetchURL {
                Button("Use the address confirmed now: \(HostGitOriginPinRules.shownForm(current.fetchURL))") {
                    address = current.fetchURL
                }
                .buttonStyle(.link)
                .font(.caption)
                .lineLimit(1).truncationMode(.middle)
            }
            if let problem {
                if problem == .carriesPassword {
                    // M105 as a note: the sheet saves the address without the password (`addressToSave`).
                    Text(HostGitSettingsCaption.originPinProblem(
                        problem, withoutPassword: HostGitOriginPinRules.withoutPassword(trimmed)))
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    // M104, M110.
                    Text(HostGitSettingsCaption.originPinProblem(problem))
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let refusal {
                Text(refusal)
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Confirm

    private func confirm() async {
        guard let toSave = addressToSave, !saving else { return }
        saving = true
        refusal = nil
        // The offer is the one the proposal held when the sheet opened: its exact value is what is stored; the file is
        // never read again here. A stored address is kept unless the user unticked it (B1).
        let saved = await store.confirmOriginPin(
            projectID: request.projectID, address: toSave,
            lfs: lfsControls.choice(offerOn: useLFSServer, keepOn: keepStoredLFS))
        saving = false
        if saved {
            store.originPinRequest = nil
        } else {
            // This feature's own message (M104, M105, or why the pin could not be saved) is shown under the field and
            // taken off the bubble, since the sheet sits above it; any other message in the bubble is left alone.
            refusal = store.takeOriginPinMessage()
        }
    }
}

/// The standing strip for an automatic action that was held back for want of an address (M101): autoship at a turn's end,
/// the branch restore, the tunnel host. One row per project, in the style of the other standing strips
/// (`GitStandingStrip`, a deep amber under the toolbar glass, white text), with "Confirm Address…" that opens the sheet. The
/// row stands until the user confirms an address (`confirmOriginPin` clears it) or the project is no longer governed; it
/// cannot be dismissed.
struct OriginPinStrip: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        // Sorted so the rows keep their place between redraws.
        let notices = store.originPinNotices.sorted { $0.key.rawValue < $1.key.rawValue }
        VStack(spacing: 0) {
            ForEach(notices, id: \.key) { notice in
                if let project = OriginPinText.project(notice.key, in: store) {
                    row(project: project, action: notice.value)
                }
            }
        }
    }

    private func row(project: Project, action: HostGitOriginPinRequired.Action) -> some View {
        let text = HostGitSettingsCaption.originPinRequired(project: project.name, action: action)
        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .heavy))
                .accessibilityHidden(true)
            Text(text)
                .font(.body.weight(.semibold))
                .lineLimit(2)
                .truncationMode(.tail)
            Spacer(minLength: 12)
            Button("Confirm Address…") {
                // A project that has a pin by now opens with the current pin, never with the repository's address over it (B2).
                let prefill: OriginPinPrefill = store.originPin(for: project) != nil ? .currentPin : .repository
                Task { await store.presentOriginPinSheet(for: project, action: action, prefill: prefill) }
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.heavy))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(.white.opacity(0.16), in: .capsule)
            .help("Choose where this project's work is pushed and fetched")
            .accessibilityLabel("Confirm where \(project.name) lives")
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(Color(red: 0.70, green: 0.36, blue: 0.04).opacity(0.88))
        .help(text)
        .accessibilityElement(children: .contain)
    }
}
