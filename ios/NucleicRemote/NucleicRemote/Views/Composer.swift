import SwiftUI
import HydrangeaProtocol

/// Start a new chat, revealed as a floating bar when "New Chat" is tapped (see `NewChatAffordance`).
/// Styled as the same Liquid Glass composer bar the open session carries, for consistency.
///
/// **Three rows, in reach order.** This composer used to stack up to six: project + Auto, a mesh
/// destination picker, model + effort + an overflow chevron, a disclosed base-branch/worktree
/// block, attachments, and the field. On a Mac that's one wide strip; on a phone it was a wall
/// that pushed the field — the only row anyone actually came for — up under the navigation bar,
/// with the keyboard eating the rest. So it now reads top to bottom as *context → what → how
/// much*:
///
/// 1. **Context** — the project, Auto, and a `⋯` holding everything rare (run destination, base
///    branch, worktree). None of those change per chat; they don't deserve permanent rows.
/// 2. **The field**, with attach and send.
/// 3. **The Intelligence rail** and its route line — closest to the thumb, because it's the one
///    control you're most likely to adjust right before sending, and the bottom of the composer
///    is the easiest place on a phone to reach.
///
/// The model and effort menus are *gone* as standing controls: the rail replaces them exactly as
/// it does on the Mac, and the route line beneath it still opens both for a deliberate pin. When
/// the host doesn't route (older Mac, or the Settings toggle off), row 3 falls back to the old
/// pair of menus so nothing becomes unreachable.
struct StartChatComposer: View {
    @EnvironmentObject var store: RemoteStore
    /// The prompt text, owned by `NewChatAffordance` so it can coordinate auto-focus and the
    /// close-on-empty-dismiss behaviour with the composer.
    @Binding var draft: String
    /// The prompt field's focus, likewise owned by the affordance (auto-focused on open, resigned
    /// to dismiss the keyboard).
    var focus: FocusState<Bool>.Binding
    /// Called after a chat is kicked off, so the affordance can dismiss the composer.
    var onStart: (() -> Void)? = nil
    /// When set, the composer is scoped to this project and the picker is hidden — used by a
    /// project page's "New Chat", so the chat always lands in that project.
    var lockedProject: WireProject? = nil
    @State private var projectID: ProjectID?
    /// Hydrangea (mesh work queue): run on the project's own Mac (false) or on Hydrangea (true) —
    /// auto-routed to the best eligible mesh host and kept on the optimal host between turns.
    /// The phone itself can't run sessions, so every Hydrangea candidate is already "not here".
    /// Shown only when a connected peer could actually take it.
    @State private var runOnMesh = false
    @State private var autoOverride: Bool?
    @State private var model: String?
    @State private var effort = MobileEfforts.fallback
    /// The Intelligence rail's stop for the chat about to start. Opens at the host's default each
    /// time, the same stop the Mac's new-chat composer opens at.
    @State private var intelligence = IntelligenceLevel.fallback.rawValue
    /// Whether the rail has been seeded from the host's catalog for this composer. The catalog is
    /// re-sent whenever the host's routing posture moves. Seeding only once keeps that from
    /// resetting a stop the user just picked.
    @State private var seededIntelligence = false
    /// Orchestra — the constellation past Max. Mirrored into `effort` as the wire sentinel on
    /// change, so the existing start path carries it unchanged.
    @State private var orchestra = false
    /// The stop under the finger mid-drag, so the route line follows it before the binding
    /// commits on release. `nil` between gestures.
    @State private var intelligencePreview: Int?
    /// What each stop resolves to for this draft, asked of the host that would run the chat.
    @StateObject private var routePreview = IntelligencePreviewModel()
    /// Bumped whenever the host pushes a new catalog (its routing posture moved), so the host is
    /// asked again for the draft already on screen.
    @State private var catalogEpoch = 0
    // Advanced options (the Mac new-session sheet's base branch + worktree fields). Now reached
    // from the `⋯` menu rather than a disclosed row — they're set once per project, not per chat.
    @State private var showOptions = false
    @State private var baseBranch = ""
    @State private var useWorktree = true
    // Files/images attached to the opening message (see `ComposerAttachments`) — shipped as bytes
    // and materialized into the new session's working tree host-side.
    @State private var attachments: [StagedAttachment] = []
    @State private var attachmentsOverflowed = false

