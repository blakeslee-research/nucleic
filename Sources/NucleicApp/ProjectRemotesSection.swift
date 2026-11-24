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
struct ProjectRemotesSection: View {
    @Environment(AppStore.self) private var store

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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if !loaded {
                ProgressView().controlSize(.small)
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

            if repositoryRoutesIgnored {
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
            addSection
            Divider()
            cloudflaredSection
        }
        .padding(14)
        .background(AppTheme.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
        .task { await reload() }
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

    // MARK: - Actions

    private func reload() async {
        remotes = await store.gitRemotes(root: root)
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
