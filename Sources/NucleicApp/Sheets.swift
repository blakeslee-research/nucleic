import SwiftUI
import AppKit
import NucleicCore

/// Add a project. Three modes chosen with a segmented picker:
///   • **New** — create a brand-new project from just a name, under **Nucleic Control**
///     (`~/.nucleic/control/<slug>`, always a git repo Nucleic manages).
///   • **Existing** — register a git repo already on disk (pick its path).
///   • **Clone** — clone a git URL into Nucleic Control.
/// Nucleic Control is always on for New + Clone, so both land in the managed
/// `~/.nucleic/control/` location rather than a folder the user picks.
struct AddProjectSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case create = "New"
        case existing = "Existing"
        case clone = "Clone"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .create
    @State private var name = ""
    /// The repo's path, for Existing mode (New and Clone land in the managed Control base).
    @State private var path = ""
    @State private var gitURL = ""
    @State private var defaultBranch = "main"
    @State private var showingRepoPicker = false

    /// Preview of where a controlled project lands: the URL's repo name when cloning, else a
    /// slug of the typed name.
    private var controlDestination: String {
        let folder = mode == .clone
            ? ProjectCloner.repoFolderName(fromGitURL: gitURL)
            : Slug.sanitize(name, fallback: "project")
        return (ProjectCloner.controlBase as NSString).appendingPathComponent(folder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Project").font(.title2).bold()

            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch mode {
            case .create: createFields
            case .existing: existingFields
            case .clone: cloneFields
            }

            HStack {
                if store.cloning {
                    ProgressView().controlSize(.small)
                    Text("Cloning…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.disabled(store.cloning)
                Button(submitLabel) { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 460)
        .sheet(isPresented: $showingRepoPicker) {
            GitHubRepoPickerSheet { repository in
                gitURL = repository.repoID.flatMap { $0.htmlURL.map { "\($0.absoluteString).git" } }
                    ?? gitURL
                if name.isEmpty { name = repository.name }
            }
        }
    }

    // MARK: Mode field groups

    @ViewBuilder private var createFields: some View {
        TextField("Project name", text: $name)

        controlNote(
            "Created under ~/.nucleic/control/ — a managed repo Nucleic owns, kept out of "
                + "iCloud and set up to run sandboxed, autoship-eligible sessions.")
        pathCaption("Destination: \(controlDestination)")
        hint("Initialized as a git repo automatically.")
    }

    @ViewBuilder private var existingFields: some View {
        HStack {
            TextField("Repository path", text: $path)
            Button("Choose…") { chooseFolder() }
        }
        TextField("Name", text: $name)
        TextField("Default branch", text: $defaultBranch)
    }

    @ViewBuilder private var cloneFields: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Git URL to clone", text: $gitURL)
                Button("Browse GitHub…") { showingRepoPicker = true }
            }
            hint("Nucleic clones the repository for you.")
        }

        controlNote(
            "Cloned into ~/.nucleic/control/ — managed by Nucleic and kept out of iCloud, "
                + "so it isn't edited or synced behind your back.")
        pathCaption("Destination: \(controlDestination)")
        TextField("Name (optional)", text: $name)
    }

    // MARK: Shared bits

    /// The "this project runs under Nucleic Control" note, shared by New/Clone. Control is always
    /// on, so this states what happens rather than offering a choice.
    @ViewBuilder private func controlNote(_ caption: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "lock.shield").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Nucleic Control")
                Text(caption).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A wrapping secondary caption (hints / explanations).
    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    /// A single-line, middle-truncated secondary caption for file paths.
    private func pathCaption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
    }

    private var submitLabel: String {
        switch mode {
        case .create: return "Create"
        case .existing: return "Add"
        case .clone: return "Clone"
        }
    }

    private var canSubmit: Bool {
        if store.cloning { return false }
        switch mode {
        case .create:
            // Control supplies the destination, so a name is all that's needed.
            return !name.trimmingCharacters(in: .whitespaces).isEmpty
        case .existing:
            return !name.isEmpty && !path.isEmpty && !defaultBranch.isEmpty
        case .clone:
            // Name is derived from the URL when blank; Control supplies the destination.
            return !gitURL.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        // `begin()`, not `runModal()`: no nested modal run loop on the main thread.
        Task {
            if await panel.begin() == .OK, let url = panel.url {
                path = url.path
                // In Existing mode the chosen folder *is* the repo, so default the name to it.
                if name.isEmpty && mode == .existing { name = url.lastPathComponent }
            }
        }
    }

    private func submit() async {
        switch mode {
        case .create:
            _ = await store.createProject(
                name: name, parentDir: nil, nucleicControl: true, initGitRepo: true)
        case .existing:
            _ = await store.addProject(name: name, rootPath: path, defaultBranch: GitRef(defaultBranch))
        case .clone:
            _ = await store.addClonedProject(
                name: name, gitURL: gitURL, nucleicControl: true, destinationParent: nil)
        }
        dismiss()
    }
}