    private var projects: [WireProject] { store.dashboard.projects }
    /// The picker defaults to "No project" (nil) rather than auto-selecting the first project, so a
    /// typed prompt never quietly starts an agent in a repo the user didn't choose — they pick one
    /// explicitly before the send button lights. A project page's composer stays scoped via
    /// `lockedProject`.
    private var selected: WireProject? {
        lockedProject ?? projects.first { $0.id == projectID }
    }
    private var controlled: Bool { selected?.isNucleicControlled ?? false }
    /// Whether the "Run on: This Mac / Mesh" picker should appear for the current selection.
    private var meshAvailable: Bool {
        guard let id = selected?.id else { return false }
        return store.meshDispatchAvailable(forProject: id)
    }
    /// Auto-approve for the chat about to start: the user's choice, defaulting to on for a Nucleic
    /// Control project (matching the Mac's default) and off elsewhere.
    private var effectiveAuto: Bool { autoOverride ?? controlled }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            contextRow
            // Staged attachments ride above the field, matching the in-session composer.
            if !attachments.isEmpty {
                StagedAttachmentBar(attachments: $attachments)
            }
            if attachmentsOverflowed {
                Text("Some files were too large to attach.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            fieldRow
            intelligenceRow
            if !store.canControl {
                Text("This device is view-only.").font(.caption2).foregroundStyle(.secondary)
            }
        }
        // The same Liquid Glass bar the open session carries, so the new-chat entry box is visually
        // identical to the in-chat composer.
        .composerBar(orchestra: orchestraActive)
        // Prefill the base branch with the project's default so it actually appears (mirroring the
        // Mac composer's `effectiveBranch`), rather than sitting as an empty placeholder.
        .onAppear(perform: syncToProject)
        .onChange(of: projectID) { _, _ in syncToProject() }
        // Open the rail at the host's default once the host's ladder is in hand, as the Mac's
        // new-chat composer does. Keyed on the catalog because it arrives with the welcome, often
        // after this view first appears. A later catalog only moves the rail if its stop left the
        // ladder.
        .task(id: store.intelligenceCatalog) {
            catalogEpoch &+= 1
            guard store.routesIntelligence else { return }
            if !seededIntelligence {
                seededIntelligence = true
                intelligence = store.defaultIntelligenceLevel
                orchestra = false
            } else if store.intelligenceCatalog.level(intelligence) == nil {
                intelligence = store.defaultIntelligenceLevel
            }
        }
        // Orchestra is a rail position on screen but the effort sentinel on the wire; keep the two
        // in step here so the start path below needs no special case.
        .onChange(of: orchestra) { _, on in
            effort = on
                ? store.modelCatalog.orchestraSentinelOrFallback
                : (store.modelCatalog.offeredEfforts(forModel: model).last ?? MobileEfforts.fallback)
        }
        // Ask the host that would run this chat what every stop resolves to for the draft. Only
        // while the rail is what picks the model: Orchestra and `/override:` name their own.
        .task(id: previewContext) {
            routePreview.update(
                store: store,
                prompt: previewContext.active ? previewContext.prompt : nil,
                session: nil,
                project: previewContext.project,
                refresh: String(previewContext.epoch))
        }
        .onDisappear { routePreview.reset() }
        // Switching to a model with a lower effort cap can't leave an unsupported level selected.
        .onChange(of: model) { _, newModel in
            let levels = store.modelCatalog.offeredEfforts(forModel: newModel)
            let sentinel = store.modelCatalog.orchestraSentinelOrFallback
            if effort.caseInsensitiveCompare(sentinel) != .orderedSame, !levels.contains(effort) {
                effort = levels.last ?? MobileEfforts.fallback
            }
        }
    }

    // MARK: - Row 1: context

