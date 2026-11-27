import SwiftUI
import AppKit
import NucleicCore

/// The two standing strips of H3 round 6e (E5) and the list behind the first. They sit at the top of the detail pane
/// beside the read-only strip (`RootView`), in its style: a translucent deep amber under the toolbar glass, white text.
/// Neither can be dismissed: each stands while its condition does.
private struct GitStandingStrip<Trailing: View>: View {
    let systemImage: String
    let text: String
    let lineLimit: Int
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .heavy))
                .accessibilityHidden(true)
            Text(text)
                .font(.body.weight(.semibold))
                .lineLimit(lineLimit)
                .truncationMode(.tail)
            Spacer(minLength: 12)
            trailing()
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(Color(red: 0.70, green: 0.36, blue: 0.04).opacity(0.88))
        .help(text)
        // `.contain`, not `.combine`: the button inside stays its own element, with its own label.
        .accessibilityElement(children: .contain)
    }
}

/// A standing strip for the damaged remembered-roots state: Nucleic can't trust its list of folders that agents can
/// write, so its own git treats every project as one agents can write, until the user removes the set-aside file and
/// restarts. The text is the model's (`AppStore.hostGitRememberedRootsDamagedNotice`: it names the file and the folder).
/// The button shows the folder in Finder; nothing here deletes the file, the user decides that knowingly there.
struct RememberedRootsDamagedStrip: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        // Round 6e (wiring item 7): the store's damaged state is observed now, so the notice and the folder it names
        // are read straight from the store (the folder as the store's load found it, not derived here).
        Group {
            if let notice = store.hostGitRememberedRootsDamagedNotice {
                GitStandingStrip(systemImage: "exclamationmark.triangle.fill", text: notice, lineLimit: 3) {
                    if let folder = store.hostGitRememberedRootsDamagedFolder {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.heavy))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.16), in: .capsule)
                        .help("Show the folder with the damaged file in Finder")
                        .accessibilityLabel("Show the folder of Nucleic's list of writable folders in Finder")
                    }
                }
            }
        }
    }
}

/// A standing strip while the store holds at least one git recovery item: one line (how many, for which project) and
/// a button that presents the list.
struct GitRecoveryStrip: View {
    @Environment(AppStore.self) private var store
    @State private var showingList = false

    var body: some View {
        let items = store.gitRecovery.items
        Group {
            if let text = GitRecoveryPresentation.stripText(items: items, projects: recoveryProjects(store)) {
                GitStandingStrip(systemImage: "arrow.triangle.2.circlepath", text: text, lineLimit: 2) {
                    Button("Review") { showingList = true }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.heavy))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.16), in: .capsule)
                        .help("Review the interrupted git operations")
                        .accessibilityLabel("Review interrupted git operations")
                }
            }
        }
        .sheet(isPresented: $showingList) { GitRecoveryListView() }
    }
}

@MainActor
private func recoveryProjects(_ store: AppStore) -> [GitRecoveryProject] {
    store.projects.map { GitRecoveryProject(name: $0.name, rootPath: $0.rootPath) }
}

