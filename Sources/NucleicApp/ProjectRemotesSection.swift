import NucleicCore
import SwiftUI

/// Project Settings ▸ Remotes — list, add, rename, repoint, remove, and fetch a project's git
/// remotes.
///
/// Exists because a project's remotes were previously set once (by the clone, by the conversion
/// to Nucleic Control, or by "Publish to GitHub…") and then invisible: a stale `origin` or a
/// fork's missing `upstream` could only be fixed by leaving the app and running `git remote` by
/// hand — exactly what a Control project, whose checkout lives behind `~/.nucleic/control/`,
/// is meant to spare you.
///
/// Scope note the UI states out loud: Nucleic itself always pushes, opens PRs, and autoships to
/// `origin`. Other remotes are for fetching and for the agent's own git.
///
/// Also home to "SSH over cloudflared" (``CloudflaredSSH``), because the host it tunnels to *is* the
/// origin URL shown here — the setting is unreadable anywhere else.
///
/// H3 landing 1b (the origin pin, owner answer Q3 "Card edits only the pin"): for a project whose repository an agent can
/// write (`AppStore.originPinApplies(to:)`) the card shows and edits the pin — the one address Nucleic pushes, fetches
/// and opens pull requests at — and lists the repository's own remotes read-only. Every other project (an exempt one)
/// sees the card exactly as described above.
struct ProjectRemotesSection: View {
    @Environment(AppStore.self) private var store

    /// The project whose remotes these are (the pin belongs to it).
    let project: Project
    let root: String
    /// The project's "SSH over cloudflared" flag. Bound rather than applied inline like the remote
    /// edits above: it's a field of the project record, so it lands with the sheet's Save.
    @Binding var sshOverCloudflared: Bool
    /// Round 6f (RC-12): whether the project's sandbox is on (or the project is a Control project, always sandboxed). The
    /// tunnel runs in the sandbox container, so the switch above is locked while this is false.
    let cloudflaredAvailable: Bool
    /// Round 6g (decision l, H3-D149, M48): whether Nucleic's own git ignores the repository's own push address and
    /// address rewrites for this project (a sandboxed, non-exempt project), so the card says so.
    let repositoryRoutesIgnored: Bool

    /// Which field of a row is being edited inline. Editing happens in place rather than in a
    /// nested sheet — this card already lives inside `ProjectSettingsSheet`, and sheet-on-sheet
    /// is fragile on macOS.
    private enum EditField { case url, name }
    private struct Edit: Equatable {
        var remote: String
        var field: EditField
        var text: String
    }

