import SwiftUI
import NucleicCore

/// The "start a new chat" composer: pick a project (with its model, effort, auto/ship,
/// and base branch/worktree), type the first message, and start a chat. Shared by two
/// hosts — pinned inline at the bottom of the home dashboard, and floated over the
/// window as the ⌘N / ⌘⇧N quick-launch panel (`NewChatComposerOverlay`). Both drive the same
/// state and `start()`, so the two presentations can't drift.
struct NewChatComposer: View {
    @Environment(AppStore.self) private var store
    /// Persisted so the composer reopens on the last project you picked — shared by the
    /// home bar and the floating panel so they agree on the selection.
    @AppStorage("nucleic.home.lastProjectID") private var lastProjectID = ""
    @AppStorage(SubmitKeyMode.storageKey) private var submitKeyRaw = SubmitKeyMode.modifierSends.rawValue
    /// Drives the composer's accent: lavender for a Nucleic Control project, matching how
    /// that project's own session is themed (read straight from the same setting `RootView` uses).
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue
    /// Intelligence routing (the slider): on by default; the Settings toggle restores the
    /// manual Model + Effort menus. The routed model/effort subtext provides its own manual
    /// picker while leaving the slider visible.
    @AppStorage(ModelCatalog.intelligenceSliderEnabledKey) private var intelligenceSliderEnabled = true
    /// Provider pin for the router ("" = any connected provider).
    @AppStorage(ModelCatalog.intelligencePinnedProviderKey) private var pinnedProviderRaw = ""

    /// The first-message draft. The home bar binds this to `store.homeDraft` (persists across
    /// navigation); the floating panel binds a transient local draft that clears on dismiss.
    @Binding var draft: String
    /// Floated over the window (⌘N / ⌘⇧N) rather than pinned inline: adds a titled header with a
    /// Cancel action, sizes to a fixed panel width, and dismisses itself once a chat starts.
    var floating = false
    /// When floating, whether starting the chat leaves the user on their current view (⌘N)
    /// rather than jumping to the new session (⌘⇧N). Ignored for the inline home bar.
    var background = false
    /// Seed the composer straight into ephemeral (Scratch) chat mode — set by the "New Scratch
    /// Chat" command. Applied once on appear so the user can still toggle it off.
    var initialEphemeral = false
    /// Floor under the text entry's height. The home dashboard opens its composer several lines
    /// tall so the page reads as "start a chat here" rather than as a dashboard that happens to
    /// carry an input bar; everywhere else leaves it at `ChatInputField.restingHeight`. The field
    /// still grows past this with the text.
    var minEntryHeight: CGFloat = 0
    /// Ceiling on the text entry's height, set by the floating panel so the whole card always
    /// fits the pane it overlays (see `NewChatComposerOverlay`); past it the field scrolls
    /// internally. `nil` (inline hosts) leaves the coordinator's half-window cap as the only
    /// ceiling.
    var maxEntryHeight: CGFloat?
    /// Programmatic draft/attachment/routing state (currently the signed problem-report deep
    /// link). Applied exactly once and kept separate from the ordinary global composer defaults.
    var initialSeed: NewChatComposerSeed? = nil

    @State private var composerHeight = ChatInputField.restingHeight
    /// Measured height of the send/stash action column. Below this height the field's own frame
    /// (with its padding) would be shorter than the column, so the row switches to top alignment —
    /// otherwise bottom alignment would push the column's top above the field's, overflowing the
    /// send button above the text entry (see the `HStack` this feeds below).
    @State private var composerActionColumnHeight: CGFloat = 0
    /// Files/images staged in the composer (attach button, paste, or drag) to send with the
    /// first message of the new chat; materialized into its worktree once it's created.
    @State private var attachments: [ComposerAttachment] = []
    /// True while a file/image drag hovers the composer, to light up the drop zone.
    @State private var composerDropTargeted = false
    @State private var showingAddProject = false
    @State private var modelOverride: String?
    @State private var effortOverride: String?
    /// A deliberate pick made from the routed model/effort subtext. Kept separate from the
    /// legacy overrides above because those switch the composer to the standalone menus;
    /// these values leave the Intelligence rail visible at their closest matching detent.
    @State private var routedManualModel: String?
    @State private var routedManualEffort: String?
    /// The rail setting that was visible before typed override syntax took control. Removing the
    /// token restores it, so trying an override never silently changes automatic routing policy.
    @State private var preComposerOverrideIntelligenceLevel: IntelligenceLevel?
    @State private var branches: [String] = []
    @State private var selectedBranch: String?
    /// Whether the chat cuts its own worktree: a plain on/off that applies to one chat only.
    /// Deliberately *not* persisted — turning it off for one chat must not leave every later new
    /// chat running unisolated in the main checkout. Every composer opens with it on, and a send
    /// turns it back on (the floating panel and background sends keep this composer alive).
    /// A stash pull can still restore an off setting for the prompt it brings back.
    @State private var worktreeEnabled = true
    /// Hydrangea (mesh work queue): run the new chat Here (false) or on Hydrangea (true) — auto-routed
    /// to the best eligible host on the mesh *other than this Mac*, and kept on the optimal host
    /// between turns. The control is shown whenever the user has a session-owning host paired, and
    /// Hydrangea is only *selectable* while one is actually free. It can still be true with none
    /// free — the last host went away after the pick — and then the dispatch parks and starts
    /// itself when one reappears rather than silently falling back to this Mac.
    @State private var runOnMesh = false
    /// For a project owned by a peer, run explicitly on this Mac. Kept separate from
    /// `runOnMesh`: a remote selection has three destinations (owner, Here, Hydrangea), while a
    /// local project still has the original two. Ignored whenever the selected project is local.
    @State private var runRemoteProjectHere = false
    /// Chat mode: when on, this composer starts an ephemeral, out-of-project (Scratch) chat instead
    /// of a project chat — the project/branch/worktree/ship/attach affordances are hidden and the
    /// chat opens in its own popup window. Toggled by the "Ephemeral" button.
    @State private var ephemeralMode = false
    /// nil until the user explicitly toggles, so the button reflects the app default.
    @State private var autoOverride: Bool?
    @State private var shipOverride: Bool?
    /// Fast mode for the chat about to be started. Per-chat, never sticky: it costs extra, so the next
    /// chat starts at standard speed unless asked.
    @State private var fastMode = false
    /// False until the composer's initial async state (project resolution, branch load) has
    /// settled, so the rows lay out in their final positions on open instead of animating in
    /// from a looser spacing and snapping into place. Flipped true after the first load so
    /// genuine interactions afterward (e.g. the Ship toggle) still animate.
    @State private var layoutAnimationsEnabled = false
    /// The Intelligence slider's level for the chat about to start (seeded from the Settings
    /// default; per-composer state like `modelOverride`).
    @State private var intelligenceLevel = ModelCatalog.storedDefaultIntelligenceLevel
    /// The detent currently under the pointer. Routing text follows this before the level binding
    /// commits on release, matching the slider's immediate visual and haptic feedback.
    @State private var intelligenceLevelPreview: IntelligenceLevel?
    /// Live Orchestra preview from the slider while its binding is intentionally uncommitted.
    /// The composer glow and routed subtext follow it before release.
    @State private var orchestraPreviewActive: Bool?
    /// Classifies the draft's purpose as the user types (debounced), so routing is already
    /// resolved by send time. Created on appear — it captures the store's provider.
    @State private var purposeService: PromptPurposeService?
    /// A trusted seed can bypass classification for the lifetime of this composer. It survives
    /// the floating panel's accidental-dismiss holdover along with the seeded draft.
    @State private var activePurposeOverride: PromptPurpose? = nil
    /// A seeded Intelligence level turns routing on for this composer even when the global rail
    /// preference is off. The user can still move the visible rail after opening the link.
    @State private var routingOverrideActive = false
    @State private var initialSeedApplied = false
    /// A trusted seed can request one automatic submission. The request remains pending until
    /// the selected project and model route are available, but must never submit twice as those
    /// values settle.
    @State private var automaticSeedSubmissionStarted = false
    /// One regex pass per distinct draft, shared by every derived routing/styling accessor in a
    /// body evaluation. The reference box is unobserved; its mutation is only memoization.
    @State private var modelOverrideCache = ComposerModelOverrideCache()

    /// Width reserved for the send button, so the bottom controls row can be
    /// inset to line up with the text field's trailing edge.
    private let sendButtonWidth: CGFloat = 28

    /// The floating panel's card width.
    static let floatingWidth: CGFloat = 720

    /// The text entry's laid-out height: the fitted height (floored for the home hero
    /// presentation), clamped to the floating stage's ceiling when one is set — the field
    /// scrolls internally past it.
    private var entryFrameHeight: CGFloat {
        let fitted = max(composerHeight, minEntryHeight)
        guard let maxEntryHeight else { return fitted }
        return min(fitted, maxEntryHeight)
    }

    private var submitMode: SubmitKeyMode { SubmitKeyMode(rawValue: submitKeyRaw) ?? .modifierSends }

    var body: some View {
        content
            // Hold animations off while the composer's opening state settles (see
            // `layoutAnimationsEnabled`); a value-based `.animation` lower in the tree would
            // otherwise re-animate that first settle, so it's gated on the same flag.
            .transaction { if !layoutAnimationsEnabled { $0.animation = nil } }
            .task(id: selectedSummary?.id) {
                await loadBranches()
                layoutAnimationsEnabled = true
            }
            // Classify-as-you-type: the id-keyed task auto-cancels while typing, then runs after
            // 700 ms of quiet. The service filters punctuation/typo-sized edits after a
            // verdict, avoiding repeated AFM/escalation work on changes that cannot affect routing.
            .task(id: purposeClassificationTaskID) {
                let prompt = routingPrompt
                guard intelligenceRoutingActive, !orchestraSelected,
                      !hasRoutedManualSelection,
                      let purposeService,
                      purposeService.prepareDraftChange(prompt)
                else { return }
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled else { return }
                // The cloud classification lane only runs on a provider this Mac is signed in to,
                // and which SKU it picks depends on which. Refreshed here rather than at mount, so
                // a login (or logout) since then applies to the very next classification.
                purposeService.connectedProviders = store.connectedProviders
                await purposeService.draftChanged(prompt)
            }
            .onChange(of: composerModelOverride?.selection) { old, selection in
                intelligenceLevelPreview = nil
                orchestraPreviewActive = nil
                if let selection {
                    if old == nil { preComposerOverrideIntelligenceLevel = intelligenceLevel }
                    intelligenceLevel = closestIntelligenceLevel(
                        toModel: selection.model, effort: selection.effort)
                } else if old != nil, let previous = preComposerOverrideIntelligenceLevel {
                    intelligenceLevel = previous
                    preComposerOverrideIntelligenceLevel = nil
                }
            }
            .onChange(of: purposeService?.verdict?.purpose) { _, _ in
                guard let selection = composerModelOverride?.selection else { return }
                intelligenceLevel = closestIntelligenceLevel(
                    toModel: selection.model, effort: selection.effort)
            }
            .onChange(of: orchestraSelected) { _, selected in
                intelligenceLevelPreview = nil
                orchestraPreviewActive = nil
                if selected {
                    clearRoutedManualSelection()
                    intelligenceLevel = .max
                }
            }
            // Mirror the floating panel's contents into the holdover on every edit, so a
            // dismissal from the overlay around this view (the veil click, the cancel-action
            // button — neither of which can reach these attachments) still has something to hold.
            .onChange(of: draft) { _, text in
                guard floating else { return }
                NewChatComposerHoldover.shared.update(
                    text: text, attachments: attachments,
                    purposeOverride: activePurposeOverride,
                    intelligenceLevelOverride: routingOverrideActive ? intelligenceLevel : nil)
            }
            .onChange(of: attachments) { _, staged in
                guard floating else { return }
                NewChatComposerHoldover.shared.update(
                    text: draft, attachments: staged,
                    purposeOverride: activePurposeOverride,
                    intelligenceLevelOverride: routingOverrideActive ? intelligenceLevel : nil)
            }
            .onChange(of: intelligenceLevel) { _, level in
                guard floating, routingOverrideActive else { return }
                NewChatComposerHoldover.shared.update(
                    text: draft, attachments: attachments,
                    purposeOverride: activePurposeOverride,
                    intelligenceLevelOverride: level)
            }
            .onAppear {
                var resolvedPurposeOverride = activePurposeOverride
                if !initialSeedApplied {
                    if let initialSeed {
                        // An explicit deep link always wins over an unrelated draft held from an
                        // earlier panel. Its report must never be silently mixed into that prompt.
                        NewChatComposerHoldover.shared.clear()
                        draft = initialSeed.prompt
                        attachments = initialSeed.attachments.map { ComposerAttachment.fromPending($0) }
                        activePurposeOverride = initialSeed.purposeOverride
                        resolvedPurposeOverride = initialSeed.purposeOverride
                        if let level = initialSeed.intelligenceLevelOverride {
                            intelligenceLevel = level
                            routingOverrideActive = true
                        }
                    // Reopened within the grace period after an accidental click-out or Escape:
                    // restore the words, attachment chips, and any trusted routing seed together.
                    } else if floating, let held = NewChatComposerHoldover.shared.resume() {
                        draft = held.text
                        attachments = held.attachments
                        activePurposeOverride = held.purposeOverride
                        resolvedPurposeOverride = held.purposeOverride
                        if let level = held.intelligenceLevelOverride {
                            intelligenceLevel = level
                            routingOverrideActive = true
                        }
                    }
                    initialSeedApplied = true
                }
                if initialEphemeral { ephemeralMode = true }
                if orchestraSelected { intelligenceLevel = .max }
                if purposeService == nil {
                    purposeService = PromptPurposeService(
                        intelligence: store.intelligence,
                        purposeOverride: resolvedPurposeOverride)
                }
                if floating {
                    NewChatComposerHoldover.shared.update(
                        text: draft, attachments: attachments,
                        purposeOverride: activePurposeOverride,
                        intelligenceLevelOverride: routingOverrideActive ? intelligenceLevel : nil)
                }
                // Keep the router's connected-provider view fresh (a login since launch
                // should widen routing without a relaunch).
                Task { await store.refreshConnectedProviders() }
                scheduleAutomaticSeedSubmissionIfReady()
            }
            .onChange(of: canStart) { _, _ in scheduleAutomaticSeedSubmissionIfReady() }
            .sheet(isPresented: $showingAddProject) { AddProjectSheet() }
    }