/// Per-project settings — currently the execution sandbox. When enabled, the project's
/// sessions run `claude` inside an isolated Apple `container` (a Linux VM) with the
/// worktree bind-mounted, instead of directly on the host.
struct ProjectSettingsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let project: Project
    /// Round 6f (RC-10): the copy of the project this sheet was opened with, frozen at `init`. `project` above is
    /// re-supplied by the parent whenever the store changes, so a move, an archive or a peer's settings that land while
    /// the sheet is open show up there. Save compares the fields with THIS copy to find what the user edited and writes
    /// only those into the project as it is then (`AppStore.projectToSave`); it never writes this copy back.
    @State private var opened: Project
    /// Keep the sheet within the project window; content beyond this height scrolls.
    let maximumHeight: CGFloat?

    @State private var defaultBranch: String
    @State private var autoShipBranch: String
    /// Project-wide "Push" ship destination (`ShipDestination.push`). Stored in the same
    /// `autoShipBranch` field as a reserved token, so it's a toggle here rather than a
    /// magic string the user would have to type into the branch box.
    @State private var autoShipPush: Bool
    @State private var suggestPullRequestAfterAutoshipPush: Bool
    /// The inverse of `Project.resuscitationOptOut`: on means peers may resuscitate its chats.
    @State private var allowResuscitation: Bool
    /// Whether this Mac's chats in the project may use other devices' workspaces
    /// (`WorkspaceLeaseSettings.projectBorrows`). A per-Mac choice; default on.
    @State private var allowLeaseBorrow: Bool
    /// Whether this Mac rebuilds this project's chats on its own once their owner is confirmed
    /// gone (`Configuration.resuscitationPolicy.automaticProjectIDs`). A per-Mac choice, held by
    /// the store, not a field of the project; default off.
    @State private var automaticFailover = false
    /// R16's `auto` for this Mac's node (`Configuration.evacuation.auto`). One switch for the whole
    /// Mac, not per project, because the policy is the node's; shown here beside failover. Off by default.
    @State private var automaticEvacuation = false
    @State private var sandboxEnabled: Bool
    @State private var image: String
    @State private var idleMinutes: Int
    @State private var allowHostExec: Bool
    /// Lives in the Remotes card (its host is the origin URL), but it's a field of the sandbox
    /// record, so it's held here and written by `save()` like everything else.
    @State private var sshOverCloudflared: Bool
    // nvrsion (Beta) — shared-trunk versioning; control-only (NVRSION §10).
    @State private var nvrsionEnabled: Bool
    @State private var nvrsionKeepWarm: Int
    @State private var nvrsionPrelandHook: String
    @State private var nvrsionPromoting = false
    @State private var showMove = false
    /// Drives the "Convert to Nucleic Control" confirmation popup (the conversion is permanent —
    /// a Control project can't be released — so it always asks first).
    @State private var confirmingConvert = false
    @State private var canPublishToGitHub = false
    /// Round 6i (C-11): whether Nucleic's own git ignores this project's repository routes (the Remotes card's caption).
    /// Computed once per root in `.task` (it walks the folder and asks `realpath`; not something to redo on every render);
    /// true, the cautious answer, until it is.
    @State private var routesIgnored = true
    @State private var showingPublish = false
    /// Project-local MCP overrides remain a draft until this sheet's ordinary Save button commits
    /// the full Project model.
    @State private var mcpOverrides: [MCPServerOverride]

    /// App-wide kill switch (Settings → Sandbox): when off, `host_exec` is never offered to any
    /// agent, so the per-project "Allow host build/run" toggle below has no effect and is disabled.
    @AppStorage(ContainerServiceSettings.hostExecEnabledKey) private var hostExecEnabled = true

    /// App-wide Auto extension (Settings → Sandbox): when on, chats in Auto run host commands
    /// without a prompt, so the caption below must not promise an approval that won't appear.

    /// Nucleic Control projects are sandboxed project-wide by default (in Nucleic's shared
    /// primary container), so the sandbox toggle is forced on and locked.
    private var controlled: Bool { project.isNucleicControlled }

    init(project: Project, maximumHeight: CGFloat? = nil) {
        self.project = project
        _opened = State(initialValue: project)
        self.maximumHeight = maximumHeight
        _defaultBranch = State(initialValue: project.defaultBranch.value)
        let shipDestination = project.autoShipBranch.map { ShipDestination(stored: $0.value) }
        _autoShipBranch = State(initialValue: shipDestination?.branch?.value ?? "")
        _autoShipPush = State(initialValue: shipDestination?.isPush ?? false)
        _suggestPullRequestAfterAutoshipPush = State(
            initialValue: !project.suppressPushPRPrompt)
        _allowResuscitation = State(initialValue: !project.resuscitationOptOut)
        _allowLeaseBorrow = State(initialValue: WorkspaceLeaseSettings.projectBorrows(project.id))
        let sandbox = project.sandbox ?? ProjectSandbox()
        // A control project is always sandboxed (project-wide), regardless of any stored flag.
        _sandboxEnabled = State(initialValue: project.isNucleicControlled || sandbox.enabled)
        _image = State(initialValue: sandbox.image ?? "")
        _idleMinutes = State(initialValue: max(1, sandbox.idleTimeoutSeconds / 60))
        _allowHostExec = State(initialValue: sandbox.allowHostExec)
        _sshOverCloudflared = State(initialValue: sandbox.sshOverCloudflared)
        let nvrsion = project.nvrsion ?? ProjectNvrsion()
        _nvrsionEnabled = State(initialValue: nvrsion.enabled)
        _nvrsionKeepWarm = State(initialValue: nvrsion.keepWarmIdleSeconds)
        _nvrsionPrelandHook = State(initialValue: nvrsion.prelandHook ?? "")
        _mcpOverrides = State(initialValue: project.mcp?.overrides ?? [])
    }

    /// nvrsion is offered only on control projects using the shared container.
    /// (Per-session containers aren't supported in v0; see NVRSION §15.)
    private var nvrsionAvailable: Bool {
        controlled && !(project.sandbox?.perSessionContainers ?? false)
    }

    var body: some View {
        ScrollView { settingsContent }
            .frame(width: 480)
            .frame(maxHeight: maximumHeight)
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(project.name) Settings").font(.title2).bold()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Default branch")
                    TextField("main", text: $defaultBranch)
                        .textFieldStyle(.roundedBorder)
                }
                Text("New sessions branch their worktree from this ref unless overridden "
                    + "when starting the session.")
                    .font(.caption).foregroundStyle(.secondary)

                Divider()

                Toggle(isOn: $autoShipPush) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Push instead of merging")
                        Text("Finished chats commit and push their own branch to its upstream "
                            + "(`origin/<branch>`) — nothing is merged into a local branch. For "
                            + "teams that review on the remote (PR/CI).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }

                Toggle(isOn: $suggestPullRequestAfterAutoshipPush) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Suggest a pull request after Autoship pushes")
                        Text("Shows a non-blocking prompt to open a pull request after Autoship "
                            + "successfully publishes a chat branch.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .disabled(!autoShipPush)

                HStack {
                    Text("Autoship branch")
                    TextField(defaultBranchPlaceholder, text: $autoShipBranch)
                        .textFieldStyle(.roundedBorder)
                }
                // A push destination merges nowhere, so there is no branch to name while it's on.
                .disabled(autoShipPush)
                Text(autoShipPush
                    ? "Not used while pushing — turn the toggle off to merge into a branch instead. "
                        + "Individual chats can still override this."
                    : "Where autoship merges finished chats. Leave blank to use the project "
                        + "root repo (the default branch above). Individual chats can override this.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))

            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $allowResuscitation) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let other Macs resuscitate this project's chats")
                        Text("If this Mac goes offline for good, a paired Mac can rebuild its "
                            + "chats in this project and continue them. Turn it off to keep them "
                            + "from being rebuilt elsewhere. This Mac stops advertising them at "
                            + "once; it applies to this Mac only.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: $allowLeaseBorrow) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let this project's chats use other devices' workspaces")
                        Text("When this Mac cannot run a command's container or VM, or is short "
                            + "of memory, a paired device may run it. Turn it off to keep this "
                            + "project's commands on this Mac. It applies to this Mac only.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: $automaticFailover) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Automatic failover")
                        Text("If a Mac running this project's chats stops answering and the relay "
                            + "confirms it is gone, this Mac rebuilds them and continues without "
                            + "waiting for you. Off by default: turn it on to let this Mac take "
                            + "over automatically; otherwise you resuscitate them by hand. It "
                            + "applies to this Mac only.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: $automaticEvacuation) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Automatic evacuation")
                        Text("When this Mac is about to go away (low battery, lid closed on "
                            + "battery, shutdown or restart), move its chats to other Macs on "
                            + "your mesh without waiting for you. Off by default. It covers "
                            + "every project and applies to this Mac only.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))

            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $sandboxEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Run sessions in a sandbox container")
                        Text("Executes Claude inside an isolated Linux VM (Apple `container`) "
                            + "with this repo's worktree mounted. Requires Apple Silicon + the "
                            + "`container` tool installed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                // Control projects are sandboxed project-wide; the toggle is forced on + locked.
                .disabled(controlled)
                // H3 round 6d (delta review 9 F4): what a saved sandbox setting changes for Nucleic's own git.
                Text(HostGitSettingsCaption.sandbox)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if controlled {
                    // Nucleic Control: sandboxed project-wide in Nucleic's shared primary
                    // container, plus a grayed-out placeholder for the future per-session option.
                    Text("This project is sandboxed by Nucleic Control — its sessions run in "
                        + "Nucleic's primary managed container.")
                        .font(.caption).foregroundStyle(.secondary)

                    Divider()
                    Toggle(isOn: .constant(project.sandbox?.perSessionContainers ?? false)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Per-session sandboxing")
                            Text("Give each session its own container instead of the shared "
                                + "primary one. Chosen at project creation; not yet available.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(true)
                }

                if sandboxEnabled {
                    Divider()
                    // The shared primary control container always uses the bundled default
                    // image (it serves many projects), so the per-project image override only
                    // applies to non-control (per-session) sandboxes.
                    if !controlled {
                        HStack {
                            Text("Image")
                            TextField(ProjectSandbox.defaultImage, text: $image)
                                .textFieldStyle(.roundedBorder)
                        }
                        Text("Leave blank to use the bundled default image (built on first use).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Stepper(
                        "Stop container after \(idleMinutes) min idle",
                        value: $idleMinutes, in: 1...240)

                    Divider()
                    Toggle(isOn: $allowHostExec) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow host build/run")
                            Text("Lets the sandboxed agent request to build and run executables "
                                + "on the host machine (outside the container) — e.g. compiling "
                                + "and running a macOS binary. "
                                + "Chats in Auto run host commands without asking; every other "
                                + "chat needs your explicit approval for each one."
                                + HostWriteTexts.projectHostExecCopyNote)
                                .font(.caption).foregroundStyle(.secondary)
                            if !hostExecEnabled {
                                Text("The host_exec tool is turned off app-wide in "
                                    + "Settings → Sandbox, so this has no effect until you re-enable it.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(!hostExecEnabled)

                    Divider()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Authentication")
                        // Placeholder: the per-project auth picker isn't wired yet (the choice is
                        // app-wide for now). Hint at it so the project surface foreshadows it.
                        Text("Choosing Claude subscription vs. an API key for just this project is "
                            + "coming in a later version. For now, Nucleic Control sessions use the "
                            + "app-wide choice in Settings → Control.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))

            if controlled {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: $nvrsionEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("nvrsion")
                                Text("BETA")
                                    .font(.caption2).bold()
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(AppTheme.hairline, in: .capsule)
                            }
                            Text("nvrsion is a version-control system built for agentic workflows. "
                                + "It lets Nucleic Control operate orders of magnitude faster and "
                                + "integrates with your existing Git repos, but may complicate some "
                                + "workflows.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(!nvrsionAvailable)

                    if !nvrsionAvailable {
                        Text("Unavailable with per-session containers — nvrsion needs the shared "
                            + "primary container in this version.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if nvrsionEnabled && nvrsionAvailable {
                        Divider()
                        Stepper(
                            "Release an idle file after \(nvrsionKeepWarm)s",
                            value: $nvrsionKeepWarm, in: 1...60)
                        Text("Keep-warm window: a file you've stopped editing is handed to a "
                            + "waiting session after this long, even mid-chat. Lower = faster "
                            + "hand-off, more re-reads.")
                            .font(.caption).foregroundStyle(.secondary)

                        Divider()
                        HStack {
                            Text("Pre-land check")
                            TextField("optional command — e.g. nvrsion-check", text: $nvrsionPrelandHook)
                                .textFieldStyle(.roundedBorder)
                        }
                        Text("Runs on the edited files before each lands in trunk. Non-zero exit "
                            + "rejects that edit back to the agent. Leave blank to land immediately."
                            + " It runs on this Mac, outside the sandbox, at every edit, on files the agent wrote.")
                            .font(.caption).foregroundStyle(.secondary)

                        Divider()
                        // Block promotion while any chat in this project is mid-turn — promoting a
                        // half-written trunk out from under a running agent would land partial work.
                        let chatsRunning = store.isAnySessionRunning(in: project.id)
                        HStack(spacing: 8) {
                            Button {
                                Task {
                                    nvrsionPromoting = true
                                    await store.promoteNvrsionTrunk(project.id)
                                    nvrsionPromoting = false
                                }
                            } label: {
                                if nvrsionPromoting {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("Promote trunk → \(defaultBranchPlaceholder)")
                                }
                            }
                            .disabled(nvrsionPromoting || chatsRunning)
                            Spacer()
                        }
                        Text(chatsRunning
                            ? "Finish or stop this project's running chats before promoting."
                            : "Squash everything currently on the trunk into your real branch as one "
                                + "commit. Trunk reaches your real branch only when you promote.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            }

            ProjectRemotesSection(
                project: project, root: project.rootPath, sshOverCloudflared: $sshOverCloudflared,
                cloudflaredAvailable: sandboxEnabled || controlled,
                repositoryRoutesIgnored: routesIgnored)
                .task(id: project.rootPath) { routesIgnored = store.hostGitIgnoresRepositoryRoutes(root: project.rootPath) }

            ProjectMCPSettingsCard(project: project, overrides: $mcpOverrides)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Repository location")
                            if project.isNucleicControlled {
                                Label("Nucleic Control", systemImage: "lock.shield")
                                    .font(.caption2).labelStyle(.titleAndIcon)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(AppTheme.hairline, in: .capsule)
                            }
                        }
                        Text(project.rootPath)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    if canPublishToGitHub {
                        Button("Publish to GitHub…") { showingPublish = true }
                            .fixedSize()
                    }
                    // A Nucleic Control repo can't be moved or converted — both are permanent
                    // once a project is under Nucleic Control, so these only show off-control.
                    if !project.isNucleicControlled {
                        Button("Enable Nucleic Control…") { confirmingConvert = true }
                            .fixedSize()
                        Button("Move…") { showMove = true }
                    }
                }
                Text(project.isNucleicControlled
                    ? "This repo is permanently managed by Nucleic under ~/.nucleic/control/ — "
                        + "outside iCloud and your own folders. A Nucleic Control project can't "
                        + "be moved or released."
                    : "Relocate this repo to a new folder — e.g. out of iCloud — or bring it "
                        + "permanently under Nucleic Control. Live chats pause and resume "
                        + "automatically; an original is removed only after the move is verified.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        // Re-asked whenever a pin is saved or changed: Publish to GitHub is offered only for a project without a pin whose
        // repository data shows no GitHub remote (H3 landing 1b, F3).
        .task(id: store.originPinRevision) { canPublishToGitHub = !(await store.githubHasOrigin(root: project.rootPath)) }
        .task { automaticFailover = store.projectAutomaticFailover(project.id) }
        .task { automaticEvacuation = store.automaticEvacuationEnabled }
        .sheet(isPresented: $showMove) { MoveProjectSheet(project: project) }
        .sheet(isPresented: $showingPublish) {
            PublishToGitHubSheet(project: project) { canPublishToGitHub = false }
        }
        // The origin pin's confirmation sheet for a request that starts in the Remotes card above (H3 landing 1b, F4):
        // presented from here, as Move and Publish are, because this sheet's own window cannot show a second one from the
        // window's. Only this project's requests of this presenter; RootView presents every other.
        .sheet(item: OriginPinText.binding(store, presenter: .projectSettings, projectID: project.id)) {
            OriginPinSheet(request: $0)
        }
        // A `.projectSettings` request can only be made while this sheet is on screen (the store keeps the sheets that are
        // up, `projectSettingsSheetAppeared`) and is dropped the moment it goes away, including one made just after it closed.
        .onAppear { store.projectSettingsSheetAppeared(project.id) }
        .onDisappear { store.projectSettingsSheetDisappeared(project.id) }
        .confirmationDialog(
            "Convert “\(project.name)” to Nucleic Control?",
            isPresented: $confirmingConvert, titleVisibility: .visible
        ) {
            Button("Keep a Copy & Convert") {
                Task { await store.cloneProjectIntoControl(project.id) }
                dismiss()
            }
            Button("Move Repo In & Convert", role: .destructive) {
                Task { await store.convertProjectToControl(project.id) }
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently brings the project under Nucleic Control — managed in "
                + "~/.nucleic/control/, out of iCloud, using the shared sandbox container, the "
                + "git interceptor, and autoship. It can't be undone: a Nucleic Control project "
                + "can't be released or moved back.\n\n"
                + "“Keep a Copy” clones it into Control and leaves your original folder exactly "
                + "where it is. “Move Repo In” relocates the whole repo (including uncommitted "
                + "work) and removes the original once the move is verified. Either way runs in "
                + "the background; the project is locked until it finishes.")
        }
    }

    /// Placeholder for the autoship-branch field: the default branch (resolved live from the
    /// field above), since a blank autoship branch means "ship to the project root repo".
    private var defaultBranchPlaceholder: String {
        let trimmed = defaultBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? project.defaultBranch.value : trimmed
    }

    private func save() async {
        // Round 6f (RC-10): the sheet builds the values it edits, in the form `ProjectSettingsEdit(opened:)` gives for the
        // project it OPENED with (`opened`, never the re-supplied `project`), and `AppStore.projectToSave` writes into
        // the project as it is now only the fields that differ from that: a folder moved or a project archived while
        // this sheet was open, or a setting a peer changed, is never written back from a stale copy.
        let defaultBranchRef = ProjectSettingsEdit.defaultBranch(text: defaultBranch, fallback: opened.defaultBranch)
        // Push wins over the branch box (which is disabled while it's on) and rides in the same
        // field as its reserved token. Otherwise: blank, or the same as the default branch, means
        // "use the project root repo" — store nil so the resolution falls back to `defaultBranch`
        // (and nested children to their parent).
        let autoShip = ProjectSettingsEdit.autoShipBranch(
            push: autoShipPush, text: autoShipBranch, defaultBranch: defaultBranchRef)
        // Built by `AppStore.ProjectSandboxSheetFields` (H3 round 6e, review C-17: the sheet's own builder, tested): a
        // control project is sandboxed project-wide regardless, but `enabled` is persisted so the stored model matches
        // the locked-on UI; its image is ignored (the shared primary container always uses the default), so no stray
        // override is persisted; per-session containers aren't user-settable yet, so the existing choice is kept.
        let sandbox = AppStore.ProjectSandboxSheetFields(
            enabled: sandboxEnabled, image: image, idleMinutes: idleMinutes, allowHostExec: allowHostExec,
            sshOverCloudflared: sshOverCloudflared
        ).sandbox(for: opened)
        // nvrsion (Beta) — only meaningful on control projects; nil when off so the model stays clean. The trunk-branch
        // name is the current project's (`projectToSave` keeps it).
        let edit = ProjectSettingsEdit(
            defaultBranch: defaultBranchRef,
            autoShipBranch: autoShip,
            suppressPushPRPrompt: !suggestPullRequestAfterAutoshipPush,
            resuscitationOptOut: !allowResuscitation,
            mcp: ProjectSettingsEdit.mcp(overrides: mcpOverrides),
            sandbox: sandbox,
            nvrsion: ProjectSettingsEdit.nvrsion(
                controlled: controlled, enabled: nvrsionEnabled,
                trunkBranch: opened.nvrsion?.trunkBranch ?? ProjectNvrsion.defaultTrunkBranch,
                prelandHook: nvrsionPrelandHook, keepWarmIdleSeconds: nvrsionKeepWarm))
        // H3 round 6d/6e (honest-use review H1-5, delta review 9 F4, review C-3 and C-7): any stored sandbox value makes
        // the project's folders count as agent-writable for Nucleic's own git, for good. The sandbox decision inside is
        // taken against the store's project NOW, never stores nil over a stored value, and changes only the fields
        // edited here; a project with none gets one only when a sandbox field (the toggle, image, idle time, host
        // build/run) was changed, and SSH over cloudflared alone counts only with the sandbox on
        // (`AppStore.projectSandboxToStore`).
        let updated = AppStore.projectToSave(edited: edit, opened: opened, current: store.project(project.id))
        await store.updateProject(updated)
        // The save above stores the flag; this republishes the project's live sessions without
        // (or with) their ownership stamp so peers update their candidates now.
        if updated.resuscitationOptOut != opened.resuscitationOptOut {
            await store.setProjectResuscitationOptOut(
                project.id, optedOut: updated.resuscitationOptOut)
        }
        if allowLeaseBorrow != WorkspaceLeaseSettings.projectBorrows(project.id) {
            WorkspaceLeaseSettings.setProjectBorrows(allowLeaseBorrow, project.id)
        }
        if automaticFailover != store.projectAutomaticFailover(project.id) {
            await store.setProjectAutomaticFailover(project.id, enabled: automaticFailover)
        }
        if automaticEvacuation != store.automaticEvacuationEnabled {
            await store.setAutomaticEvacuationEnabled(automaticEvacuation)
        }
        dismiss()
    }
}

/// Per-project MCP policy. The global registry remains the source of definitions; this only
/// stores the three optional fields that supersede their global/imported defaults for this project.
private struct ProjectMCPSettingsCard: View {
    @Environment(AppStore.self) private var store
    let project: Project
    @Binding var overrides: [MCPServerOverride]
    @State private var servers: [MCPServerConfig] = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("MCP Servers").bold(); Spacer(); Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless) }
            if servers.isEmpty { Text("No MCP server definitions found.").font(.caption).foregroundStyle(.secondary) }
            ForEach(servers) { server in row(server) }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            Text("These settings override the global server policy only for this project. Save the project to apply them to new sessions.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(AppTheme.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
        .task { await load() }
    }

    private func row(_ server: MCPServerConfig) -> some View {
        let override = overrides.first { $0.serverID == server.id }
        let isRepoSourced = MCPRepoSourced.sources.contains(server.source)
        return VStack(alignment: .leading, spacing: 4) {
            Text(server.name).font(.callout).bold()
            if isRepoSourced {
                let trust = MCPRepoSourced.trust(config: server, override: override)
                Text(MCPRepoSourced.statusText(config: server, override: override))
                    .font(.caption)
                    .foregroundStyle(trust == .changed || trust == .needsReview
                        ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                Text(MCPRepoSourced.reviewDetail(server)).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                Picker("Enabled", selection: Binding(get: { override?.enabled == nil ? 0 : override?.enabled == true ? 1 : 2 }, set: { choice in
                    let enabled: Bool? = choice == 0 ? nil : choice == 1
                    // Enabling a repo-sourced entry trusts the file exactly as it reads now;
                    // inheriting or switching it off drops that trust.
                    let trusted = isRepoSourced ? (enabled == true ? server.sourceContentHash : nil) : override?.trustedContentHash
                    update(server.id, enabled: enabled, placement: override?.placement, approval: override?.approvalMode, trustedContentHash: trusted)
                })) { Text("Inherit").tag(0); Text("On").tag(1); Text("Off").tag(2) }.labelsHidden()
                if isRepoSourced {
                    // The registry refuses a Host placement for a repo-supplied entry, so this card
                    // shows where it runs rather than offering a choice that would be discarded.
                    Text("Runs in the sandbox").font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("Placement", selection: Binding(get: { override?.placement?.rawValue ?? "" }, set: { update(server.id, enabled: override?.enabled, placement: MCPServerPlacement(rawValue: $0), approval: override?.approvalMode, trustedContentHash: override?.trustedContentHash) })) { Text("Placement: Inherit").tag(""); Text("Host").tag(MCPServerPlacement.host.rawValue); Text("Container").tag(MCPServerPlacement.container.rawValue) }.labelsHidden()
                }
                Picker("Approval", selection: Binding(get: { override?.approvalMode?.rawValue ?? "" }, set: { update(server.id, enabled: override?.enabled, placement: override?.placement, approval: MCPServerApprovalMode(rawValue: $0), trustedContentHash: override?.trustedContentHash) })) { Text("Approval: Inherit").tag(""); Text("Gated").tag(MCPServerApprovalMode.gated.rawValue); Text("Auto-allow").tag(MCPServerApprovalMode.autoAllow.rawValue) }.labelsHidden()
            }
            VStack(alignment: .leading, spacing: 2) {
                if isRepoSourced { Text(MCPPlacementCopy.repoSuppliedContainerOnly) }
                if project.effectiveSandbox == nil { Text(MCPPlacementCopy.requiresSandbox) }
                if !isRepoSourced { Text(MCPPlacementCopy.secretsCaveat) }
            }.font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func update(_ id: String, enabled: Bool?, placement: MCPServerPlacement?, approval: MCPServerApprovalMode?, trustedContentHash: String? = nil) {
        overrides.removeAll { $0.serverID == id }
        guard enabled != nil || placement != nil || approval != nil else { return }
        var value = MCPServerOverride(serverID: id, enabled: enabled, placement: placement, approvalMode: approval)
        value.trustedContentHash = trustedContentHash
        overrides.append(value)
    }

    private func load() async {
        do {
            let owned = try await store.mcpRegistry.servers()
            let imported = await store.mcpImportedServers(projectID: project.id)
            // Resolution intentionally omits disabled entries; retain imported/owned definitions so
            // a project can explicitly re-enable an otherwise-off server. The same id legitimately
            // appears in more than one of these lists, so merge (last wins) rather than demanding
            // unique keys — `Dictionary(uniqueKeysWithValues:)` trapped here whenever a server was
            // both defined and resolved, which is the ordinary case.
            let resolved = await store.mcpResolvedServers(projectID: project.id)
            let byID = Dictionary((owned + imported.configs + resolved).map { ($0.id, $0) },
                uniquingKeysWith: { _, later in later })
            servers = byID.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch { self.error = error.localizedDescription }
    }
}

/// Safe-move a project's repository to a new location (typically out of iCloud). Picks a
/// destination *parent* folder; the repo keeps its current folder name. Delegates the
/// stop-sessions → copy → repair → verify → rewrite → delete-source work to
/// `AppStore.moveProject`.
struct MoveProjectSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let project: Project

    @State private var destParent = ""

    private var folderName: String { (project.rootPath as NSString).lastPathComponent }
    /// The typed destination with a leading `~` expanded to the home directory;
    /// `URL(fileURLWithPath:)` does not do this for us.
    private var expandedParent: String { (destParent as NSString).expandingTildeInPath }
    private var resolvedPath: String {
        destParent.isEmpty ? "" : (expandedParent as NSString).appendingPathComponent(folderName)
    }
    private var canMove: Bool { !destParent.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move Repository").font(.title2).bold()
            Text("Copies “\(project.name)” into the chosen folder, repairs its git "
                + "worktrees, updates Nucleic, then removes the original. Any running "
                + "chats are paused and become resumable. The move runs in the "
                + "background — you can keep using Nucleic; “\(project.name)” is locked "
                + "until it finishes.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("Destination folder", text: $destParent)
                Button("Choose…") { chooseFolder() }
            }
            if !resolvedPath.isEmpty {
                Text("New location: \(resolvedPath)")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Move") { move() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canMove)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Destination"
        // `begin()`, not `runModal()`: no nested modal run loop on the main thread.
        Task { if await panel.begin() == .OK, let url = panel.url { destParent = url.path } }
    }

    /// Kick the move off in the background and close the sheet immediately — progress and
    /// the project lock are surfaced in the sidebar, so there's nothing to wait on here.
    private func move() {
        let parent = URL(fileURLWithPath: expandedParent)
        Task { await store.moveProject(project.id, toParent: parent) }
        dismiss()
    }
}

/// Convert a non-controlled project into a Nucleic Control repo, the direct entry point from
/// the project's context menu. Offers the two migration modes: **keep a copy** (clone into
/// `~/.nucleic/control/`, leaving the user's original in place — the default) or **move**
/// (relocate the tree into control and delete the original). Both run in the background and
/// surface their lock + progress on the sidebar; the sheet closes immediately.
struct ConvertToControlSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let project: Project

    /// Keep the original working copy (clone into control) vs move the tree into control
    /// (destructive — removes the original). Defaults to the non-destructive keep-a-copy.
    @State private var keepOriginal = true

    private var resolvedPath: String {
        let folder = (project.rootPath as NSString).lastPathComponent
        return (ProjectCloner.controlBase as NSString).appendingPathComponent(folder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Convert to Nucleic Control").font(.title2).bold()
                Text("Bring “\(project.name)” under Nucleic Control — managed in "
                    + "~/.nucleic/control/, kept out of iCloud and away from manual edits, so it "
                    + "can use the shared sandbox container, the git interceptor, and autoship.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Picker("Migration mode", selection: $keepOriginal) {
                Text("Keep my copy").tag(true)
                Text("Move it in").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(keepOriginal
                ? "Clones the repo into Nucleic Control and leaves your original folder exactly "
                    + "where it is. The managed copy starts from your committed history; "
                    + "uncommitted changes stay in your original. Best if you still edit this "
                    + "repo by hand."
                : "Relocates the whole repository — including any uncommitted work — into Nucleic "
                    + "Control, then removes the original once the move is verified. Live chats "
                    + "pause and resume automatically.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("New location: \(resolvedPath)")
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Convert") { convert() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// Kick the chosen conversion off in the background and close immediately — progress and
    /// the project lock are surfaced in the sidebar, so there's nothing to wait on here.
    private func convert() {
        let id = project.id
        if keepOriginal {
            Task { await store.cloneProjectIntoControl(id) }
        } else {
            Task { await store.convertProjectToControl(id) }
        }
        dismiss()
    }
}