    /// Project, Auto, and a `⋯` for the rare per-project settings. Everything here is chosen once
    /// and then left alone, which is why it's one compact strip rather than the three rows it was.
    private var contextRow: some View {
        HStack(spacing: 8) {
            if lockedProject == nil {
                Menu {
                    Button("No project") { projectID = nil }
                    if !projects.isEmpty { Divider() }
                    ForEach(projects) { project in
                        Button(project.name) { projectID = project.id }
                    }
                } label: {
                    // The model also selects the backend, so the picker offers every project.
                    // Defaults to "No project" until one is chosen.
                    Label(selected?.name ?? "No project", systemImage: "folder")
                        .font(.subheadline)
                        .lineLimit(1)
                }
            } else {
                // Scoped to this project's page — show it as context, not a picker.
                Label(selected?.name ?? "", systemImage: "folder")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            // Hydrangea (mesh work queue): shown inline only when the chat is actually going
            // somewhere other than its owner, so the common single-Mac case says nothing at all.
            if runOnMesh && meshAvailable {
                Label("Hydrangea", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.accent)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Toggle(isOn: Binding(get: { effectiveAuto }, set: { autoOverride = $0 })) {
                Label("Auto", systemImage: effectiveAuto ? "bolt.fill" : "bolt.slash")
            }
            .toggleStyle(.button)
            .tint(Palette.accent)
            .font(.caption)
            .accessibilityHint("Approve every action without asking. Questions and plan reviews still wait for you.")
            optionsMenu
        }
    }

    /// Run destination, base branch, and worktree — the settings a chat inherits from its project
    /// and almost never overrides. They were three standing rows; as a menu they cost one glyph.
    private var optionsMenu: some View {
        Menu {
            if meshAvailable {
                Picker("Run on", selection: $runOnMesh) {
                    Label("This Mac", systemImage: "desktopcomputer").tag(false)
                    Label("Hydrangea", systemImage: "antenna.radiowaves.left.and.right").tag(true)
                }
                .pickerStyle(.inline)
            }
            // Neither applies to a mesh dispatch: the accepting host uses its own defaults, so
            // offering them here would promise a base branch the chat never gets.
            if !runOnMesh {
                Section {
                    Toggle(isOn: $useWorktree) {
                        Label("Run in a worktree", systemImage: "square.stack.3d.up")
                    }
                    Button {
                        showOptions = true
                    } label: {
                        Label(
                            baseBranch.isEmpty
                                ? "Base branch…"
                                : "Base branch: \(baseBranch)",
                            systemImage: "arrow.triangle.branch")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body)
                .foregroundStyle(Palette.accent)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Chat options")
        // A text field can't live inside a menu, so the one option that needs typing gets a small
        // alert rather than reinstating a permanent row for it.
        .alert("Base branch", isPresented: $showOptions) {
            TextField(selected?.defaultBranch ?? "main", text: $baseBranch)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Use Default") { baseBranch = selected?.defaultBranch ?? "" }
            Button("Done", role: .cancel) {}
        } message: {
            Text("The branch this chat's work starts from.")
        }
    }

    // MARK: - Row 2: the field

    private var fieldRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // Attach photos/files to the opening message.
            AttachMenuButton(attachments: $attachments, overflowed: $attachmentsOverflowed)
            // Plain, borderless field — matching the open session's chat bar rather than a
            // boxed form control.
            TextField("Describe a task…", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .padding(.vertical, 3)
                .focused(focus)
            Button(action: start) {
                Image(systemName: "arrow.up.circle.fill").font(.title)
            }
            // An attachment-only opening message is allowed (a project must still be chosen).
            .disabled(!canStart)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel("Start chat")
        }
    }

    // MARK: - Row 3: how much intelligence

    /// The rail and its (static) route line — or, on a host that doesn't route, the model and
    /// effort menus it replaces. Placed last so it sits closest to the thumb: it's the control
    /// most likely to be adjusted in the moment before sending.
    ///
    /// With the rail on, the rail is the *only* control here — the route line below it is a
    /// readout, and manual model/effort selection is off. The two are alternatives, not layers.
    @ViewBuilder
    private var intelligenceRow: some View {
        if store.routesIntelligence {
            let override = composerOverride
            VStack(alignment: .leading, spacing: 2) {
                IntelligenceRail(
                    // A `/override:` directive owns the pair, so the rail parks on the stop that
                    // pair is closest to and stays put until the token is removed, as on the Mac.
                    level: Binding(
                        get: { overrideLevel ?? intelligence },
                        set: { if composerOverride == nil { intelligence = $0 } }),
                    orchestra: Binding(
                        get: { override == nil && orchestra },
                        set: { if composerOverride == nil { orchestra = $0 } }),
                    catalog: store.intelligenceCatalog,
                    enabled: store.canControl && override == nil,
                    // Always offered. Orchestra used to be gated on the project being under
                    // Nucleic Control, which meant the constellation appeared and vanished as the
                    // project picker moved — the rail changing shape under the user's thumb for a
                    // reason nothing on screen explained.
                    orchestraAvailable: store.intelligenceCatalog.orchestraAvailable,
                    composerText: draft,
                    routeDescription: routeDescription(at: previewLevel),
                    unavailableReason: !store.canControl
                        ? "This device is view-only."
                        : override.map { overrideLockReason($0) },
                    onPreviewChanged: { intelligencePreview = $0 })
                IntelligenceRouteLine(
                    level: previewLevel,
                    orchestra: orchestra && override == nil,
                    catalog: store.intelligenceCatalog,
                    model: override?.model ?? previewRoute?.model,
                    effort: override?.effort ?? previewRoute?.effort,
                    unavailableReason: override == nil && previewRoute?.isAvailable == false
                        ? "at its usage limit" : nil,
                    modelCatalog: store.modelCatalog,
                    isPending: override == nil && routePending,
                    isOverride: override != nil)
            }
        } else {
            // No routing on this host (older Mac, or the Settings toggle off) — the pair of menus
            // the rail replaces, exactly as before.
            HStack {
                ModelMenu(model: $model, catalog: store.modelCatalog, backend: nil)
                Spacer()
                EffortMenu(
                    effort: $effort, catalog: store.modelCatalog, modelSKU: model,
                    controlled: controlled)
            }
        }
    }

    /// The stop the route line describes: under the finger during a drag, else the committed one.
    private var previewLevel: Int { intelligencePreview ?? intelligence }

    private var previewRoute: WireIntelligenceCatalog.Route? { route(at: previewLevel) }

    /// The route at the committed stop, distinct from the under-finger preview. This exact pair is
    /// copied into the start request so the host cannot classify again and run something other
    /// than the model and effort named by the route line.
    private var committedRoute: WireIntelligenceCatalog.Route? { route(at: intelligence) }

    /// What a stop resolves to for this draft. The host's own answer when it can give one; the
    /// projected catalog (with the shared heuristic) only for an older host or a failed preview.
    private func route(at level: Int) -> WireIntelligenceCatalog.Route? {
        if usesHostPreview { return routePreview.route(level: level) }
        return store.intelligenceRoute(for: routingPrompt, level: level)
    }

    private var usesHostPreview: Bool {
        store.hostPreviewsIntelligence(project: selected?.id) && !routePreview.failed
    }

    /// The host hasn't answered for the draft on screen yet: the route line shows its skeleton,
    /// and Start waits, because the pair it sends must be the pair the line showed.
    private var routePending: Bool {
        usesHostPreview && !orchestra && routePreview.isPending
    }

    private func routeDescription(at level: Int) -> String? {
        let pair = composerOverride.map { (model: $0.model, effort: $0.effort) }
            ?? route(at: level).map { (model: $0.model, effort: $0.effort) }
        guard let model = pair?.model, let effort = pair?.effort else { return nil }
        return "\(store.modelCatalog.displayName(model)), "
            + "\(store.modelCatalog.effortNoun(forModel: model).lowercased()) "
            + store.modelCatalog.effortDisplayName(effort)
    }

    /// The draft as the host should see it: the `/override:` token removed, and for an
    /// attachment-only start the filenames standing in for the references the host adds to the
    /// opening prompt, so the classifier has equivalent context before launch.
    private var routingPrompt: String {
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty, !attachments.isEmpty else { return promptText }
        return "Work with the attached files: " + attachments.map(\.filename).joined(separator: ", ")
    }

    /// The message the chat opens with: the draft minus any `/override:` token.
    private var promptText: String {
        composerOverride?.promptText(in: draft) ?? draft
    }

    /// A valid `/override:<model>-<effort>` in the draft, naming a model the host offers.
    private var composerOverride: ComposerOverrideDirective? {
        ComposerOverrideDirective.parse(in: draft, catalog: store.modelCatalog)
    }

    private func overrideLockReason(_ override: ComposerOverrideDirective) -> String {
        "Locked by /override: \(store.modelCatalog.displayName(override.model)) · "
            + store.modelCatalog.effortDisplayName(override.effort).localizedCapitalized
    }

    /// The stop an overridden pair sits closest to — the exact pair if any stop resolves to it,
    /// else any stop on the same model — so the rail shows roughly where the pin lands.
    private var overrideLevel: Int? {
        guard let override = composerOverride else { return nil }
        let routes = routePreview.preview?.routes ?? store.intelligenceCatalog.routes
        return routes.first { $0.model == override.model && $0.effort == override.effort }?.level
            ?? routes.first { $0.model == override.model }?.level
            ?? intelligence
    }

    /// Everything the host preview depends on, as one `task` identity.
    private struct PreviewContext: Equatable {
        var prompt: String
        var project: ProjectID?
        var epoch: Int
        var active: Bool
    }

    private var previewContext: PreviewContext {
        PreviewContext(
            prompt: routingPrompt, project: selected?.id, epoch: catalogEpoch,
            active: store.routesIntelligence && !orchestra && composerOverride == nil)
    }

    private var orchestraActive: Bool {
        (orchestra || MobileEfforts.isOrchestra(effort)) && composerOverride == nil
    }

    private var canStart: Bool {
        guard selected != nil, store.canControl,
              !(promptText.trimmingCharacters(in: .whitespaces).isEmpty && attachments.isEmpty)
        else { return false }
        if composerOverride != nil { return true }
        guard store.routesIntelligence, !orchestra else { return true }
        return !routePending && committedRoute?.isAvailable == true
    }

    /// Start the chat. When the rail is driving, the request carries both its stop and the exact
    /// concrete pair shown on screen. The stop preserves the rail position; the pair is the launch
    /// authority, preventing a second host-side classification from contradicting the route line.
    /// A `/override:` pair is sent as a plain pin with no stop, exactly like the Mac's directive.
    private func start() {
        guard let project = selected else { return }
        let override = composerOverride
        let message = promptText
        let sentModel: String?
        let sentEffort: String?
        let sentLevel: Int?
        if let override {
            sentModel = override.model
            sentEffort = override.effort
            sentLevel = nil
        } else {
            let routed = store.routesIntelligence && !orchestra
            let route = routed ? committedRoute : nil
            guard !routed || (route?.isAvailable == true && !routePending) else { return }
            sentModel = routed ? route?.model : model
            sentEffort = orchestra
                ? store.modelCatalog.orchestraSentinelOrFallback
                : (routed ? route?.effort : effort)
            sentLevel = store.routesIntelligence ? intelligence : nil
        }

        if runOnMesh && meshAvailable {
            // Mesh dispatch: route to the best eligible host (attachments can't ride a dispatch,
            // same as a remote start).
            store.dispatchChatToMesh(
                projectID: project.id, message: message, model: sentModel,
                effort: sentEffort, auto: effectiveAuto, intelligence: sentLevel)
        } else {
            let branch = baseBranch.trimmingCharacters(in: .whitespaces)
            store.startChat(
                in: project.id, message: message, model: sentModel, effort: sentEffort,
                baseBranch: branch.isEmpty ? nil : branch,
                useWorktree: useWorktree, auto: effectiveAuto,
                attachments: attachments.wireAttachments, intelligence: sentLevel)
        }
        draft = ""
        attachments = []
        attachmentsOverflowed = false
        onStart?()
    }

    /// Sync the composer to the freshly-selected project.
    ///
    /// Only the base branch is project-derived. The rail is deliberately *not* touched here: how
    /// much capability you want is a property of the person and the moment, not of the repo, and
    /// re-seeding it per project meant the bar visibly jumped every time the picker moved — and
    /// silently downgraded a level you'd just chosen. Orchestra likewise survives the switch now
    /// that it's offered everywhere.
    private func syncToProject() {
        baseBranch = selected?.defaultBranch ?? ""
    }
}

/// The "New Chat" action of a screen that starts chats: a toolbar button — Mail's New Message, Notes'
/// New Note — in the top bar, where the HIG puts a screen's essential creation action. The system
/// lays it out in every pose (a trailing glass button on an ordinary iPhone; a vertical bar's
/// primary slot on a closed iPhone Duo), so it never has to dodge Back, the title or the tab bar.
/// Pinned and high priority, so a cramped or vertical bar folds everything else first; a `Label`, so
/// it has the title AND symbol the system needs to place it vertically. Opens the composer a host
/// (`NewChatAffordance`) presents; `project` locks it to that project (a project page).
struct NewChatToolbarItem: ToolbarContent {
    @EnvironmentObject var store: RemoteStore
    @EnvironmentObject var nav: NavigationModel
    var project: ProjectID? = nil

    /// Only when this device can control a Mac and there is a project to start a chat in; otherwise
    /// the composer it opens would be inert.
    private var canStart: Bool {
        store.canControl && (project != nil || !store.dashboard.projects.isEmpty)
    }

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryPinned) {
            Button { nav.beginNewChat(project: project) } label: {
                Label("New Chat", systemImage: "square.and.pencil")
            }
            .disabled(!canStart)
        }
        .primaryActionPriority()
    }
}

/// Hosts the glass `StartChatComposer` as a floating bar over its content, revealed by a screen's
/// `NewChatToolbarItem` (or ⌘N) — the same entry box the open session carries, not a full modal
/// pane. The compact shell hosts it once over the whole tab view; in the split, Home, the Projects
/// list and a project page (which scopes it to `project`) each host their own.
struct NewChatAffordance: ViewModifier {
    @EnvironmentObject var store: RemoteStore
    /// Scopes the composer to one project (project page); nil offers the picker (Home, Sessions,
    /// Projects).
    var project: WireProject? = nil
    /// Owned by the caller so it can also open the composer programmatically (⌘N, the sidebar's
    /// New Chat, a page's toolbar button).
    @Binding var isPresented: Bool
    /// Whether this instance hosts anything at all. A disabled instance presents no composer, but
    /// stays in the hierarchy — so a page keeps the same structure (and identity) in every
    /// navigation shell, and a fold / unfold never swaps its content. Exactly one host is enabled
    /// at a time (the compact shell's, or the page's).
    var enabled: Bool = true
    /// Prompt text and its focus live here so the scrim tap and auto-focus can coordinate with the
    /// composer (whether it's empty, whether the keyboard is up).
    @State private var draft = ""
    @FocusState private var draftFocused: Bool

    private var isEmpty: Bool { draft.trimmingCharacters(in: .whitespaces).isEmpty }

    func body(content: Content) -> some View {
        content
            // The composer itself, floating up from the bottom over a light scrim — no modal pane,
            // no nav chrome, just the entry box.
            .overlay {
                if enabled && isPresented {
                    ZStack(alignment: .bottom) {
                        Rectangle()
                            .fill(.black.opacity(0.2))
                            .ignoresSafeArea()
                            .transition(.opacity)
                            // Tapping away drops the keyboard; with nothing typed there's nothing to
                            // keep the bar around for, so close it too. A draft in progress stays
                            // open (keyboard down) so a stray tap doesn't discard it — a second tap
                            // (keyboard already down) then closes it.
                            .onTapGesture {
                                if draftFocused {
                                    draftFocused = false
                                    if isEmpty { isPresented = false }
                                } else {
                                    isPresented = false
                                }
                            }
                        StartChatComposer(draft: $draft, focus: $draftFocused,
                                          onStart: { isPresented = false }, lockedProject: project)
                            // Taps on the bar's own empty spots (rounded corners, gaps between
                            // controls) must not fall through to the scrim and close it — only taps
                            // outside the bar dismiss. A clear tap-catcher sized to the bar absorbs
                            // them; the controls, in front, still handle their own taps.
                            .background(Color.clear.contentShape(Rectangle()).onTapGesture {})
                            // Capped so it stays a bar, not a ribbon, on a wide window.
                            .frame(maxWidth: ReadableWidth.composer)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            // A deliberate swipe down dismisses the bar (drops the keyboard first),
                            // the gestural twin of tapping the scrim. minimumDistance keeps taps on
                            // the field / menus / send button working; the vertical-dominant check
                            // ignores horizontal drags (e.g. moving the text cursor).
                            .gesture(
                                DragGesture(minimumDistance: 20)
                                    .onEnded { value in
                                        if value.translation.height > 60,
                                           value.translation.height > abs(value.translation.width) {
                                            draftFocused = false
                                            isPresented = false
                                        }
                                    }
                            )
                    }
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.86), value: isPresented)
            // A host that mounts with the composer already open (a fold / unfold moved it to the
            // other shell) restores the saved prompt and focus, exactly as an ordinary open does —
            // `onChange` alone never fires for a value that was already true.
            .onAppear {
                guard enabled, isPresented else { return }
                draft = store.newChatDraft(project?.id)
                draftFocused = true
            }
            .onChange(of: isPresented) { _, open in
                guard enabled else { return }
                if open {
                    // Restore any unsent prompt — the composer keeps what was typed until it's sent
                    // or cleared, so dismissing the bar (or backgrounding/locking the phone) never
                    // discards it.
                    draft = store.newChatDraft(project?.id)
                    // Focus in the same turn the bar is presented so the keyboard rises immediately,
                    // riding up together with the bar (both animate from the bottom edge at t=0)
                    // instead of waiting for the spring to settle first — no perceptible delay
                    // between the composer appearing and the keyboard opening.
                    draftFocused = true
                } else {
                    draftFocused = false
                }
            }
            // Durably save the prompt (cleared once the field empties, e.g. on send) so it survives
            // dismissal and leaving the app — see `RemoteStore.setNewChatDraft`.
            .onChange(of: draft) { _, text in
                guard enabled else { return }
                store.setNewChatDraft(project?.id, text)
            }
    }
}

extension View {
    /// Host the new-chat composer over this view (glass bar over a scrim). See `NewChatAffordance`.
    /// `enabled: false` turns the host off (no composer) WITHOUT removing it from the hierarchy — the
    /// compact shell hosts the one composer over its tab view, so the per-page hosts (Home, Projects,
    /// a project page) are enabled only in the split. The modifier is always applied, so a page's
    /// view identity does not change when a fold / unfold flips `enabled`.
    func newChatAffordance(project: WireProject? = nil, isPresented: Binding<Bool>,
                           enabled: Bool = true) -> some View {
        modifier(NewChatAffordance(project: project, isPresented: isPresented, enabled: enabled))
    }
}

/// A compact peek at open ideas with inline capture; the full inbox is the To-Dos tab.
struct QuickTodos: View {
    @EnvironmentObject var store: RemoteStore
    @State private var draft = ""

    private var open: [WireTodo] { store.dashboard.todos.filter { $0.status == .open } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("To-dos").font(.headline)
                Spacer()
                if !open.isEmpty { Text("\(open.count)").foregroundStyle(.secondary) }
            }
            HStack {
                TextField("Capture an idea…", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(capture)
                Button(action: capture) { Image(systemName: "plus.circle.fill").font(.title3) }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || !store.canControl)
            }
            ForEach(open.prefix(3)) { todo in
                HStack(spacing: 10) {
                    Button { store.completeTodo(todo.id) } label: {
                        Image(systemName: "circle").foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                    Text(todo.summary?.isEmpty == false ? todo.summary! : todo.text)
                        .font(.subheadline).lineLimit(1)
                    if let triage = todo.triage { TriageBadge(rawLevel: triage) }
                    Spacer()
                    if let name = todo.projectName {
                        Text(name).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
    }

    private func capture() {
        store.captureTodo(draft, projectID: nil)
        draft = ""
    }
}