    @ViewBuilder
    private var content: some View {
        if floating {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("New chat").font(.headline)
                    Spacer()
                    // Provider service status (Claude / OpenAI / xAI) — a glanceable health pill,
                    // expanding to the current incidents on click/hover. Sits in the header, having
                    // traded places with the Ephemeral/Cancel cluster now on the project row below.
                    StatusFeedIndicator(palette: composerPalette)
                }
                composerCore
            }
            // Bottom trimmed below the other three, as in the in-session composer: the card ends
            // in the mode/model row's caption line, whose descender space already reads as
            // padding, so a matching inset there left the card bottom-heavy.
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 14)
            .frame(width: Self.floatingWidth)
            // The destination selector replaced the Cancel button on the project row, so carry
            // Cancel's Escape-to-dismiss here (clicking outside the panel also dismisses — see
            // NewChatComposerOverlay).
            .onExitCommand { closeFloatingPanel() }
        } else {
            composerCore.padding(12)
        }
    }

    /// Chat-mode toggle: flip the composer between a project chat and an ephemeral,
    /// out-of-project (Scratch) chat. In chat mode the project/branch/worktree/ship/attach
    /// affordances below are hidden and the chat opens in its own popup window.
    private var ephemeralToggle: some View {
        Toggle(isOn: $ephemeralMode) {
            Label("Ephemeral", systemImage: "bolt")
        }
        .toggleStyle(.button)
        .tint(ephemeralMode ? composerPalette.accent : nil)
        .fixedSize()
        .help(ephemeralMode
            ? "Chat mode: starts a throwaway, out-of-project chat in a scratch workspace (its own window). Click to return to a project chat."
            : "Start a throwaway, out-of-project chat in a scratch workspace instead of a project.")
    }

    /// Destination selector. A local project offers Here/Hydrangea. A peer-owned project offers
    /// On <host>/Here/Hydrangea: the owner remains the default, Here asks it to resolve or clone the
    /// repository on this Mac, and Hydrangea auto-routes away from the owner.
    ///
    /// Two gates, deliberately distinct:
    ///
    /// - **Whether the control exists** — `showsMeshSelector`, i.e. whether the user has any paired
    ///   peer *capable* of owning sessions. A lone Mac (or a mesh of nothing but iPhones) has no
    ///   destination to choose between, so the composer stays uncluttered and shows nothing.
    /// - **Whether Hydrangea can be picked** — `meshDispatchLandsNow`. Peers that are joined but
    ///   not available right now keep the control visible with the Hydrangea row greyed out, so the
    ///   mesh is legible ("that exists, it's just busy/offline") without offering a choice that
    ///   wouldn't start anything.
    ///
    /// Rendered inline on the project row for the pinned home bar, and on the row's trailing edge
    /// (in place of the old Cancel button) for the floating panel.
    @ViewBuilder
    private var destinationMenu: some View {
        if showsMeshSelector {
            Menu {
                // Buttons rather than a Picker: only a Button reliably renders as disabled inside a
                // menu, and the greyed-out Hydrangea row is the whole point when no host is free.
                Button {
                    runOnMesh = false
                    runRemoteProjectHere = false
                } label: {
                    if runOnMesh || runsRemoteProjectHere {
                        Text(localDestinationLabel)
                    } else {
                        Label(localDestinationLabel, systemImage: "checkmark")
                    }
                }
                if isRemoteProject {
                    Button {
                        runOnMesh = false
                        runRemoteProjectHere = true
                    } label: {
                        if runsRemoteProjectHere {
                            Label("Here", systemImage: "checkmark")
                        } else {
                            Text("Here")
                        }
                    }
                    .disabled(!remoteProjectHereAvailable)
                }
                Button {
                    runRemoteProjectHere = false
                    runOnMesh = true
                } label: {
                    if runOnMesh { Label("Hydrangea", systemImage: "checkmark") } else { Text("Hydrangea") }
                }
                .disabled(!meshDispatchSelectable)
                // Say why it's greyed out; an unexplained disabled row reads as a bug. And when it
                // *is* selectable but the best host has to acquire the project first, say so — that
                // dispatch materializes or clones before it starts, and a silent wait reads as a
                // hang. The unavailable reasons are deliberately not collapsed into one line:
                // three of them stay true however many hosts come online, so "no host is free"
                // would send the user off to boot another Mac that cannot help either (§8).
                if let note = destinationNote {
                    Divider()
                    Text(note)
                }
                // Whether the host Hydrangea would pick has room for the VMs this project has
                // been using, so a chat that is about to queue for a VM slot is not a surprise.
                if meshDispatchLandsNow, let summary = selectedSummary,
                   let vmNote = store.meshDispatchEnvironmentNote(for: summary) {
                    if destinationNote == nil { Divider() }
                    Text(vmNote)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: runOnMesh
                        ? "circle.dotted.and.circle"
                        : (runsRemoteProjectHere || !isRemoteProject
                            ? LocalMachine.symbolName : "globe"))
                    Text(selectedDestinationLabel)
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(destinationHelp)
        }
    }

    /// The one-line note under the destination menu: what a Hydrangea dispatch would have to do
    /// before it could start, or the honest reason it can't. `nil` for the ordinary case — a host
    /// already holds the project, so there is nothing to warn about.
    ///
    /// The unavailable spellings are frozen by §8 and each says something different: several are
    /// facts about the *project* that another Mac would not fix, and the Hydrangea ones (decrypt,
    /// identity, not ready) each name a different thing to fix, so collapsing any of them into the
    /// "no host is free" line would be actively misleading (MATERIALIZATION §4.6).
    private var destinationNote: String? {
        Self.destinationNoteText(for: destinationOutlook)
    }

    /// Pure copy for ``destinationNote``, factored out so the frozen §8 reason strings are
    /// pinnable straight from a `MeshDispatchOutlook` in tests without constructing the view.
    static func destinationNoteText(for outlook: MeshDispatchOutlook) -> String? {
        switch outlook {
        case .holder, .unattributed:
            return nil
        case .materializer(let host):
            return "The first run will materialize this project on \(host)."
        case .cloner(let host, let blocker):
            // A clone is the last resort, so say what kept Hydrangea from rebuilding it.
            guard let because = blocker.flatMap(hydrangeaBlockerClause) else {
                return "\(host) will clone this repository first."
            }
            return "\(host) will clone this repository first — \(because)."
        case .unavailable(.noDurableProjectState):
            return "This project has no complete Hydrangea snapshot yet."
        case .unavailable(.noDecryptingHost):
            return "No free mesh host can decrypt this project yet."
        case .unavailable(.identityConflict(let host)):
            return "A project on \(host) conflicts with this one's identity, so Hydrangea can't set it up there."
        case .unavailable(.hydrangeaNotReady(let host)):
            return "Hydrangea isn't ready to set up projects on \(host) yet."
        case .unavailable(.unenrolledWithoutClone):
            return "This project isn't enrolled in Hydrangea, and has no remote to clone from."
        case .unavailable(.projectContentPolicyExcluded):
            return "Hydrangea doesn't send this project's contents yet."
        case .unavailable(.captureBudgetExceeded):
            return "This project’s Git history is too large to shard safely, and it has no publishable origin to clone."
        case .unavailable(.noFreeHost):
            return "No host on your mesh is free right now."
        }
    }

    /// Why Hydrangea couldn't rebuild a project the dispatch will clone instead, as the clause after
    /// "<host> will clone this repository first —". `nil` for a reason that never blocks a clone.
    static func hydrangeaBlockerClause(_ reason: MeshDispatchUnavailableReason) -> String? {
        switch reason {
        case .noDurableProjectState: return "there's no complete Hydrangea snapshot of it yet"
        case .noDecryptingHost: return "no free host can decrypt its Hydrangea copy yet"
        case .identityConflict(let host):
            return "a project on \(host) conflicts with this one's identity"
        case .hydrangeaNotReady(let host): return "Hydrangea isn't ready on \(host) yet"
        case .unenrolledWithoutClone: return "it isn't enrolled in Hydrangea"
        case .projectContentPolicyExcluded: return "Hydrangea doesn't send its contents"
        case .captureBudgetExceeded: return "its Git history is too large to shard safely"
        case .noFreeHost: return nil
        }
    }

    /// Tooltip for ``destinationMenu``. Distinct states, because "Hydrangea is greyed out",
    /// "Hydrangea is picked but nothing is free any more" and "it will land, on a host that has to
    /// materialize or clone the project first" all mean different things to the user.
    private var destinationHelp: String {
        if runsRemoteProjectHere {
            return "Where the new chat runs: Here (this Mac). \(localDestinationLabel) resolves or clones the repository here before the chat starts."
        }
        // For a peer Mac's project the named machine is the owner, and Hydrangea means "on the
        // mesh, but not there" — the owner does the routing, since it's the one with the repo.
        let home = isRemoteProject
            ? (selectedSummary?.hostLabel ?? "that Mac")
            : "Here (this Mac)"
        if runOnMesh && !meshDispatchLandsNow {
            return "Where the new chat runs: Hydrangea. No host is free right now, so the chat waits in the queue and starts as soon as one is."
        }
        if !meshDispatchSelectable, let note = destinationNote {
            // The row is greyed out, so the tooltip carries the same §8 reason the menu shows —
            // never the generic outage line, which would be a lie for four of the five reasons.
            return "Where the new chat runs: \(home). Hydrangea is unavailable — \(note.prefix(1).lowercased())\(note.dropFirst())"
        }
        if case .materializer(let host) = destinationOutlook {
            return "Where the new chat runs: \(home), or Hydrangea — no host holds this project yet, so \(host) materializes it from Hydrangea before the chat starts."
        }
        if case .cloner(let host, let blocker) = destinationOutlook {
            let because = blocker.flatMap(Self.hydrangeaBlockerClause).map { " (\($0))" } ?? ""
            return "Where the new chat runs: \(home), or Hydrangea — Hydrangea can't rebuild this project on any free host\(because), so \(host) clones it before the chat starts."
        }
        let alternatives = isRemoteProject ? "Here, or Hydrangea" : "Hydrangea"
        return "Where the new chat runs: \(home), \(alternatives) — Hydrangea auto-routes to the best other host and moves between hosts as availability changes."
    }

    /// The composer proper — the project/branch row, the text field with its send button,
    /// and the mode/model/effort row. Identical in both presentations.
    private var composerCore: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                // In the floating presentation the Ephemeral toggle lives on the project row's
                // trailing edge next to Cancel; inline (non-floating) it leads this controls row.
                if !floating { ephemeralToggle }
                if !ephemeralMode {
                    Menu {
                        // One picker across the mesh (mesh session sync): local and peer-Mac
                        // projects interleave name-sorted, a globe marking the remote ones —
                        // matching the sidebar exactly.
                        ForEach(store.sidebarProjects, id: \.rowID) { project in
                            Button {
                                lastProjectID = project.id.rawValue
                            } label: {
                                if project.isRemote {
                                    Label(project.name, systemImage: "globe")
                                } else {
                                    Text(project.name)
                                }
                            }
                        }
                        if !store.sidebarProjects.isEmpty { Divider() }
                        Button("New Project…", systemImage: "folder.badge.plus") {
                            showingAddProject = true
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                            // Every other label on this row is bounded by its own vocabulary, so a
                            // project name is the one thing that can push the cluster over budget.
                            // One line, truncated in the middle — the head and the tail are what
                            // tell two similarly-named repos apart.
                            Text(selectedSummary?.name ?? "Select a project")
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if isRemoteProject {
                                Image(systemName: "globe").font(.caption2).foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                    }
                    .menuStyle(.button)
                    // The button menu style draws its own disclosure chevron; we supply a
                    // custom-styled one in the label above, so hide the built-in to avoid
                    // a double chevron.
                    .menuIndicator(.hidden)
                    // Vertically fixed so the label can't wrap to a second line, but *not*
                    // horizontally: this is the row's one compressible control, so an over-budget
                    // row truncates the project name instead of shoving the whole cluster sideways.
                    .fixedSize(horizontal: false, vertical: true)
                    // nvrsion projects have no per-session base branch — every session runs on the
                    // one shared workspace — so the branch picker has nothing to control; hide it.
                    // (The Worktree toggle, hidden for the same reason, sits with Auto and Ship on
                    // the row below.) Read off the *summary*, so a peer Mac's nvrsion project hides
                    // it for the same reason its owner's composer does, and a peer Mac's ordinary
                    // project shows it.
                    if !nvrsionActive { branchMenu }
                    // The destination (Here/Hydrangea) selector sits inline here only for the
                    // pinned home bar; the floating panel renders it on the row's trailing edge in
                    // place of Cancel, so keep it off the left cluster there.
                    if !floating { destinationMenu }
                }
                Spacer()
                // Floating presentation only: the Ephemeral toggle and the destination selector
                // (which replaced the old Cancel button) live here on the project row's trailing
                // edge, having traded places with the status pill now up in the header. Inline
                // (no header) the status pill stays put at the row's trailing edge.
                if floating {
                    ephemeralToggle
                    destinationMenu
                } else {
                    // Provider service status (Claude / OpenAI / xAI) — a glanceable health pill,
                    // expanding to the current incidents on click/hover. Trailing-inset so its right
                    // edge lines up with the text field's trailing edge (matching the controls row).
                    StatusFeedIndicator(palette: composerPalette)
                }
            }
            .font(.callout)
            // Belt to the project menu's braces. An HStack of `.fixedSize()` controls can't
            // compress: it reports a width larger than the one it was offered, and a parent that
            // centers it spills the excess off BOTH edges — which is how the leading chip ended up
            // outside the card on a remote project, whose row carries a destination selector and a
            // globe the local row doesn't. Pinning the row to the offered width with leading
            // alignment keeps its left edge on the composer's whatever the labels add up to.
            .frame(maxWidth: .infinity, alignment: .leading)
            // Line the row's trailing element up with the text field's trailing edge
            // (sendButtonWidth + 8, matching the controls row below). Inline, that element is
            // the status pill, which gets an extra optical nudge left so it doesn't read as
            // hugging the right edge; floating, it's the destination selector button, which
            // should sit flush with the text entry's edge — so no nudge there.
            .padding(.trailing, sendButtonWidth + (floating ? 8 : 20))
            // Staged attachments (attach button / paste / drag), shown above the field.
            if !attachments.isEmpty {
                ComposerAttachmentBar(attachments: $attachments)
                    .padding(.trailing, sendButtonWidth + 8)
            }
            HStack(
                alignment: entryFrameHeight + 16 < composerActionColumnHeight ? .top : .bottom,
                spacing: 8
            ) {
                ChatInputField(
                    text: $draft,
                    placeholder: ephemeralMode ? "Start a scratch chat…" : "Start a new chat…",
                    submitMode: submitMode,
                    isEnabled: (ephemeralMode || selectedSummary != nil)
                        && store.dataRootReadOnlyNotice == nil,
                    height: $composerHeight, onSend: { start(background: $0) },
                    onAttach: { attachments.append(contentsOf: $0) },
                    onDropTargetedChanged: { composerDropTargeted = $0 },
                    // Overlay affordances for the floating panel: Escape closes it even while the
                    // text view is first responder (an in-window overlay has no sheet cancel
                    // action), and focus lands in the field the moment the panel opens (a sheet
                    // window used to grant that by becoming key; the overlay must ask).
                    onEscape: floating ? { closeFloatingPanel() } : nil,
                    // ⌘⌥-arrow moves the Intelligence rail from inside the field. Only offered
                    // while the rail is actually on screen; otherwise the model/effort menus
                    // are the control and the chord is left alone.
                    onIntelligenceStep: intelligenceRoutingActive && composerModelOverride == nil
                        ? { stepIntelligence($0) } : nil,
                    modelOverride: composerModelOverride,
                    autoFocus: floating)
                    .frame(height: entryFrameHeight)
                    .help(store.dataRootReadOnlyNotice ?? "")
                    .padding(8)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                    // A persistent lavender ring cues a Nucleic Control project. When Orchestra
                    // is on, its own purple glow owns the ring, so don't double it up.
                    .overlay {
                        if isControlProject && !composerOrchestraActive {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(composerPalette.accent.opacity(0.55), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    // Light up the field's border while a file/image drag hovers it.
                    .overlay {
                        if composerDropTargeted {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(composerPalette.accent, lineWidth: 2)
                                .allowsHitTesting(false)
                        }
                    }
                    .orchestraGlow(active: composerOrchestraActive)
                // Send, then the ⬇︎ that drops the prompt into the stash box a row below (on
                // the model/effort line, same column) — so it reads as falling into the box.
                VStack(spacing: 6) {
                    Button { start(background: background) } label: {
                        SubmitKeyIcon(mode: submitMode)
                    }
                    .buttonStyle(.plain)
                    .help(store.dataRootReadOnlyNotice
                        ?? (routedRouteAvailable ? submitMode.detail : routedResolution.reason))
                    .disabled(!canStart)
                    Divider()
                    PromptStashDropButton(canStash: hasStashableDraft, onStash: stashDraft)
                }
                .frame(width: sendButtonWidth)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: ComposerActionColumnHeightKey.self, value: proxy.size.height)
                    }
                }
            }
            .onPreferenceChange(ComposerActionColumnHeightKey.self) { composerActionColumnHeight = $0 }
            HStack(spacing: 8) {
                autoToggle
                // Shipping implies Auto, so the Ship toggle is only meaningful when Auto
                // is on. It slides out from behind the Auto button when Auto is enabled
                // and tucks back under it when Auto is turned off. Under nvrsion the trunk is
                // promoted at the project level, so a per-chat Merge toggle is meaningless
                // and hidden entirely.
                if effectiveAuto && !nvrsionActive && !ephemeralMode {
                    shipToggle
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                // Whether the chat gets a checkout of its own. Sits with Auto and Ship because it's
                // the same kind of control — one thing about the chat you're about to start, on or
                // off — and because the project row above has no room to spare. Hidden exactly
                // where the choice is meaningless (`branchChoiceApplies`): a scratch chat and an
                // nvrsion project don't pick their own checkout.
                if branchChoiceApplies { worktreeToggle }
                // Attach files/images. Sits with the left-hand controls (not beside the field) so
                // it never indents the composer. Enabled for a project on a peer Mac too — the
                // start verb carries the bytes and the owner materializes them into the new
                // chat's working tree, exactly as a local start does.
                ComposerAttachButton(
                    isEnabled: ephemeralMode || selectedSummary != nil
                ) { picked in
                    attachments.append(contentsOf: picked)
                }
                Spacer()
                if fastModeOffered {
                    FastModeControl(
                        presentation: fastModePresentation, accent: composerPalette.accent
                    ) { fastMode = $0 }
                }
                if intelligenceRoutingActive {
                    VStack(alignment: .leading, spacing: 1) {
                        IntelligenceSlider(
                            level: intelligenceLevelBinding,
                            orchestraTier: orchestraTierBinding,
                            enabled: routedRouteAvailable && composerModelOverride == nil,
                            orchestraAvailable: isControlProject,
                            animationsSettled: layoutAnimationsEnabled,
                            composerText: draft,
                            routeDescription: routedAccessibilityDescription,
                            routePending: routedPreviewPending,
                            unavailableReason: composerOverrideLockReason
                                ?? (routedRouteAvailable ? nil : routedResolution.reason),
                            onLevelPreviewChanged: { preview in
                                if intelligenceLevelPreview != preview {
                                    intelligenceLevelPreview = preview
                                }
                            },
                            onOrchestraPreviewChanged: { orchestraPreviewActive = $0 })
                        routedSelectionPreview
                    }
                } else {
                    modelMenu
                    effortMenu
                }
                // The stash box, in the send button's column so the ⬇︎ above drops straight
                // into it. It takes the place of this row's trailing inset rather than adding
                // height beside the text field.
                PromptStashBox(accent: composerPalette.accent, onPull: pull)
                    .frame(width: sendButtonWidth)
            }
            .animation(layoutAnimationsEnabled ? .easeInOut(duration: 0.25) : nil, value: effectiveAuto)
            .font(.callout)
        }
    }

    private func loadBranches() async {
        guard let project = selectedProject else {
            // A peer Mac's project: the owner publishes its branch list on the dashboard this Mac
            // already mirrors, so the picker fills in without a round trip.
            branches = selectedSummary?.branches ?? []
            if let current = selectedBranch, !branches.contains(current) { selectedBranch = nil }
            return
        }
        branches = await store.branches(in: project)
        if let current = selectedBranch, !branches.contains(current) { selectedBranch = nil }
    }

    /// Base branch a new chat would start from: the explicit pick, else the
    /// project's default branch.
    private var effectiveBranch: String {
        selectedBranch ?? selectedSummary?.defaultBranch ?? "main"
    }

    /// The project a new chat would start in — anywhere in the mesh (mesh session sync): the
    /// last-picked project (persisted), resolved over the unified list so a peer Mac's project
    /// is pickable exactly like a local one. A remembered pick that can't be resolved (its
    /// peer is disconnected, or the project is gone) fails CLOSED to no selection rather than
    /// silently retargeting an unrelated project — a typed prompt must never start an agent
    /// in a repo it wasn't written for. Only a fresh composer (nothing remembered) defaults
    /// to the store's current/first local project.
    private var selectedSummary: ProjectSummary? {
        guard !lastProjectID.isEmpty else { return store.currentProject.map(ProjectSummary.init) }
        return store.sidebarProjects.first { $0.id.rawValue == lastProjectID }
    }

    /// Whether the selected project lives on a peer Mac. Gates the local-only affordances
    /// (base branch, worktree toggle, attachments, ship) — the chat itself starts on the
    /// owner over the mesh.
    private var isRemoteProject: Bool { selectedSummary?.isRemote == true }

    /// The full local record behind the selection, when it lives on this Mac — branch
    /// loading, attachments, and ship act on it. `nil` for a peer Mac's project.
    private var selectedProject: Project? {
        guard let summary = selectedSummary, !summary.isRemote else { return nil }
        return store.project(summary.id)
    }

    /// Whether the destination selector is offered for the current selection: a project, and a mesh
    /// with somewhere other than the machine that owns it to run the chat. Single source of truth
    /// for the selector's presence in both presentations, and for whether the send path honours
    /// `runOnMesh`. A peer project also offers the explicit requester-targeted Here path when its
    /// owner advertises that capability, even if no abstract Hydrangea destination is available.
    private var showsMeshSelector: Bool {
        guard !ephemeralMode, let summary = selectedSummary else { return false }
        if summary.isRemote, store.canStartRemoteChatHere(in: summary) { return true }
        return store.meshDispatchOfferable(for: summary)
    }

    /// What a Hydrangea dispatch for the current selection would do right now, straight from the
    /// scorer that would route it — whether it lands, and on a host that holds the project, one
    /// that materializes it, or one that has to clone it. Drives the Hydrangea row's enabled state
    /// and everything the menu says.
    private var destinationOutlook: MeshDispatchOutlook {
        guard let summary = selectedSummary else { return .unavailable(reason: .noFreeHost) }
        return store.meshDispatchOutlook(for: summary)
    }

    /// Whether a Hydrangea dispatch would land on a *named* host immediately rather than parking in
    /// the durable queue.
    private var meshDispatchLandsNow: Bool { destinationOutlook.lands }

    /// Whether the menu's Hydrangea row may be picked. Wider than ``meshDispatchLandsNow`` by
    /// exactly the unattributed case: a peer Mac's project is routed by its owner, so this Mac
    /// cannot name the host that will take it — but it will be taken, and greying the row out would
    /// strand the user with no way to say "run this over there". A mesh whose hosts are all offline
    /// or busy keeps the control visible with the row greyed out, rather than hiding the mesh.
    private var meshDispatchSelectable: Bool {
        if case .unattributed = destinationOutlook { return true }
        return destinationOutlook.lands
    }

    /// What the selector's first option is called: this Mac for a local project, the owning Mac's
    /// own name for a peer's. The control, its position and its meaning don't change — only the
    /// name of the machine the chat would run on if you don't send it to the mesh.
    private var localDestinationLabel: String {
        guard let host = selectedSummary?.hostLabel, isRemoteProject else { return "Here" }
        return "On \(host)"
    }

    private var runsRemoteProjectHere: Bool {
        isRemoteProject && runRemoteProjectHere && !runOnMesh
    }

    private var remoteProjectHereAvailable: Bool {
        guard let summary = selectedSummary, summary.isRemote else { return false }
        return store.canStartRemoteChatHere(in: summary)
    }

    private var selectedDestinationLabel: String {
        if runOnMesh { return "Hydrangea" }
        if runsRemoteProjectHere { return "Here" }
        return localDestinationLabel
    }

    // Effective concrete values for the chat about to be started: the user's
    // override, or the app default (never shows "Default").
    private var effectiveModel: String {
        // In Orchestra the parent chat is the supervisor, so it runs the configured supervisor
        // model rather than the composer's pick (workers run the worker model). Kept in step with
        // the parent-model resolution in `AppStore.createSession`. Uses `orchestraSelected`, not
        // `isOrchestra`, to avoid recursing through this property.
        if orchestraSelected {
            return store.defaultSupervisorModel ?? ModelCatalog.fallbackSupervisorModel
        }
        return modelOverride ?? store.defaultModel ?? ModelCatalog.fallbackModel
    }
    // Clamp to what the chosen model supports, so a stored "max" can't survive onto a Codex model.
    private var effectiveEffort: String {
        let raw = ModelCatalog.clampedEffort(
            effortOverride ?? store.defaultEffort ?? ModelCatalog.fallbackEffort,
            for: effectiveModel, codexPro: store.isCodexPro)
        // Orchestra requires Nucleic Control; off-control (e.g. an override carried over when the
        // project picker changes) it falls back to its underlying level, so the menu never shows
        // it active — and a started chat never carries it — where it can't run.
        if ModelCatalog.isOrchestra(raw), !isControlProject {
            return OrchestrationMode.resolvedEffort(raw) ?? ModelCatalog.fallbackEffort
        }
        return raw
    }
    private var defaultModel: String { store.defaultModel ?? ModelCatalog.fallbackModel }
    private var defaultEffort: String { store.defaultEffort ?? ModelCatalog.fallbackEffort }

    /// Menu item: checkmark on the selected value, a "house" on the app default.
    @ViewBuilder
    private func choiceLabel(_ display: String, badge: String? = nil, isSelected: Bool, isDefault: Bool) -> some View {
        let title = Text(display)
            + (badge.map { Text(" \($0)").foregroundColor(.secondary) } ?? Text(""))
            + (isDefault ? Text("  (default)") : Text(""))
        if isSelected {
            Label { title } icon: { Image(systemName: "checkmark") }
        } else if isDefault {
            Label { title } icon: { Image(systemName: "house") }
        } else {
            title
        }
    }

    private var modelMenu: some View {
        Menu {
            // The way back to routed mode after a manual pick suspended it for this chat
            // (shown only then — in plain manual mode Settings owns the switch).
            if intelligenceSliderEnabled && manualOverrideActive {
                Button("Use Intelligence Slider", systemImage: OrchestraStyle.symbol) {
                    modelOverride = nil
                    effortOverride = nil
                }
                Divider()
            }
            // Group the SKUs by provider (Claude, GPT, Grok), set apart with a divider.
            ForEach(Array(ModelCatalog.modelGroups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                ForEach(group, id: \.self) { sku in
                    Button { modelOverride = sku } label: {
                        choiceLabel(ModelCatalog.displayName(sku),
                                    badge: ModelCatalog.contextBadge(for: sku),
                                    isSelected: sku == effectiveModel, isDefault: sku == defaultModel)
                    }
                }
            }
        } label: {
            Text("Model: \(ModelCatalog.displayName(effectiveModel))")
                + (ModelCatalog.contextBadge(for: effectiveModel).map { Text(" \($0)").foregroundColor(.secondary) } ?? Text(""))
        }
        .menuStyle(.button)
        .fixedSize()
        // Orchestra fixes the parent to the supervisor model, so the pick is inert then — disable
        // it and say why, rather than letting a change silently do nothing.
        .disabled(orchestraSelected)
        .help(orchestraSelected
            ? "Orchestra runs the supervisor model set in Settings › Agents."
            : "Model for the new chat")
    }

    /// Whether the chat about to start runs in orchestra (orchestration) mode.
    private var isOrchestra: Bool { ModelCatalog.isOrchestra(effectiveEffort) }

    private var composerOrchestraActive: Bool {
        if composerModelOverride != nil { return false }
        return orchestraPreviewActive ?? orchestraSelected
    }

    /// Whether Orchestra is the selected mode, computed *without* going through `effectiveModel`
    /// (which swaps in the supervisor model for Orchestra) so the two don't recurse. Orchestra is
    /// control-gated, so off-control it's never active — mirrors `effectiveEffort`'s demotion.
    private var orchestraSelected: Bool {
        isControlProject
            && ModelCatalog.isOrchestra(effortOverride ?? store.defaultEffort ?? ModelCatalog.fallbackEffort)
    }

    /// Bridge the Max constellation to the existing Orchestra effort sentinel. Orchestra always
    /// carries Max Intelligence; the persisted effort remains backward-compatible.
    private var orchestraTierBinding: Binding<IntelligenceOrchestraTier?> {
        Binding(
            get: {
                guard composerModelOverride == nil, orchestraSelected else { return nil }
                return .orchestra
            },
            set: { tier in
                guard composerModelOverride == nil else { return }
                if let tier {
                    clearRoutedManualSelection()
                    intelligenceLevel = tier.level
                    effortOverride = ModelCatalog.orchestraEffort
                } else if orchestraSelected {
                    effortOverride = nil
                }
            })
    }

    /// Whether the selected project is under Nucleic Control — the gate for Orchestra and the
    /// cue for the composer's lavender accent. Resolved from the summary so a Control project
    /// on a peer Mac themes and gates identically to a local one (its owner applies the same
    /// control gate when the chat actually starts).
    private var isControlProject: Bool { !ephemeralMode && selectedSummary?.isNucleicControlled == true }

    /// Whether the selected project is governed by nvrsion (shared trunk). When it is, the new
    /// chat lands on the shared trunk and merges by project-level promotion, so a per-chat Merge
    /// toggle is meaningless and hidden — mirrors the in-session composer.
    /// Read off the summary, not the local record, so a peer Mac's nvrsion project reads as
    /// nvrsion here too — and its ordinary projects keep the controls.
    private var nvrsionActive: Bool { selectedSummary?.nvrsionActive == true }

    /// The accent palette for the composer: lavender when the selected project is Nucleic
    /// Control (matching how that project's own session is themed), the app default (teal)
    /// otherwise. Recomputed as the project picker changes, so the accent tracks the selection.
    private var composerPalette: AppPalette {
        AppPalette.make(ColorVisionMode(rawValue: colorVisionRaw) ?? .standard, controlled: isControlProject)
    }

    private var effortMenu: some View {
        Menu {
            ForEach(
                ModelCatalog.efforts(for: effectiveModel, codexPro: store.isCodexPro),
                id: \.self
            ) { level in
                Button { effortOverride = level } label: {
                    choiceLabel(ModelCatalog.effortDisplayName(level),
                                isSelected: level == effectiveEffort, isDefault: level == defaultEffort)
                }
            }
            // Orchestra sits below the API levels, set apart: it isn't an effort level but an
            // orchestration mode (xhigh + standing consent to fan out to workers). It's a
            // Nucleic Control capability, so it's only selectable for a Control project — shown
            // but disabled (with the reason) otherwise so the requirement is discoverable.
            Divider()
            Button { effortOverride = ModelCatalog.orchestraEffort } label: {
                orchestraMenuItem(available: isControlProject)
            }
            .disabled(!isControlProject)
            .help(isControlProject ? ModelCatalog.orchestraBlurb : ModelCatalog.orchestraRequiresControlHelp)
        } label: {
            if isOrchestra {
                OrchestraEffortLabel()
            } else {
                Text("\(ModelCatalog.effortNoun(for: effectiveModel)): \(ModelCatalog.effortDisplayName(effectiveEffort))")
            }
        }
        .menuStyle(.button)
        .fixedSize()
        .help(isOrchestra ? ModelCatalog.orchestraBlurb : "Reasoning effort for the new chat")
    }

    /// The Orchestra row in an effort menu: a sparkles glyph (a checkmark when it's the selected
    /// mode), "Orchestra", and either the "(default)" suffix, or — when unavailable because the
    /// project isn't under Nucleic Control — a grayed "Requires Nucleic Control" note.
    @ViewBuilder
    private func orchestraMenuItem(available: Bool) -> some View {
        let selected = isOrchestra
        let isDefault = ModelCatalog.isOrchestra(defaultEffort)
        Label {
            Text("Orchestra")
                + (available
                    ? (isDefault ? Text("  (default)") : Text(""))
                    : Text("  — \(ModelCatalog.orchestraRequiresControlNote)").foregroundColor(.secondary))
        } icon: {
            Image(systemName: selected ? "checkmark" : OrchestraStyle.symbol)
        }
    }

    // MARK: - Intelligence routing

    /// Whether legacy standalone Model/Effort controls have pinned this chat, suspending the
    /// routed presentation entirely. An orchestra `effortOverride` is NOT a manual override:
    /// Orchestra lives on the slider's Max constellation and keeps routed mode active.
    private var manualOverrideActive: Bool {
        modelOverride != nil
            || (effortOverride != nil && !ModelCatalog.isOrchestra(effortOverride))
    }

    /// Whether this composer routes model/effort through the Intelligence slider.
    private var intelligenceRoutingActive: Bool {
        (intelligenceSliderEnabled || routingOverrideActive) && !manualOverrideActive
    }

    /// Manual choices made from the routed subtext keep the rail on screen. A complete pair is
    /// required so send, preview, and stash behavior can never disagree about which half is pinned.
    private var hasRoutedManualSelection: Bool {
        routedManualModel != nil && routedManualEffort != nil
    }

    /// A valid typed directive controls the same concrete pair as a routed-label manual pick, but
    /// remains separate so deleting the token restores whatever rail/manual state preceded it.
    private var composerModelOverride: ComposerModelOverride? {
        modelOverrideCache.value(in: draft, codexPro: store.isCodexPro)
    }

    private var composerOverrideLockReason: String? {
        guard let selection = composerModelOverride?.selection else { return nil }
        return "Locked by /override: \(ModelCatalog.displayName(selection.model)) · "
            + ModelCatalog.effortDisplayName(selection.effort)
    }

    /// Touching the rail means “route this level” again. The setter intentionally clears a
    /// routed manual pair even if the user lands on the detent already shown by that pair.
    private var intelligenceLevelBinding: Binding<IntelligenceLevel> {
        Binding(
            get: {
                guard let selection = composerModelOverride?.selection else {
                    return intelligenceLevel
                }
                return closestIntelligenceLevel(
                    toModel: selection.model, effort: selection.effort)
            },
            set: { next in
                guard composerModelOverride == nil else { return }
                clearRoutedManualSelection()
                intelligenceLevel = next
            })
    }

    /// Include mode in the debounce identity so returning from a manual override or Orchestra
    /// classifies an already-typed draft without requiring one more keystroke.
    private var purposeClassificationTaskID: String {
        let prompt = routingPrompt
        let overrideID = composerModelOverride.map {
            "\($0.selection.model):\($0.selection.effort)"
        } ?? "automatic"
        return "\(PromptPurposeService.normalizedHash(prompt)):"
            + "\(intelligenceRoutingActive):\(orchestraSelected):"
            + "\(hasRoutedManualSelection):\(overrideID):"
            + "\(purposeService != nil)"
    }

    /// The Settings provider selection, resolved (empty = any connected).
    private var pinnedProviders: Set<BackendID> {
        IntelligenceProviderSelection.parse(pinnedProviderRaw)
    }

    /// Backends whose provider currently reports an unresolved status incident — the router
    /// demotes (never drops) their candidates.
    private var degradedProviders: Set<BackendID> {
        store.degradedRoutingProviders
    }

    /// What the router would run right now. The pre-verdict `general` route remains an internal
    /// safe fallback; the visible preview waits for a prompt-specific classification.
    private var routedResolution: IntelligenceRouter.Resolution {
        routeResolution(for: intelligenceLevel)
    }

    /// The rail's stop as the subtext should name it: the detent under the pointer during a drag,
    /// otherwise the committed level — the same provisional-then-committed rule the routed
    /// model/effort text follows, so the two never disagree about which stop they describe.
    private var previewIntelligenceLevel: IntelligenceLevel {
        intelligenceLevelPreview ?? intelligenceLevel
    }

    /// The routed values beneath the rail follow its provisional detent during a drag, while
    /// send/availability continue to use the committed selection until release.
    private var routedPreviewResolution: IntelligenceRouter.Resolution {
        routeResolution(for: previewIntelligenceLevel)
    }

    private func routeResolution(
        for level: IntelligenceLevel
    ) -> IntelligenceRouter.Resolution {
        IntelligenceRouter.route(
            purpose: purposeService?.verdict?.purpose ?? .general,
            level: level,
            connected: store.connectedProviders,
            pinned: pinnedProviders,
            degraded: degradedProviders,
            limits: store.intelligenceRoutingLimits,
            codexPro: store.isCodexPro,
            fallback: (defaultModel, defaultEffort))
    }

    /// Whether the user has yet typed anything the router could classify. Trimmed, so a stray
    /// space doesn't count as a prompt — it matches `PromptPurposeService`, which normalizes the
    /// same draft to empty and leaves its preview state idle.
    private var draftIsBlank: Bool {
        routingPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Text used to classify the opening turn. An attachment-only start still needs a concrete,
    /// visible route before Send becomes available, so its filenames stand in for the references
    /// Core will add to the materialized prompt. Both preview and launch use this exact string.
    private var routingPrompt: String {
        let text = composerModelOverride?.promptText(in: draft) ?? draft
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !attachments.isEmpty
        else { return text }
        return "Work with the attached files: " + attachments.map(\.filename).joined(separator: ", ")
    }

    private var routedPreviewPending: Bool {
        composerModelOverride == nil
            && !orchestraSelected
            && !hasRoutedManualSelection
            && purposeService?.previewState.isPending == true
    }

    /// No draft means there is no prompt-specific decision to announce. Orchestra is already a
    /// concrete parent-model/mode choice; ordinary routing appears only after classification.
    private var routedPreviewModel: String? {
        if intelligenceLevelPreview == nil, let selection = composerModelOverride?.selection {
            return selection.model
        }
        if composerOrchestraActive {
            return store.defaultSupervisorModel ?? ModelCatalog.fallbackSupervisorModel
        }
        if intelligenceLevelPreview == nil, hasRoutedManualSelection {
            return routedManualModel
        }
        guard purposeService?.previewState == .resolved,
              purposeService?.verdict != nil
        else { return nil }
        return routedPreviewResolution.model
    }

    /// The model fast mode would apply to: the routed one once known, or the concrete pick where the
    /// rail is not driving. Nil while there is nothing to route yet.
    private var fastModeModel: String? {
        intelligenceRoutingActive ? routedPreviewModel : effectiveModel
    }

    /// Hidden for a project whose Mac would drop the request, so the control never promises a speed
    /// the chat won't get.
    private var fastModeOffered: Bool {
        guard isRemoteProject else { return true }
        return store.ownerRouter.ownerAccepts(selectedSummary?.hostID, \.fastMode)
    }

    private var effectiveFastMode: Bool { fastMode && fastModeOffered }

    private var fastModePresentation: FastModePresentation {
        FastModePresentation(
            enabled: fastMode, model: fastModeModel, orchestra: composerOrchestraActive)
    }

    private var routedPreviewEffort: String? {
        if intelligenceLevelPreview == nil, let selection = composerModelOverride?.selection {
            return selection.effort
        }
        if composerOrchestraActive { return ModelCatalog.orchestraEffort }
        if intelligenceLevelPreview == nil, hasRoutedManualSelection {
            return routedManualEffort
        }
        guard routedPreviewModel != nil else { return nil }
        return routedPreviewResolution.effort
    }

    /// ⌘⌥↑/⌘⌥→ and ⌘⌥↓/⌘⌥← from the text field, moving the rail exactly as its own arrows do
    /// (`IntelligenceRailStep` is shared, so the Max ⇄ Orchestra half-step behaves identically).
    /// Inert when the rail is disabled, matching the slider, which ignores its own keys there.
    private func stepIntelligence(_ delta: Int) {
        guard routedRouteAvailable, composerModelOverride == nil else { return }
        guard let next = IntelligenceRailStep.stepped(
            from: intelligenceLevel,
            orchestraTier: orchestraSelected ? .orchestra : nil,
            delta: delta,
            orchestraAvailable: isControlProject)
        else { return }
        if let tier = next.orchestraTier {
            orchestraTierBinding.wrappedValue = tier
        } else {
            orchestraTierBinding.wrappedValue = nil
            intelligenceLevelBinding.wrappedValue = next.level
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    /// The resolved route spoken as part of the rail's own accessibility value. The subtext below
    /// the rail already states this for sighted users; carrying it on the control means assistive
    /// tech learns what a level will run without having to navigate to a separate element.
    private var routedAccessibilityDescription: String? {
        guard let model = routedPreviewModel, let effort = routedPreviewEffort else { return nil }
        return "\(ModelCatalog.displayName(FastMode.runModel(for: model, fastMode: effectiveFastMode) ?? model)), "
            + "\(ModelCatalog.effortNoun(for: model)) "
            + ModelCatalog.effortDisplayName(effort)
    }

    /// Preserve the routed subtext's exact rendering and place a transparent menu hit target
    /// over it. The resolved words themselves become the control without acquiring button chrome,
    /// an indicator, or different spacing.
    private var routedSelectionPreview: some View {
        let model = routedPreviewModel
        let effort = routedPreviewEffort
        return IntelligenceRoutePreview(
            model: FastMode.runModel(for: model, fastMode: effectiveFastMode),
            effort: effort,
            isPending: routedPreviewPending,
            idleLevel: draftIsBlank ? previewIntelligenceLevel : nil)
            .overlay {
                if let model, let effort,
                   !routedPreviewPending,
                   !composerOrchestraActive,
                   composerModelOverride == nil
                {
                    Menu {
                        routedSelectionMenu(currentModel: model, currentEffort: effort)
                    } label: {
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Choose model and effort")
                    .help(routedSelectionHelp(model: model, effort: effort))
                }
            }
    }

    @ViewBuilder
    private func routedSelectionMenu(currentModel: String, currentEffort: String) -> some View {
        Menu("Model: \(ModelCatalog.displayName(currentModel))") {
            ForEach(Array(ModelCatalog.modelGroups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                ForEach(group, id: \.self) { sku in
                    Button {
                        applyRoutedManualSelection(model: sku, effort: currentEffort)
                    } label: {
                        choiceLabel(ModelCatalog.displayName(sku),
                                    badge: ModelCatalog.contextBadge(for: sku),
                                    isSelected: sku == currentModel,
                                    isDefault: sku == defaultModel)
                    }
                }
            }
        }

        Menu(
            "\(ModelCatalog.effortNoun(for: currentModel)): "
                + ModelCatalog.effortDisplayName(currentEffort).localizedCapitalized
        ) {
            ForEach(
                ModelCatalog.efforts(for: currentModel, codexPro: store.isCodexPro),
                id: \.self
            ) { level in
                Button {
                    applyRoutedManualSelection(model: currentModel, effort: level)
                } label: {
                    choiceLabel(
                        ModelCatalog.effortDisplayName(level),
                        isSelected: level == currentEffort,
                        isDefault: level == defaultEffort)
                }
            }
        }

        if hasRoutedManualSelection {
            Divider()
            Button("Use Automatic Routing", systemImage: OrchestraStyle.symbol) {
                clearRoutedManualSelection()
            }
        }
    }

    private func routedSelectionHelp(model: String, effort: String) -> String {
        if hasRoutedManualSelection {
            return "Manually selected \(ModelCatalog.displayName(model)) · "
                + "\(ModelCatalog.effortDisplayName(effort)). Click to choose a model or effort; "
                + "move the Intelligence rail to resume automatic routing."
        }
        let verdict = purposeService?.verdict
        return "Routed to \(ModelCatalog.displayName(model)) · "
            + "\(ModelCatalog.effortDisplayName(effort)). \(routedResolution.reason). "
            + (verdict.map {
                "Classified: \($0.purpose.displayName.lowercased()) (\($0.reason)). "
            } ?? "")
            + "Click to choose a model or effort for this chat."
    }

    private func applyRoutedManualSelection(model: String, effort: String) {
        let supportedEffort = closestSupportedEffort(to: effort, for: model)
        intelligenceLevelPreview = nil
        orchestraPreviewActive = nil
        routedManualModel = model
        routedManualEffort = supportedEffort
        intelligenceLevel = closestIntelligenceLevel(toModel: model, effort: supportedEffort)
    }

    private func clearRoutedManualSelection() {
        routedManualModel = nil
        routedManualEffort = nil
    }

    private func closestSupportedEffort(to effort: String, for model: String) -> String {
        let supported = ModelCatalog.efforts(for: model, codexPro: store.isCodexPro)
        if supported.contains(effort) { return effort }
        return supported.min {
            let lhsDistance = abs(effortRank($0) - effortRank(effort))
            let rhsDistance = abs(effortRank($1) - effortRank(effort))
            return lhsDistance == rhsDistance
                ? effortRank($0) < effortRank($1)
                : lhsDistance < rhsDistance
        } ?? ModelCatalog.clampedEffort(effort, for: model, codexPro: store.isCodexPro)
    }

    /// Find the routed detent whose concrete pair most closely represents a manual choice.
    /// Exact model matches win first; otherwise provider/capability proximity keeps the rail's
    /// position meaningful even for catalog models that do not occur in the routing matrix.
    private func closestIntelligenceLevel(toModel model: String, effort: String) -> IntelligenceLevel {
        let requestedBackend = BackendID.forModel(model)
        var closest = intelligenceLevel
        var closestScore: [Int]?

        for level in IntelligenceLevel.allCases {
            let candidate = routeResolution(for: level)
            let score = [
                candidate.model == model ? 0 : 1,
                BackendID.forModel(candidate.model) == requestedBackend ? 0 : 1,
                abs(IntelligenceRouter.costTier(of: candidate.model)
                    - IntelligenceRouter.costTier(of: model)),
                abs(effortRank(candidate.effort) - effortRank(effort)),
                abs(level.rawValue - intelligenceLevel.rawValue),
            ]
            if closestScore == nil || score.lexicographicallyPrecedes(closestScore!) {
                closest = level
                closestScore = score
            }
        }
        return closest
    }

    private func effortRank(_ effort: String) -> Int {
        switch effort {
        case "low": return 0
        case "medium": return 1
        case "high", "auto": return 2
        case "xhigh": return 3
        case "max": return 4
        case ModelCatalog.proEffort: return 5
        default: return 2
        }
    }

    /// The concrete selection currently committed on screen. This is the launch source of truth:
    /// automatic routing is startable only after the route line has resolved, and Send captures
    /// this value before clearing/dismissing the composer. It must never classify or route again
    /// after the user has seen the pair.
    private func displayedStartSelection(
        composerOverride: ComposerModelOverride.Selection? = nil
    ) -> NewChatStartSelection? {
        // A provisional drag can display a different stop from the committed binding. It is not a
        // launchable state (normally the pointer is still down anyway), which also keeps keyboard
        // submission from racing the gesture's final commit.
        guard intelligenceLevelPreview == nil, orchestraPreviewActive == nil else { return nil }
        if let composerOverride {
            return NewChatStartSelection(
                model: composerOverride.model, effort: composerOverride.effort, routing: nil)
        }
        if !orchestraSelected, let routedManualModel, let routedManualEffort {
            return NewChatStartSelection(
                model: routedManualModel, effort: routedManualEffort, routing: nil)
        }
        guard intelligenceRoutingActive, !orchestraSelected else {
            return NewChatStartSelection(
                model: effectiveModel, effort: effectiveEffort, routing: nil)
        }
        guard let service = purposeService else { return nil }
        return NewChatStartSelection.automatic(
            previewState: service.previewState,
            verdict: service.verdict,
            resolution: routedResolution)
    }

    /// Snapshot automatic-routing inputs at Send time when classification has not resolved yet.
    /// The classifier may finish after this view is dismissed, so activation must not read any
    /// later composer/provider state.
    private var pendingAutomaticSelectionRequest: NewChatAutomaticSelectionRequest? {
        guard intelligenceLevelPreview == nil, orchestraPreviewActive == nil,
              intelligenceRoutingActive, !orchestraSelected,
              composerModelOverride == nil, !hasRoutedManualSelection,
              purposeService != nil
        else { return nil }
        return NewChatAutomaticSelectionRequest(
            prompt: routingPrompt, level: intelligenceLevel,
            connected: store.connectedProviders, pinned: pinnedProviders,
            degraded: degradedProviders, limits: store.intelligenceRoutingLimits,
            codexPro: store.isCodexPro, fallbackModel: defaultModel,
            fallbackEffort: defaultEffort)
    }

    /// Auto-approve mode for the chat about to be started. Until the user toggles it, it defaults
    /// to on for a Nucleic Control project and to the app-wide setting elsewhere (matching
    /// `AppStore`'s own default for a new chat). Mirrors the in-session button.
    private var effectiveAuto: Bool { autoOverride ?? (isControlProject || store.defaultAuto) }

    private var autoToggle: some View {
        Button {
            autoOverride = !effectiveAuto
        } label: {
            Label {
                Text("Auto")
            } icon: {
                Image(systemName: effectiveAuto ? "bolt.fill" : "bolt.slash")
                    // These symbols have different intrinsic bounds. Keep their layout
                    // footprint fixed so toggling Auto cannot resize the composer row.
                    .frame(width: 16, height: 16)
            }
            .foregroundStyle(effectiveAuto ? composerPalette.accent : Color.secondary)
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .help(effectiveAuto
            ? "Auto on: the new chat approves every action without asking. Only questions and plan reviews still wait for you."
            : "Manual approvals: every gated tool in the new chat asks first.")
    }

    /// Whether autoship can be enabled for the new chat: only Nucleic Control projects may
    /// autoship (the hardened, sandboxed path). Mirrors the in-session gate.
    private var shipAvailable: Bool { selectedSummary?.isNucleicControlled == true }

    /// Autoship for the chat about to be started; defaults to the app-wide setting, but is
    /// clamped off for a non-Control project so the UI never promises a merge Core won't run.
    private var effectiveShip: Bool { (shipOverride ?? store.defaultAutoShip) && shipAvailable }

    private var shipToggle: some View {
        Button {
            guard shipAvailable else { return }
            shipOverride = !effectiveShip
        } label: {
            Label {
                Text("Ship")
            } icon: {
                Image(systemName: effectiveShip ? "shippingbox.fill" : "shippingbox")
                    // Filled and unfilled variants report slightly different bounds.
                    // A stable footprint prevents the bordered button and bar from jumping.
                    .frame(width: 16, height: 16)
            }
            .foregroundStyle(effectiveShip ? composerPalette.accent : Color.secondary)
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .disabled(!shipAvailable)
        .help(shipAvailable
            ? (effectiveShip
                ? "Autoship on: when the new chat's agent finishes, squash-merge its branch into the destination branch via the merge queue (keeps Auto on)."
                : "Autoship off: finished work waits for a manual merge.")
            : "Autoship requires Nucleic Control — clone or move this project under Nucleic Control to enable it.")
        // macOS suppresses .help tooltips on disabled controls, so overlay an enabled,
        // transparent hit area to carry the explanation when Merge is grayed out off-control.
        .overlay {
            if !shipAvailable {
                Color.clear
                    .contentShape(Rectangle())
                    .help("Autoship/automerge is only available for Nucleic Control projects — clone or move this project under Nucleic Control to enable it.")
            }
        }
    }

    private var branchMenu: some View {
        Menu {
            ForEach(branches, id: \.self) { name in
                Button { selectedBranch = name } label: {
                    choiceLabel(name, isSelected: name == effectiveBranch,
                                isDefault: name == selectedProject?.defaultBranch.value)
                }
            }
        } label: {
            // Mirror the project selector to its left (icon + name + chevron) so the
            // two read as the same control; a plain Text label rendered as a near-
            // invisible white field against the chat bar.
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                Text(effectiveBranch)
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .menuStyle(.button)
        // See the project selector above: hide the built-in disclosure chevron so
        // the custom one in the label isn't doubled up.
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(branches.isEmpty)
        .help("Base branch the new chat starts from")
    }

    /// What the send paths hand to Core. Never `auto`: the button *is* the decision, so nothing is
    /// consulted at send and the chat does exactly what the row said it would.
    private var worktreeMode: WorktreeMode { worktreeEnabled ? .always : .never }

    /// Worktree on/off, shaped like the Auto and Ship buttons it sits between.
    private var worktreeToggle: some View {
        Button {
            worktreeEnabled.toggle()
        } label: {
            Label {
                Text("Worktree")
            } icon: {
                Image(systemName: worktreeEnabled
                    ? "arrow.triangle.branch" : "point.3.connected.trianglepath.dotted")
                    // The two symbols report different intrinsic bounds; a fixed footprint keeps
                    // the row from reflowing on every toggle.
                    .frame(width: 16, height: 16)
            }
            .foregroundStyle(worktreeEnabled ? composerPalette.accent : Color.secondary)
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .help(worktreeEnabled
            ? "Worktree on: the new chat runs on an isolated worktree branched from \(effectiveBranch)."
            : "Worktree off: the new chat runs directly in the main checkout on \(effectiveBranch) — no isolation, and nothing to ship.")
    }

    /// Whether quota-aware routing has a usable destination. Orchestra and either manual
    /// selection mode own their model choice, so only a fully automatic route is gated here.
    private var routedRouteAvailable: Bool {
        !intelligenceRoutingActive
            || composerModelOverride != nil
            || hasRoutedManualSelection
            || orchestraSelected
            || routedResolution.isAvailable
    }

    /// Whether the new chat can start: a typed prompt, or staged attachments on their own (an
    /// attachment-only first message is allowed — the references become its body). Same rule
    /// wherever the project lives; the start verb carries attachments to a peer Mac too.
    private var canStart: Bool {
        // A data root a newer build advanced is read-only here: no new chat can be written.
        // Also covers the deep-link auto-submit, which keys off this same predicate.
        guard store.dataRootReadOnlyNotice == nil else { return false }
        guard routedRouteAvailable else { return false }
        guard displayedStartSelection(composerOverride: composerModelOverride?.selection) != nil
                || pendingAutomaticSelectionRequest != nil else { return false }
        let prompt = composerModelOverride?.promptText(in: draft) ?? draft
        let hasText = !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if ephemeralMode { return hasText || !attachments.isEmpty }
        // A project chat needs a resolved project selection — the send button would otherwise
        // start nothing.
        guard selectedSummary != nil else { return false }
        return hasText || !attachments.isEmpty
    }

    /// Whether the ⬇︎ button has anything to drop into the stash — typed text, or staged
    /// attachments on their own (which the stash carries along with the prompt).
    private var hasStashableDraft: Bool {
        let prompt = composerModelOverride?.promptText(in: draft) ?? draft
        return !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
    }

    /// Set the typed prompt (and anything staged with it) aside and clear the composer, tagged
    /// with the project it was written for so the stash still reads sensibly days later.
    private func stashDraft() {
        let origin = ephemeralMode ? "Scratch" : (selectedSummary?.name ?? "New chat")
        guard PromptStash.shared.stash(
            draft, attachments: attachments, origin: origin, settings: stashedSettings)
        else { return }
        draft = ""
        attachments = []
    }

    /// Whether a base branch and worktree choice mean anything for the current selection —
    /// the same gate the branch picker and Worktree toggle are shown behind. Under nvrsion
    /// they're replaced rather than shown inert, so there's nothing to stash. A peer Mac's
    /// project counts: its branches ride in on the dashboard, so the pick is real there too.
    private var branchChoiceApplies: Bool {
        !ephemeralMode && selectedSummary?.nvrsionActive != true
    }

    /// The composer's current setup, captured alongside the prompt. Automatic routing records
    /// its Intelligence level; a deliberate choice from the subtext records the concrete pair
    /// even though the rail remains visible at that pair's nearest detent.
    private var stashedSettings: StashedComposerSettings {
        StashedComposerSettings(
            projectID: ephemeralMode ? nil : selectedSummary?.id.rawValue,
            projectName: ephemeralMode ? nil : selectedSummary?.name,
            branch: branchChoiceApplies ? effectiveBranch : nil,
            // Both forms say the same thing now that the control is binary; the pair is kept so an
            // entry stays readable by a build on either side of the tri-state.
            useWorktree: branchChoiceApplies ? worktreeEnabled : nil,
            worktreeMode: branchChoiceApplies ? worktreeMode : nil,
            intelligence: intelligenceRoutingActive && !hasRoutedManualSelection
                && composerModelOverride == nil
                ? intelligenceLevel : nil,
            orchestra: composerModelOverride == nil && orchestraSelected ? true : nil,
            model: composerModelOverride?.selection.model
                ?? routedManualModel ?? (intelligenceRoutingActive ? nil : effectiveModel),
            effort: composerModelOverride?.selection.effort ?? routedManualEffort
                ?? (intelligenceRoutingActive || orchestraSelected ? nil : effectiveEffort),
            auto: effectiveAuto,
            ship: ephemeralMode ? nil : effectiveShip,
            fastMode: effectiveFastMode ? true : nil,
            runOnMesh: showsMeshSelector ? runOnMesh : nil,
            runHere: isRemoteProject && showsMeshSelector ? runsRemoteProjectHere : nil,
            ephemeral: ephemeralMode ? true : nil)
    }

    /// Load a prompt pulled out of the stash back into this composer, with the settings it was
    /// written under. Its media comes back as staged chips, wherever the selected project lives.
    private func pull(_ prompt: StashedPrompt) {
        // Settings first: they decide whether this is a project or scratch chat.
        if let settings = prompt.settings { apply(settings) }
        appendPulledPrompt(prompt.text, to: &draft)
        attachments.append(contentsOf: prompt.attachments.map(\.composerAttachment))
    }

    /// Restore a stashed composer setup. The project is only retargeted when the stashed one
    /// still resolves in the picker — a prompt must never be silently pointed at a *different*
    /// repo because its own is gone or its Mac is offline; the rest of the setup still applies.
    private func apply(_ settings: StashedComposerSettings) {
        if let ephemeral = settings.ephemeral { ephemeralMode = ephemeral }
        var projectChanged = false
        if let id = settings.projectID,
           store.sidebarProjects.contains(where: { $0.id.rawValue == id }) {
            projectChanged = id != selectedSummary?.id.rawValue
            lastProjectID = id
        }
        // A branch name only travels with its project: keep it if the picker just moved (the
        // reload validates it against the new project's branches) or if it's in the list we
        // already have, and otherwise leave the project's default alone.
        if let branch = settings.branch, projectChanged || branches.contains(branch) {
            selectedBranch = branch
        }
        // Either form restores the same on/off. An entry stashed while the control was tri-state
        // can carry `auto`, which resolved to a worktree for anything that might write — so it
        // comes back on.
        if let mode = settings.worktreeMode {
            worktreeEnabled = mode != .never
        } else if let use = settings.useWorktree {
            worktreeEnabled = use
        }
        if let level = settings.intelligence {
            // Routing was in force, so clear any manual pins that would suspend it.
            intelligenceLevel = level
            modelOverride = nil
            effortOverride = nil
            clearRoutedManualSelection()
        }
        if settings.orchestra == true {
            clearRoutedManualSelection()
            intelligenceLevel = .max
            effortOverride = ModelCatalog.orchestraEffort
        }
        if intelligenceSliderEnabled,
           let model = settings.model,
           let effort = settings.effort
        {
            modelOverride = nil
            effortOverride = nil
            applyRoutedManualSelection(model: model, effort: effort)
        } else {
            if let model = settings.model { modelOverride = model }
            if let effort = settings.effort { effortOverride = effort }
        }
        if let auto = settings.auto { autoOverride = auto }
        if let ship = settings.ship { shipOverride = ship }
        if let fast = settings.fastMode { fastMode = fast }
        if let mesh = settings.runOnMesh {
            runOnMesh = mesh
            if mesh { runRemoteProjectHere = false }
        }
        if let here = settings.runHere {
            runRemoteProjectHere = here
            if here { runOnMesh = false }
        }
    }

    /// Close the floating (⌘N/⌘⇧N) panel by retiring its presentation request. The floating
    /// composer is an in-window overlay driven by `store.newChatComposerRequest` (see
    /// `NewChatComposerOverlay`), not a presentation, so the environment `dismiss` action
    /// would be a no-op here — the request is the single source of presentation truth.
    /// Harmless when this composer is the inline home bar (the request is already nil).
    ///
    /// A dismissal (Escape, or a click off the card) hands whatever is typed to the holdover,
    /// which keeps it recoverable for a minute — an accidental click-out shouldn't cost a
    /// half-written prompt. Closing because a chat *started* passes `holdingDraft: false`: those
    /// words are spent, and the next ⌘N must open clean.
    private func closeFloatingPanel(holdingDraft: Bool = true) {
        if holdingDraft {
            NewChatComposerHoldover.shared.update(
                text: draft, attachments: attachments,
                purposeOverride: activePurposeOverride,
                intelligenceLevelOverride: routingOverrideActive ? intelligenceLevel : nil)
            NewChatComposerHoldover.shared.beginHold()
        } else {
            NewChatComposerHoldover.shared.clear()
        }
        store.newChatComposerRequest = nil
    }

    /// Start the chat. `background` (⌘⇧Return, or the ⌘N button default) fires it off without
    /// navigating; the default (⌘Return) follows into the new session.
    private func start(background: Bool) {
        guard routedRouteAvailable else {
            store.lastError = routedResolution.reason
            return
        }
        // Captured here, for every destination below. The box starts the next chat at standard speed.
        let fast = effectiveFastMode
        let typedOverride = composerModelOverride
        let picked = displayedStartSelection(composerOverride: typedOverride?.selection)
        let pendingRequest = picked == nil ? pendingAutomaticSelectionRequest : nil
        let selectionService = purposeService
        guard picked != nil || pendingRequest != nil else { return }
        let pendingSelection = pendingRequest.map { request in
            Task { @MainActor in
                await request.resolve(using: selectionService!)
            }
        }
        let trimmed = (typedOverride?.promptText(in: draft) ?? draft)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Ephemeral, out-of-project (Scratch) chat: no project/branch/worktree/ship — it runs the
        // full agent in a disposable scratch dir and opens in its own popup window (never the main
        // detail pane, whose sidebar has no reserved project to reveal). `background` is irrelevant
        // here; the popup window is the destination either way.
        if ephemeralMode {
            guard !trimmed.isEmpty || !attachments.isEmpty else { return }
            let staged = attachments
            draft = ""
            fastMode = false
            attachments = []
            let text = SingularityPreparation.prepare(trimmed)
            let auto = effectiveAuto
            Task {
                // Read file-backed attachments away from the main actor before materializing them
                // into the new chat's scratch working directory.
                let pending = await Task.detached {
                    staged.compactMap { try? $0.pending() }
                }.value
                let id: SessionID?
                if let picked {
                    id = await store.startEphemeralChat(
                        message: text, model: picked.model, effort: picked.effort,
                        routing: picked.routing, auto: auto, fastMode: fast,
                        attachments: pending)
                } else {
                    id = await store.startEphemeralChatAwaitingModelSelection(
                        message: text, auto: auto, fastMode: fast, attachments: pending,
                        resolveModel: { PendingChatModelSelection(await pendingSelection!.value) })
                }
                if let id {
                    EphemeralChatWindowController.shared.open(sessionID: id, store: store)
                }
            }
            if floating { closeFloatingPanel(holdingDraft: false) }
            return
        }
        // A project on a peer Mac (mesh session sync): start the chat on its owner over the
        // mesh. Everything the composer resolved travels with it — prompt, attachments, base
        // branch, the worktree pin, Merge, Intelligence stop, and whether the chat was pointed at
        // Hydrangea rather than the owner itself — and the owner answers with the created
        // session's id, so this send reveals the new chat exactly as a local one does.
        if isRemoteProject {
            guard let summary = selectedSummary,
                  !trimmed.isEmpty || !attachments.isEmpty
            else { return }
            let staged = attachments
            let stagedCount = staged.count
            draft = ""
            fastMode = false
            attachments = []
            let text = SingularityPreparation.prepare(trimmed)
            let auto = effectiveAuto
            let base = branchChoiceApplies ? GitRef(effectiveBranch) : nil
            // Where the control is hidden the checkout isn't the composer's to choose (see the
            // local path below); otherwise the button is the whole decision, so the owner is told
            // an outright yes/no rather than an `auto` it would have to resolve for itself.
            let mode = branchChoiceApplies ? worktreeMode : .always
            worktreeEnabled = true
            let ship = effectiveShip
            let mesh = runOnMesh && showsMeshSelector
            let here = runsRemoteProjectHere && remoteProjectHereAvailable
            let orchestra = orchestraSelected
            let level = intelligenceRoutingActive ? intelligenceLevel : nil
            let reveal = !floating || !background
            // Same stand-in as a local send, and for the same reason: the owner has to cut a
            // worktree before its session exists, with a mesh round trip on top.
            if reveal {
                store.beginPendingNewChat(
                    in: summary.id, message: trimmed, attachmentCount: stagedCount,
                    intelligenceLevel: level, orchestra: orchestra,
                    model: picked?.model, effort: picked?.effort, auto: auto, autoShip: ship,
                    fastMode: fast)
            }
            Task {
                let resolved: NewChatStartSelection
                if let picked { resolved = picked }
                else { resolved = await pendingSelection!.value }
                // Read each attachment's bytes off the main thread — media can be large.
                let pending = await Task.detached { staged.compactMap { try? $0.pending() } }.value
                // The wire start carries the concrete strings plus the routing note's stop and
                // purpose, so the owner records the provenance this composer displayed instead of
                // re-classifying the prompt. A manual pick has no note and goes out unrouted, as
                // it starts locally; Orchestra keeps its stop alongside the effort sentinel.
                let routing = resolved.routing
                await store.startRemoteChat(
                    in: summary, message: text, model: resolved.model, effort: resolved.effort,
                    intelligence: routing?.level.rawValue ?? (orchestra ? level?.rawValue : nil),
                    purpose: routing?.purpose, auto: auto,
                    base: base, useWorktree: mode == .always, worktreeMode: mode,
                    ship: ship, fastMode: fast, runOnMesh: mesh, runHere: here,
                    attachments: pending, reveal: reveal)
            }
            if floating { closeFloatingPanel(holdingDraft: false) }
            return
        }
        // Mesh destination: hand the start to the dispatcher, which ranks eligible hosts and
        // routes with an acknowledged, idempotent start — and, when nothing is live but the
        // Hydrangea Cloud runner is enabled, auto-provisions one and lands the chat once it joins.
        // Hydrangea can only be *picked* while a host is free, but the mesh can empty out between
        // the pick and Send. Then the dispatch parks durably and starts when a host comes online —
        // the honest outcome of the user's pick, so this gates on the same predicate that decides
        // whether the control is shown at all rather than quietly running it here instead.
        // Attachments can't ride a dispatch (same wire limits as a remote start) — say so, keep
        // them staged.
        if runOnMesh, let project = selectedProject, store.meshDispatchOfferable(for: project) {
            guard !trimmed.isEmpty else { return }
            draft = ""
            fastMode = false
            if !attachments.isEmpty {
                store.lastError = "Attachments can't ride a mesh dispatch yet — the chat started without them."
            }
            let text = SingularityPreparation.prepare(trimmed)
            let auto = effectiveAuto
            Task {
                let resolved: NewChatStartSelection
                if let picked { resolved = picked }
                else { resolved = await pendingSelection!.value }
                await store.dispatchChatToMesh(
                    project: project, message: text, model: resolved.model,
                    effort: resolved.effort, auto: auto, fastMode: fast)
            }
            if floating { closeFloatingPanel(holdingDraft: false) }
            return
        }
        guard let project = selectedProject, !trimmed.isEmpty || !attachments.isEmpty else { return }
        // Hand the staged attachments to the start Task and clear the composer immediately.
        let staged = attachments
        // Where the control is hidden (nvrsion, ephemeral, remote) the chat's checkout isn't the
        // composer's to choose — `createSession` picks the shared trunk or a scratch dir and ignores
        // the flag — so keep the historical `true` rather than showing a decision that means nothing.
        let worktree = !branchChoiceApplies || worktreeEnabled
        // Per-chat, not sticky: the next chat from this same composer starts isolated again.
        worktreeEnabled = true
        draft = ""
        fastMode = false
        attachments = []
        let text = SingularityPreparation.prepare(trimmed)
        let base = GitRef(effectiveBranch)
        let auto = effectiveAuto
        let ship = effectiveShip
        // The inline home bar always reveals the new chat; the floating panel follows into the new
        // session on ⌘Return and stays put (background) on ⌘⇧Return.
        let reveal = !floating || !background
        // Put the chat's shell on screen *now*, on this same runloop turn — creating it has to cut a
        // worktree first, and the pane used to sit on the previous view for as long as that took.
        // The stand-in reserves the title the session is then created with, so when the real view
        // takes over it does so under the same header, with the same message already in place.
        // The stand-in also carries the composer's settings, so its own composer opens showing the
        // rail, route and toggles the user just pressed Send with rather than a set of defaults
        // that would visibly correct themselves the moment the real view took over.
        let reservedTitle = reveal
            ? store.beginPendingNewChat(
                in: project, message: trimmed, attachmentCount: staged.count,
                intelligenceLevel: intelligenceRoutingActive ? intelligenceLevel : nil,
                orchestra: orchestraSelected,
                model: picked?.model, effort: picked?.effort, auto: auto, autoShip: ship,
                fastMode: fast)
            : nil
        Task {
            // Read each attachment's bytes off the main thread — media can be large.
            let pending = await Task.detached { staged.compactMap { try? $0.pending() } }.value
            if let picked {
                await store.startChat(
                    in: project, message: text, model: picked.model, effort: picked.effort,
                    routing: picked.routing,
                    base: base, useWorktree: worktree, auto: auto, autoShip: ship,
                    fastMode: fast,
                    attachments: pending, reveal: reveal, title: reservedTitle)
            } else {
                await store.startChatAwaitingModelSelection(
                    in: project, message: text, base: base, useWorktree: worktree,
                    auto: auto, autoShip: ship, fastMode: fast, attachments: pending, reveal: reveal,
                    title: reservedTitle,
                    resolveModel: { PendingChatModelSelection(await pendingSelection!.value) })
            }
        }
        // Close the floating panel once started. In reveal mode startChat opens the new chat so
        // it's revealed underneath; in background mode it stays on the current view.
        if floating { closeFloatingPanel(holdingDraft: false) }
    }

    /// Starts a trusted self-submitting seed after SwiftUI has committed its initial draft,
    /// attachment, purpose, and routing state. Waiting for `canStart` also handles a deep link
    /// received while project hydration or provider discovery is still in progress.
    private func scheduleAutomaticSeedSubmissionIfReady() {
        guard initialSeed?.sendImmediately == true,
              !automaticSeedSubmissionStarted,
              canStart
        else { return }
        automaticSeedSubmissionStarted = true
        Task { @MainActor in
            await Task.yield()
            start(background: false)
        }
    }
}

extension PurposeVerdict {
    var routingClassificationDescription: String {
        if source == .explicit { return "Purpose override: \(reason)" }
        let source = self.source == .custom ? "" : " \(self.source.rawValue)"
        return "Classified by\(source): \(reason)"
    }
}

/// Immutable handoff from the route line to session creation. Keeping this as a value makes it
/// impossible for a later classifier completion, provider-status update, or composer dismissal to
/// change the model after Send captured what the user saw.
struct NewChatStartSelection: Sendable, Equatable {
    var model: String
    var effort: String
    var routing: RoutingNote?

    static func automatic(
        previewState: PromptPurposeService.PreviewState,
        verdict: PurposeVerdict?,
        resolution: IntelligenceRouter.Resolution
    ) -> Self? {
        guard previewState == .resolved, let verdict else { return nil }
        return Self(
            model: resolution.model,
            effort: resolution.effort,
            routing: RoutingNote(
                purpose: resolution.purpose,
                level: resolution.level,
                reason: "\(resolution.reason). \(verdict.routingClassificationDescription)"))
    }

    static func resolvedAutomatic(
        verdict: PurposeVerdict, resolution: IntelligenceRouter.Resolution
    ) -> Self {
        Self(
            model: resolution.model,
            effort: resolution.effort,
            routing: RoutingNote(
                purpose: resolution.purpose,
                level: resolution.level,
                reason: "\(resolution.reason). \(verdict.routingClassificationDescription)"))
    }
}

extension PendingChatModelSelection {
    init(_ selection: NewChatStartSelection) {
        self.init(
            model: selection.model, effort: selection.effort, routing: selection.routing)
    }
}

/// Send-time snapshot for an automatic route that is still classifying. This value outlives the
/// composer and deliberately contains every live routing input, so a provider/quota/settings change
/// after Send cannot change which model eventually activates the already-opened chat.
struct NewChatAutomaticSelectionRequest: Sendable, Equatable {
    var prompt: String
    var level: IntelligenceLevel
    var connected: Set<BackendID>
    var pinned: Set<BackendID>
    var degraded: Set<BackendID>
    var limits: IntelligenceRouter.Limits
    var codexPro: Bool
    var fallbackModel: String
    var fallbackEffort: String

    @MainActor
    func resolve(using service: PromptPurposeService) async -> NewChatStartSelection {
        let verdict = await service.resolveForSend(prompt)
        let resolution = IntelligenceRouter.route(
            purpose: verdict.purpose, level: level,
            connected: connected, pinned: pinned, degraded: degraded,
            limits: limits, codexPro: codexPro,
            fallback: (fallbackModel, fallbackEffort))
        return .resolvedAutomatic(verdict: verdict, resolution: resolution)
    }
}

/// Floating ⌘N / ⌘⇧N presentation of the new-chat composer. Owns a transient draft (so a
/// quick-launch message never bleeds into the home bar's persisted draft) and hands
/// `NewChatComposer` the `floating` flag that adds its titled header and self-dismiss.
///
/// Deliberately NOT a sheet. The panel started life as `.sheet` presentation, and every shape
/// of that fought the AppKit sheet window: sizing the window to the card made it live-resize
/// on every typed line, a path that wedges on macOS 26/27 (the window's size freezes while its
/// centered position keeps tracking the growing ideal height — the panel slid down the screen
/// with its content squashed to fit the stale window); oversizing the window on a fixed stage
/// exposed the sheet window's built-in chrome (an NSVisualEffectView slab
/// `presentationBackground(.clear)` doesn't remove); and stripping that chrome at the AppKit
/// level flashed it for a frame and left stale window-shadow trails on screen. An in-window
/// overlay has none of those parts: no second window to size, no sheet chrome to hide, no
/// window shadow to invalidate — the veil, the card, its growth, and its shadow are all
/// ordinary SwiftUI in the app window, so the card simply grows and shrinks with the text.
struct NewChatComposerOverlay: View {
    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    let request: NewChatComposerRequest
    @State private var draft = ""

    /// Vertical chrome around the text entry at its tallest — paddings, header, project row,
    /// a staged-attachments bar, and the mode/model row — reserved out of the pane height so
    /// the card always fits on screen; past the resulting cap the entry scrolls internally.
    private static let entryChromeReserve: CGFloat = 240

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // The dimming veil the sheet presentation used to provide, and the
                // click-outside-to-close surface: a click anywhere off the card dismisses.
                // The veil is deliberately scroll-transparent — a wheel or trackpad scroll
                // with the cursor off the card keeps scrolling whatever sits beneath it
                // (transcript, dashboard), Spotlight-style; only clicks are claimed. The
                // color itself never hit-tests: `ScrollPassthroughVeil` owns all routing.
                ScrollPassthroughVeil(onClick: close)
                    .background { Color.black.opacity(0.22).allowsHitTesting(false) }
                NewChatComposer(
                    draft: $draft, floating: true,
                    background: request.background,
                    initialEphemeral: request.ephemeral,
                    maxEntryHeight: max(60, geo.size.height - Self.entryChromeReserve),
                    initialSeed: request.seed)
                    // The card keeps its own rounded chrome, backed by the system Liquid Glass
                    // material so it samples and refracts the pane behind it — tinted with the
                    // same ink as the in-session composer (`ComposerGlass`, which carries its own
                    // light/dark weighting) so the two cards are one surface in two places.
                    .glassEffect(.regular.tint(ComposerGlass.tint(colorScheme)), in: .rect(cornerRadius: 16))
                    // The glass is only a material — it renders but doesn't hit-test — so
                    // without a solid shape of its own, a click in the empty space *between*
                    // the card's controls would fall through to the veil and close the
                    // composer. A hit shape over the whole rounded rect absorbs them.
                    .contentShape(.rect(cornerRadius: 16))
                    // The card's drop shadow — drawn by SwiftUI, sized to read like the sheet
                    // window shadow the overlay replaces.
                    .shadow(color: .black.opacity(0.35), radius: 28, x: 0, y: 12)
                    // Center the card in the pane; it grows and shrinks in place around center.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ignoresSafeArea()
        // Escape closes the panel from anywhere — the standard cancel action a sheet used to
        // supply. (While the entry is first responder, ChatInputField's `onEscape` handles it;
        // this hidden button covers focus resting on the panel's other controls.)
        .background {
            Button("") { close() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    /// Retire the presentation request — the single source of truth for the panel being open.
    /// This is the accidental-dismissal path (a click on the veil, or Escape while focus rests
    /// outside the text entry), so the composer's mirrored contents are held for a minute rather
    /// than dropped; reopening within that window restores them.
    private func close() {
        NewChatComposerHoldover.shared.beginHold()
        store.newChatComposerRequest = nil
    }
}

/// The overlay veil's event surface: claims clicks (close the panel) while letting scroll
/// events fall through to the content beneath the veil, so the background stays scrollable
/// while the composer floats over it. Scroll-wheel events are re-dispatched by hit-testing
/// the window with this view opted out (see `hitTest`), which finds the scroll view (or any
/// scrollable ancestor chain) under the cursor exactly as if the veil weren't there. Pure
/// SwiftUI can't express this split — a hit-testable view swallows scrolls, a non-hit-testable
/// one gives up clicks too — hence the AppKit escape hatch.
private struct ScrollPassthroughVeil: NSViewRepresentable {
    var onClick: () -> Void

    func makeNSView(context: Context) -> VeilView {
        let view = VeilView()
        view.onClick = onClick
        return view
    }

    func updateNSView(_ nsView: VeilView, context: Context) {
        nsView.onClick = onClick
    }

    final class VeilView: NSView {
        var onClick: (() -> Void)?
        /// True while a scroll event is being re-dispatched, so the window hit-test that
        /// finds the forwarding target skips this view (and can't loop back into it).
        private var routingScroll = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            routingScroll ? nil : super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            onClick?()
        }

        override func scrollWheel(with event: NSEvent) {
            guard !routingScroll,
                  let contentView = window?.contentView,
                  let frameView = contentView.superview else { return }
            routingScroll = true
            defer { routingScroll = false }
            // `hitTest` expects the point in the receiver's superview's coordinates.
            let point = frameView.convert(event.locationInWindow, from: nil)
            guard let target = contentView.hitTest(point),
                  target !== self, !target.isDescendant(of: self) else { return }
            target.scrollWheel(with: event)
        }
    }
}

/// Installs the floating composer over its host view whenever a request is live. One modifier
/// (rather than `.overlay` + `.animation` inline at the call site) so `RootView`'s already
/// enormous body expression grows by a single call — it sits right at the type-checker's
/// budget. Keyed by request id so each ⌘N starts with a fresh draft, exactly as a
/// re-presented sheet did.
struct NewChatComposerPresenter: ViewModifier {
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        content
            .overlay {
                ZStack {
                    if let request = store.newChatComposerRequest {
                        NewChatComposerOverlay(request: request)
                            .id(request.id)
                            .transition(.opacity)
                    }
                }
                // Scope the presentation animation to the overlay subtree. Attaching this to
                // `content.overlay` implicitly animated the enormous split-view/transcript tree
                // in the same transaction whenever the composer opened or closed.
                .animation(.easeOut(duration: 0.15), value: store.newChatComposerRequest?.id)
            }
    }
}

/// The SF Symbol for the Mac this app runs on, used by the composer's "Here" (run locally)
/// destination so it reads as *this* machine rather than a generic box. Resolved once and cached —
/// the hardware can't change while the app is running.
///
/// Laptops are detected by the presence of an internal battery, which is reliable across every
/// generation. Desktops are told apart by `hw.model`; Apple's post-2022 "MacN,M" identifiers no
/// longer name the family, so the distinctive desktops (mini/Studio/Pro) are matched against a
/// small table of known boards, and anything unrecognized — an iMac, or a future model — falls
/// back to the generic desktop glyph.
enum LocalMachine {
    static let symbolName: String = resolveSymbol()

    private static func resolveSymbol() -> String {
        if hasInternalBattery { return "macbook" }
        let model = hardwareModel
        if model.hasPrefix("Macmini") || miniBoards.contains(model) { return "macmini.fill" }
        if studioBoards.contains(model) { return "macstudio.fill" }
        if model.hasPrefix("MacPro") || proBoards.contains(model) { return "macpro.gen3.fill" }
        // iMac (its glyph) and any unrecognized desktop share the generic desktop symbol.
        return "desktopcomputer"
    }

    // Apple Silicon desktop board identifiers, grouped by form factor. Laptops never reach this
    // table — the battery check catches them first.
    private static let miniBoards: Set<String> = ["Mac14,3", "Mac14,12", "Mac16,10", "Mac16,11"]
    private static let studioBoards: Set<String> = [
        "Mac13,1", "Mac13,2", "Mac14,13", "Mac14,14", "Mac15,14", "Mac16,9",
    ]
    private static let proBoards: Set<String> = ["Mac14,8"]

    private static var hardwareModel: String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "" }
        // sysctl writes a null-terminated C string; decode up to (not including) the terminator.
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// A laptop is a Mac with a battery; the Hydrangea node's host condition says whether this one
    /// has one.
    private static var hasInternalBattery: Bool { HydrangeaLocalHostCondition.shared.hasBattery }
}

private struct ComposerActionColumnHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