    @State private var remotes: [GitRemote] = []
    @State private var loaded = false
    /// Name of the remote with an operation in flight, so only its row shows a spinner.
    @State private var busy: String?
    @State private var error: String?
    @State private var edit: Edit?
    @State private var removeTarget: GitRemote?
    @State private var addingRemote = false
    @State private var newName = ""
    @State private var newURL = ""
    /// Whether the card shows the pin (a non-exempt project) instead of the repository's remotes. Set by `reload()`; false
    /// until then, and the card shows only its spinner while `loaded` is false.
    @State private var governed = false
    /// The project's pinned address, when `governed` and one is confirmed.
    @State private var pin: HostGitOriginPin?
    /// The repository's own remotes as shown data, when `governed` (listed read-only, M103).
    @State private var repositoryRemotes: [HostGitRepositoryRemote] = []
    /// F10: the repository's `.lfsconfig` names a Git LFS address and the pin stores none: M112 when "Change…" can offer it,
    /// M115 (with the reason) when it cannot, so "Choose Change…" is said only where a checkbox will be there.
    @State private var lfsNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if !loaded {
                ProgressView().controlSize(.small)
            } else if governed {
                pinnedCard
            } else if remotes.isEmpty {
                Text("This repo has no remotes. Add one to fetch from it — name it `origin` to "
                    + "let Nucleic push, open pull requests, and autoship there.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if remotes.count > 4 {
                // The settings sheet is a fixed-width, unscrolled VStack, so a repo with many
                // remotes must not push Save off the bottom of the screen.
                ScrollView { rows }.frame(height: 168)
            } else {
                rows
            }

            // M48 is for a project the pin does not govern; a governed one shows M106 in `pinnedCard`.
            if repositoryRoutesIgnored && !governed && loaded {
                Text(HostGitSettingsCaption.repositoryRoutes)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error {
                Text(error)
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            // The add / rename / edit / remove controls edit the repository's own remotes, which a governed project's
            // card never does (Q3): they are not shown there.
            if !governed {
                addSection
                Divider()
            }
            cloudflaredSection
        }
        .padding(14)
        .background(AppTheme.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
        .task { await reload() }
        // The pin sheet is presented by the settings sheet around this card (F4); re-read the pin when it closes, and
        // whenever a pin is saved, replaced or dropped by any path (the sheet, Publish to GitHub, Convert).
        .onChange(of: store.originPinRequest?.id) { Task { await reload() } }
        .onChange(of: store.originPinRevision) { Task { await reload() } }
        .confirmationDialog(
            "Remove the remote “\(removeTarget?.name ?? "")”?",
            isPresented: Binding(get: { removeTarget != nil },
                                 set: { if !$0 { removeTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let target = removeTarget { Task { await remove(target) } }
            }
            Button("Cancel", role: .cancel) { removeTarget = nil }
        } message: {
            Text(removeTarget?.name == "origin"
                ? "This drops its remote-tracking branches. Nucleic pushes, opens pull requests, "
                    + "and autoships to `origin`, so those stop working until another remote is "
                    + "named `origin`. Nothing in your local history is touched."
                : "This drops its remote-tracking branches. Nothing in your local history is "
                    + "touched, and the repository at the other end is unaffected.")
        }
    }

    // MARK: - Pieces

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Remotes").bold()
            Spacer()
            Button {
                Task { await reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Re-read this repo's remotes")
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(remotes) { remote in
                row(remote)
                if remote.id != remotes.last?.id { Divider() }
            }
        }
    }

    @ViewBuilder
    private func row(_ remote: GitRemote) -> some View {
        if let edit, edit.remote == remote.name {
            editor(for: remote, edit)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(remote.name).font(.callout).bold()
                    if remote.name == "origin" {
                        Text("Nucleic pushes here")
                            .font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(AppTheme.hairline, in: .capsule)
                    }
                    Spacer()
                    if busy == remote.name {
                        ProgressView().controlSize(.small)
                    } else {
                        rowMenu(remote)
                    }
                }
                Text(remote.fetchURL)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                if remote.hasSeparatePushURL {
                    // Displayed, not editable — a separate `pushurl` is a deliberate setup we
                    // shouldn't silently overwrite from here.
                    Text("pushes to \(remote.pushURL)")
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }

    /// The in-place TextField + Save/Cancel that replaces a row while its name or URL is being
    /// edited. Validation gates Save, so a value git would reject — or read as an option — never
    /// reaches the command.
    private func editor(for remote: GitRemote, _ edit: Edit) -> some View {
        let isName = edit.field == .name
        let reason = isName
            ? GitRemoteManager.validateName(edit.text)
            : GitRemoteManager.validateURL(edit.text)
        let duplicate = isName && edit.text != remote.name
            && remotes.contains { $0.name == edit.text }
        let blocked = reason != nil || duplicate

        return VStack(alignment: .leading, spacing: 4) {
            Text(isName ? "Rename “\(remote.name)”" : "URL for “\(remote.name)”")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField(
                    isName ? "upstream" : "https://github.com/org/repo.git",
                    text: Binding(get: { self.edit?.text ?? "" },
                                  set: { self.edit?.text = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !blocked { Task { await commit(edit, on: remote) } } }
                if busy == remote.name {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Save") { Task { await commit(edit, on: remote) } }
                        .disabled(blocked)
                    Button("Cancel") { self.edit = nil }
                }
            }
            if duplicate {
                Text("A remote named “\(edit.text)” already exists.")
                    .font(.caption2).foregroundStyle(.red)
            } else if let reason, !edit.text.isEmpty {
                Text(reason).font(.caption2).foregroundStyle(.red)
            }
        }
    }

    private func rowMenu(_ remote: GitRemote) -> some View {
        Menu {
            Button("Fetch") { Task { await fetch(remote) } }
            Button("Change URL…") {
                error = nil
                edit = Edit(remote: remote.name, field: .url, text: remote.fetchURL)
            }
            Button("Rename…") {
                error = nil
                edit = Edit(remote: remote.name, field: .name, text: remote.name)
            }
            Divider()
            Button("Remove…", role: .destructive) { removeTarget = remote }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    @ViewBuilder
    private var addSection: some View {
        if addingRemote {
            let nameReason = GitRemoteManager.validateName(newName)
            let urlReason = GitRemoteManager.validateURL(newURL)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField("upstream", text: $newName)
                        .textFieldStyle(.roundedBorder).frame(width: 120)
                    TextField("https://github.com/org/repo.git", text: $newURL)
                        .textFieldStyle(.roundedBorder)
                }
                if let reason = nameReason ?? urlReason, !(newName.isEmpty && newURL.isEmpty) {
                    Text(reason).font(.caption2).foregroundStyle(.red)
                } else if remotes.contains(where: { $0.name == newName }) {
                    Text("A remote named “\(newName)” already exists.")
                        .font(.caption2).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { addingRemote = false }
                    Button("Add") { Task { await add() } }
                        .disabled(nameReason != nil || urlReason != nil
                            || remotes.contains(where: { $0.name == newName }))
                }
            }
        } else {
            HStack {
                Button("Add Remote…") {
                    error = nil
                    // A fork's second remote is `upstream` by convention — offer it when free.
                    newName = remotes.contains(where: { $0.name == "upstream" }) ? "" : "upstream"
                    newURL = ""
                    addingRemote = true
                }
                Spacer()
            }
            Text("Nucleic pushes, opens pull requests, and autoships to `origin`. Other remotes "
                + "are for fetching — and for the agent's own git commands.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The ssh host of `origin`, when it has one — what the generated `Host` stanza matches, and
    /// `nil` for an https/local origin (which nothing can tunnel).
    private var originSSHHost: String? {
        // A governed project's `origin` is the pin: the address Nucleic uses (the repository's own is not listed in `remotes`).
        if governed { return pin.flatMap { CloudflaredSSH.sshHost(fromRemoteURL: $0.fetchURL) } }
        guard let origin = remotes.first(where: { $0.name == "origin" }) else { return nil }
        return CloudflaredSSH.sshHost(fromRemoteURL: origin.fetchURL)
    }

    /// Route the sandbox's ssh to `origin` through a Cloudflare tunnel. Lives under the remotes list
    /// because the destination is whatever `origin` points at right now — the caption names the host
    /// so the effect isn't a guess.
    private var cloudflaredSection: some View {
        // Round 6f (RC-12, M41): the tunnel is installed in the sandbox container, so the switch is locked while the
        // sandbox is off (and the project is not a Control project, whose sandbox is always on); the reason sits under
        // it, outside the dimmed label, where it stays readable.
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: $sshOverCloudflared) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SSH over cloudflared")
                    Group {
                        if let host = originSSHHost {
                            Text("Sessions reach `\(host)` through a Cloudflare tunnel: both git and the "
                                + "agent's own `ssh` get `ProxyCommand cloudflared access ssh`. "
                                + "cloudflared is installed in the sandbox container the first time a "
                                + "chat runs; your Mac isn't touched. Travels with the chat: dispatch "
                                + "to another Mac or a cloud runner and that host tunnels too.")
                        } else if loaded {
                            Text("Nothing to tunnel to yet — this needs an SSH `origin` "
                                + "(`git@host:org/repo.git`). Turn it on now and it applies as soon as "
                                + "`origin` is an SSH URL.")
                        } else {
                            Text("Routes this project's SSH through a Cloudflare tunnel.")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!cloudflaredAvailable)
            if !cloudflaredAvailable {
                Text("SSH over cloudflared applies only to sandboxed projects; turn the sandbox on to use it.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - The pin (a governed project)

    /// The card of a project the pin governs: M106's note, the pin (or the way to confirm one), M102 when the repository
    /// names another address, and the repository's own remotes read-only (M103). Driven by `pin`, `repositoryRemotes`.
    private var pinnedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(HostGitSettingsCaption.originPinCardNote(hasPin: pin != nil, lfsServerStored: pin?.lfsURL != nil))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let pin {
                pinRow(pin)
                if let difference = repositoryDifference(from: pin) {
                    differenceNote(difference, pinned: pin)
                }
            } else {
                noPinRow
            }

            if !repositoryRemotes.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(repositoryRemotes, id: \.name) { remote in
                        repositoryRemoteRow(remote)
                    }
                }
            }
        }
    }

    /// No address confirmed yet: the card says so and offers the sheet.
    private var noPinRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("No address confirmed yet.").font(.callout)
            Spacer()
            Button("Confirm Address…") { presentSheet(prefill: .repository) }
        }
    }

    /// The pin: its name, the address as shown (never with a password, query or fragment), where it came from and when,
    /// and its two actions: Fetch (from the pin) and Change… (the sheet).
    private func pinRow(_ pin: HostGitOriginPin) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(pin.name).font(.callout).bold()
                Text("Nucleic pushes here")
                    .font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(AppTheme.hairline, in: .capsule)
                Spacer()
                if busy == pin.name {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Fetch") { Task { await fetchPin(pin) } }
                    // "Change…" opens with the CURRENT pin, never with the repository's address (F5).
                    Button("Change…") { presentSheet(prefill: .currentPin) }
                }
            }
            Text(HostGitOriginPinRules.shownForm(pin.fetchURL))
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
            if let push = pin.pushURL, push != pin.fetchURL {
                Text("pushes to \(HostGitOriginPinRules.shownForm(push))")
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let lfs = pin.lfsURL {
                // The Git LFS address the user chose in the sheet (M106 says large files go there).
                Text("Git LFS: \(HostGitOriginPinRules.shownForm(lfs))")
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            } else if let lfsNote {
                Text(lfsNote)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(sourceLine(pin))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// "Confirmed 2 Dec 2026: <how the address got here>". A pin from a paired device (Q4) names the device when its name is
    /// known, else says "another of your devices": the sender may have taken the address from its repository or from a typed
    /// address, so the line never claims where it was confirmed.
    private func sourceLine(_ pin: HostGitOriginPin) -> String {
        let how: String
        switch pin.source {
        case .clone: how = "the address you entered when you added the project"
        case .published: how = "the repository you created with Publish to GitHub…"
        case .confirmed: how = "confirmed in the address sheet"
        case .edited: how = "changed in the address sheet"
        case .converted: how = "copied from the project this one was converted from"
        case .peer: how = "received from \(store.originPinSourceDeviceName(pin) ?? "another of your devices")"
        }
        return "Confirmed \(pin.confirmedAt.formatted(date: .abbreviated, time: .omitted)): \(how)."
    }

    /// The repository's remote that M102 compares with the pin: the one that HAS the pin's name (`origin` for a first pin),
    /// compared by its plain name (`name` is the quoted display form); nil when the repository has no such remote (the card
    /// then says nothing) or names the same address.
    private func repositoryDifference(from pin: HostGitOriginPin) -> HostGitRepositoryRemote? {
        guard let chosen = repositoryRemotes.first(where: { $0.isNamed(pin.name) }),
              chosen.shownFetchURL != HostGitOriginPinRules.shownForm(pin.fetchURL)
        else { return nil }
        return chosen
    }

    /// M102 with "Use the New Address…": a difference never changes the pin; the button opens the sheet, prefilled with
    /// the repository's address.
    private func differenceNote(_ remote: HostGitRepositoryRemote, pinned pin: HostGitOriginPin) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            OriginPinText.text(
                HostGitSettingsCaption.originPinDiffers(
                    remoteName: remote.name, repositoryAddress: remote.shownFetchURL, pinnedAddress: pin.fetchURL))
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Use the New Address…") { presentSheet(prefill: .repository) }
                Spacer()
            }
        }
    }

    /// One of the repository's own remotes, greyed, with M103: shown, not used, not editable here.
    private func repositoryRemoteRow(_ remote: HostGitRepositoryRemote) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(remote.name).font(.callout).bold()
            Text(remote.shownFetchURL)
                .font(.caption)
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
            if let push = remote.shownPushURL, push != remote.shownFetchURL {
                Text("pushes to \(push)")
                    .font(.caption2)
                    .lineLimit(1).truncationMode(.middle)
            }
            Text(HostGitSettingsCaption.originPinRepositoryRemoteRow)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.tertiary)
    }

    /// Opens the confirmation sheet from the card (no action: it was not asked for by a held-back one). The card sits inside
    /// Project Settings, so the request is presented by the settings sheet (F4); `prefill` says what the field holds (F5).
    private func presentSheet(prefill: OriginPinPrefill) {
        error = nil
        Task {
            await store.presentOriginPinSheet(
                for: project, action: nil, prefill: prefill, presenter: .projectSettings)
        }
    }

    /// Fetch from the pin. `fetchGitRemote` fetches at the pinned address, whatever name the row has; with none it asks.
    private func fetchPin(_ pin: HostGitOriginPin) async {
        await perform(pin.name) { await store.fetchGitRemote(root: root, name: pin.name) }
    }

    // MARK: - Actions

    private func reload() async {
        if store.originPinApplies(to: project) {
            // Q3: a governed project's card shows the pin and the repository's own remotes (read-only, shown forms).
            pin = store.originPin(for: project)
            lfsNote = nil
            if pin != nil, pin?.lfsURL == nil {
                switch store.lfsConfig(for: project) {
                case .none: break
                case .offer: lfsNote = HostGitSettingsCaption.originPinLFSNotStored
                case .unusable(let reason): lfsNote = HostGitSettingsCaption.originPinLFSCannotBeUsed(reason: reason)
                }
            }
            repositoryRemotes = await store.repositoryRemotes(root: root)
            remotes = []
            governed = true
        } else {
            governed = false
            pin = nil
            repositoryRemotes = []
            remotes = await store.gitRemotes(root: root)
        }
        loaded = true
    }

    /// Every mutation funnels through here: mark the row busy, run it, surface `lastError` on
    /// failure, and re-read the list either way (git may have partially applied a rename).
    private func perform(_ name: String?, _ body: () async -> Bool) async {
        error = nil
        busy = name
        let ok = await body()
        busy = nil
        if !ok { error = store.lastError }
        await reload()
    }

    private func add() async {
        let name = newName
        let url = newURL
        await perform(nil) { await store.addGitRemote(root: root, name: name, url: url) }
        if error == nil {
            addingRemote = false
            newName = ""
            newURL = ""
        }
    }

    /// Apply an inline edit — a rename or a URL change — and dismiss the editor if it stuck.
    private func commit(_ edit: Edit, on remote: GitRemote) async {
        await perform(remote.name) {
            switch edit.field {
            case .name:
                return await store.renameGitRemote(
                    root: root, from: remote.name, to: edit.text)
            case .url:
                return await store.setGitRemoteURL(
                    root: root, name: remote.name, url: edit.text)
            }
        }
        if error == nil { self.edit = nil }
    }

    private func remove(_ remote: GitRemote) async {
        removeTarget = nil
        await perform(remote.name) { await store.removeGitRemote(root: root, name: remote.name) }
    }

    private func fetch(_ remote: GitRemote) async {
        await perform(remote.name) { await store.fetchGitRemote(root: root, name: remote.name) }
    }
}