/// The list: one row per recovery item with the project's name, the model's text for the item, and every action the
/// store can perform for it (round 6f, RC-11): Acknowledge for an interrupted operation or a kept stash, Restore Branch
/// and Release for a branch a cleanup deleted, Discard for a record that failed the checks (behind a warning when a
/// newer version of Nucleic wrote it), and, round 6h, End Rebase for a rebase left stopped because of an autostash.
/// Everything but Restore Branch asks first (round 6i: End Rebase's dialog names the chat and its folder).
struct GitRecoveryListView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// An action waiting for the user's confirmation, with the row it was chosen on.
    private enum Pending: Equatable {
        case discard(GitRecoveryRow)
        case acknowledge(GitRecoveryRow)
        case release(GitRecoveryRow)
    }
    @State private var confirming: Pending?
    /// Round 6i (H3-D180, T6h-4): End Rebase waiting for the user's confirmation: the row, and the chat and folder the
    /// store's own records give for it (asked before the dialog is shown, so the dialog can name them).
    private struct EndRebaseConfirmation: Equatable {
        let row: GitRecoveryRow
        let chatTitle: String
        let folder: String
    }
    @State private var confirmingEndRebase: EndRebaseConfirmation?
    @State private var failure: String?
    /// An action is running: the buttons stay off until it returns, so a second tap cannot act on a row already gone.
    @State private var working = false

    private var rows: [GitRecoveryRow] {
        GitRecoveryPresentation.rows(items: store.gitRecovery.items, projects: recoveryProjects(store))
    }

    var body: some View {
        let list = rows
        VStack(alignment: .leading, spacing: 14) {
            Text("Interrupted git operations").font(.title2).bold()
            Text("Nucleic stopped these before they finished. Git operations in these projects can wait until each item is settled.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if list.isEmpty {
                Text("Nothing is waiting for you.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(list) { row in rowView(row) }
                    }
                }
                .frame(maxHeight: 360)
            }

            if let failure {
                Text(failure).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("Close the list of interrupted git operations")
            }
        }
        .padding(20)
        .frame(width: 540)
        // The list follows the store: a discarded record leaves it, and an empty list closes the sheet.
        .onChange(of: list.isEmpty) { _, empty in if empty { dismiss() } }
        .confirmationDialog(
            confirmationTitle,
            isPresented: .init(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible
        ) {
            switch confirming {
            case .discard(let row):
                if let title = row.discardTitle {
                    Button(title, role: .destructive) { discard(row) }
                }
            case .acknowledge(let row):
                if let title = row.acknowledgeTitle {
                    Button(title) { acknowledge(row) }
                }
            case .release(let row):
                if let title = row.releaseBranchTitle {
                    Button(title, role: .destructive) { release(row) }
                }
            case nil:
                EmptyView()
            }
            Button("Cancel", role: .cancel) { confirming = nil }
        } message: {
            Text(confirmationMessage)
        }
        // Round 6i (H3-D180): End Rebase asks first and names the chat and its folder; Cancel is the default action.
        .confirmationDialog(
            HostGitRecoveryTexts.endRebaseConfirmTitle(chat: confirmingEndRebase?.chatTitle ?? ""),
            isPresented: Binding(
                get: { confirmingEndRebase != nil }, set: { if !$0 { confirmingEndRebase = nil } }),
            titleVisibility: .visible,
            presenting: confirmingEndRebase
        ) { confirmation in
            if let title = confirmation.row.endRebaseTitle {
                Button(title) { endRebase(confirmation.row) }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { confirmation in
            Text(HostGitRecoveryTexts.endRebaseConfirmText(folder: confirmation.folder))
        }
    }

    /// The confirmation's title for the pending action: Discard's names the project, never the record.
    private var confirmationTitle: String {
        switch confirming {
        case .discard(let row):
            return GitRecoveryPresentation.discardConfirmationTitle(projectName: row.projectName)
        case .acknowledge:
            return GitRecoveryPresentation.acknowledgeConfirmationTitle
        case .release:
            return GitRecoveryPresentation.releaseConfirmationTitle
        case nil:
            return ""
        }
    }

    /// The confirmation's message for the pending action: Discard's is the newer-build warning for a record a newer
    /// version of Nucleic wrote, the plain message otherwise.
    private var confirmationMessage: String {
        switch confirming {
        case .discard(let row):
            return row.discardWarning ?? GitRecoveryPresentation.discardConfirmationMessage
        case .acknowledge(let row):
            // Round 6i (T6h-13): the row that offers End Rebase has its own message (acknowledging leaves the rebase stopped).
            return GitRecoveryPresentation.acknowledgeConfirmationText(endsRebase: row.endRebaseTitle != nil)
        case .release:
            return GitRecoveryPresentation.releaseConfirmationMessage
        case nil:
            return ""
        }
    }

    private func rowView(_ row: GitRecoveryRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(row.projectName).font(.callout).bold()
                .lineLimit(1).truncationMode(.tail)
            // The model's text as it returned it (escaped and labelled there); bounded here so it cannot push the
            // buttons off the sheet.
            Text(row.text)
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(8).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .help(row.text)
            if !row.actions.isEmpty {
                HStack {
                    Spacer()
                    // One button per action the row offers, in the presentation's order.
                    if let title = row.restoreBranchTitle {
                        Button(title) { restore(row) }
                            .disabled(working)
                            .accessibilityLabel("\(title): recreate the deleted branch in \(row.projectName)")
                    }
                    if let title = row.releaseBranchTitle {
                        Button(title) { confirming = .release(row) }
                            .disabled(working)
                            .accessibilityLabel("\(title) the kept commits of the deleted branch in \(row.projectName)")
                    }
                    // Round 6h (H3-D170; M52): End Rebase, the app's own action for a rebase left stopped because of an
                    // autostash, before Acknowledge. Round 6i (H3-D180, T6h-4, T6h-22): it asks first (the dialog names the
                    // chat and its folder), and the button's accessible name names the project.
                    if let title = row.endRebaseTitle {
                        Button(title) { askEndRebase(row) }
                            .disabled(working)
                            .accessibilityLabel("End the stopped rebase in \(row.projectName)")
                    }
                    if let title = row.acknowledgeTitle {
                        Button(title) { confirming = .acknowledge(row) }
                            .disabled(working)
                            .accessibilityLabel("\(title) the interrupted git operation in \(row.projectName)")
                    }
                    if let title = row.discardTitle {
                        Button(title, role: .destructive) { confirming = .discard(row) }
                            .disabled(working)
                            .accessibilityLabel("\(title) the record in \(row.projectName)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(AppTheme.surface, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppTheme.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Interrupted git operation in \(row.projectName)")
    }

    private func discard(_ row: GitRecoveryRow) {
        confirming = nil
        failure = nil
        working = true
        Task {
            // On success the item is gone from `gitRecovery.items`, so the list refreshes by itself.
            let discarded = await store.discardRejectedGitRecoveryRecord(row.id)
            if !discarded {
                failure = GitRecoveryPresentation.discardFailedText
                store.lastError = GitRecoveryPresentation.discardFailedText
            }
            working = false
        }
    }

    /// Acknowledge: the store's call returns nothing, so an item still listed afterwards (it could not be claimed or
    /// updated) is the failure.
    private func acknowledge(_ row: GitRecoveryRow) {
        confirming = nil
        failure = nil
        working = true
        Task {
            await store.acknowledgeGitRecoveryItem(row.id)
            if store.gitRecovery.items.contains(where: { $0.id == row.id }) { actionFailed() }
            working = false
        }
    }

    private func restore(_ row: GitRecoveryRow) {
        failure = nil
        working = true
        Task {
            let restored = await store.restoreReclaimedBranch(row.id)
            if !restored { actionFailed() }
            working = false
        }
    }

    private func release(_ row: GitRecoveryRow) {
        confirming = nil
        failure = nil
        working = true
        Task {
            let released = await store.releaseReclaimedBranchRecovery(row.id)
            if !released { actionFailed() }
            working = false
        }
    }

    /// Round 6i (H3-D180): the first half of End Rebase: the store's records name the chat whose worktree the item is in
    /// (`endRebaseTarget(for:)`); the dialog is shown only for an item that has one. An item that has none (the list
    /// withdraws End Rebase from it when it is listed; the records may have changed since) is not acted on: the store's
    /// own refusal text (M74, as `endGitRecoveryRebase` says it for the same condition) is shown, round 6j (T6i-14).
    private func askEndRebase(_ row: GitRecoveryRow) {
        failure = nil
        guard let item = store.gitRecovery.items.first(where: { $0.id == row.id }) else { return }
        working = true
        Task {
            if let target = await store.endRebaseTarget(for: item) {
                confirmingEndRebase = EndRebaseConfirmation(row: row, chatTitle: target.chatTitle, folder: target.folder)
            } else {
                failure = HostGitRecoveryTexts.endRebaseRefusedText
                store.lastError = HostGitRecoveryTexts.endRebaseRefusedText
            }
            working = false
        }
    }

    /// End Rebase: the store ends the rebase and acknowledges the item, so it leaves the list; on failure the store says why
    /// in `lastError` (git's own words behind "Nucleic couldn't end the rebase", or the generic text), which the sheet
    /// shows too.
    private func endRebase(_ row: GitRecoveryRow) {
        failure = nil
        working = true
        Task {
            let ended = await store.endGitRecoveryRebase(row.id)
            if !ended { failure = store.lastError ?? GitRecoveryPresentation.actionFailedText }
            working = false
        }
    }

    private func actionFailed() {
        failure = GitRecoveryPresentation.actionFailedText
        store.lastError = GitRecoveryPresentation.actionFailedText
    }
}
