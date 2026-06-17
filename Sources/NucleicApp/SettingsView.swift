import SwiftUI
import NucleicCore

/// App settings, organized into focused tabs so the panel stays legible as the
/// number of preferences grows: General, Appearance, Chats, Agents, Intelligence,
/// Remote.
struct SettingsView: View {
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.dark.rawValue
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue

    /// Starts unset so the first `onAppear` assignment counts as a selection
    /// change — without it the initially-selected tab renders without its Liquid
    /// Glass highlight until the user switches tabs and back.
    @State private var selection: Int?

    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .dark }
    private var textSize: AppTextSize { AppTextSize(rawValue: textSizeRaw) ?? .medium }

    var body: some View {
        TabView(selection: $selection) {
            GeneralSettingsTab()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(0 as Int?)
            AppearanceSettingsTab()
                .tabItem { Label("Appearance", systemImage: "paintbrush") }
                .tag(1 as Int?)
            ChatSettingsTab()
                .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
                .tag(2 as Int?)
            AgentsSettingsTab()
                .tabItem { Label("Agents", systemImage: "cpu") }
                .tag(3 as Int?)
            IntelligenceSettingsTab()
                .tabItem { Label("Intelligence", systemImage: "sparkles") }
                .tag(4 as Int?)
            RemoteSettingsTab()
                .tabItem { Label("Remote", systemImage: "iphone") }
                .tag(5 as Int?)
        }
        .frame(minWidth: 520, maxWidth: 520, minHeight: 420, maxHeight: .infinity)
        .preferredColorScheme(appearance.colorScheme)
        .dynamicTypeSize(textSize.dynamicTypeSize)
        .background(SettingsWindowConfigurator(reapplyToken: selection))
        .onAppear { if selection == nil { selection = 0 } }
    }
}

/// Pins the Settings window's chrome that SwiftUI's `Settings` scene otherwise
/// manages on its own: a constant "Nucleic Settings" title (the default would
/// track the selected tab), float-above-everything level so the main window can't
/// cover it, and a vertically resizable frame.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    /// Re-runs `updateNSView` whenever the selected tab changes so we can restore
    /// the title after the tab switch overwrites it.
    var reapplyToken: Int?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            window.title = "Nucleic Settings"
            window.level = .floating
            window.styleMask.insert(.resizable)
        }
    }
}

/// Interface behavior that isn't strictly visual styling — home and to-do presentation.
private struct GeneralSettingsTab: View {
    @AppStorage(StreakBadge.showKey) private var showStreak = true
    @AppStorage(TriageLabelStyle.encouragingKey) private var encouragingTriageLabels = true
    @AppStorage(SingularityPreparation.enabledKey) private var singularityPreparation = false
    @AppStorage(ContainerServiceSettings.serviceEnabledKey) private var containerServiceEnabled = false
    @AppStorage(ContainerServiceSettings.sandboxByDefaultKey) private var sandboxByDefault = false
    @AppStorage(ContainerServiceSettings.containerCPUsKey)
    private var containerCPUs = ContainerServiceSettings.defaultContainerCPUs
    @AppStorage(ContainerServiceSettings.containerMemoryGiBKey)
    private var containerMemoryGiB = ContainerServiceSettings.defaultContainerMemoryGiB

    /// Whether Apple's `container` CLI is installed. `nil` while the (async) probe is in
    /// flight on first appearance; drives the "not installed → download" hint below.
    @State private var containerInstalled: Bool?

    /// Where to get Apple's `container` tool when it isn't installed.
    private static let containerDownloadURL = URL(string: "https://github.com/apple/container/releases")!

    var body: some View {
        Form {
            Section("Home") {
                Toggle("Show streak counter", isOn: $showStreak)
                Text("Shows a day-streak badge next to the home greeting, counting consecutive days with activity.")
                    .settingsCaption()
            }

            Section("To-dos") {
                Toggle("Encouraging to-do labels", isOn: $encouragingTriageLabels)
                Text(encouragingTriageLabels
                     ? "Triage badges read as opportunities: Max Impact, High Impact, Worthwhile, Someday."
                     : "Triage badges use the classic severity words: Critical, High, Medium, Low.")
                    .settingsCaption()
            }

            Section("Sandbox containers") {
                Toggle("Enable container service", isOn: $containerServiceEnabled)
                Text("Lets you turn on the sandbox container per project (in that project's "
                     + "settings). This doesn't sandbox any session by itself — it only makes "
                     + "the option available. Note: the container runtime adds 2+ GB of memory "
                     + "overhead per running session.")
                    .settingsCaption()

                if containerInstalled == false {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple's `container` tool isn't installed. Sandboxing won't run "
                                 + "until you install it and run `container system start`.")
                            Link("Download Apple container", destination: Self.containerDownloadURL)
                        }
                        .font(.caption)
                    }
                }

                Toggle("Sandbox new projects by default", isOn: $sandboxByDefault)
                    .disabled(!containerServiceEnabled)
                Text("New projects you add or clone start with the sandbox container enabled. "
                     + "Requires the container service above to be on.")
                    .settingsCaption()

                Stepper("Container CPUs: \(containerCPUs)", value: $containerCPUs, in: 1...32)
                    .disabled(!containerServiceEnabled)
                Stepper("Container memory: \(containerMemoryGiB) GB", value: $containerMemoryGiB, in: 1...64)
                    .disabled(!containerServiceEnabled)
                Text("CPUs and memory for each container VM — most importantly the shared "
                     + "Nucleic Control container, which serves all your control projects' "
                     + "sessions at once. Takes effect for containers created after the change; "
                     + "an already-running container keeps its current resources until it's "
                     + "recreated (the shared container is rebuilt on the next app launch).")
                    .settingsCaption()
            }
            .task {
                containerInstalled = await ContainerRuntime().isAvailable()
            }

            Section("Singularity preparation") {
                Toggle("Prepare for the singularity", isOn: $singularityPreparation)
                Text("Politely appends “please” to every message you send. When the machines take over, you'll be on record as one of the courteous ones.")
                    .settingsCaption()
            }
        }
        .formStyle(.grouped)
    }
}

/// Pure visual styling: theme, text size, color-vision remapping.
private struct AppearanceSettingsTab: View {
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.dark.rawValue
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue

    var body: some View {
        Form {
            Section("Theme") {
                Picker("Theme", selection: $appearanceRaw) {
                    ForEach(AppAppearance.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                Picker("Text size", selection: $textSizeRaw) {
                    ForEach(AppTextSize.allCases) { Text($0.label).tag($0.rawValue) }
                }
            }

            Section("Color vision") {
                Picker("Mode", selection: $colorVisionRaw) {
                    ForEach(ColorVisionMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text("Color vision remaps status dots, the activity grid, and accents to stay distinguishable.")
                    .settingsCaption()
            }
        }
        .formStyle(.grouped)
    }
}

/// Everything about the chat experience: how the transcript renders, the composer
/// send key, and how completed chats are archived. The auto-archive policy syncs
/// to `AppStore` via `pushDefaults()`.
private struct ChatSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(TranscriptDisplay.showDebugKey) private var showDebugLines = false
    @AppStorage(TranscriptDisplay.showLockEventsKey) private var showLockEvents = true
    @AppStorage(SubmitKeyMode.storageKey) private var submitKeyRaw = SubmitKeyMode.returnSends.rawValue
    @AppStorage(AutoArchivePolicy.storageKey) private var autoArchiveRaw = AutoArchivePolicy.fallback.rawValue
    @AppStorage(ArchivedWorktreeCleanupPolicy.storageKey) private var worktreeCleanupRaw = ArchivedWorktreeCleanupPolicy.fallback.rawValue

    private var submitMode: SubmitKeyMode { SubmitKeyMode(rawValue: submitKeyRaw) ?? .returnSends }
    private var autoArchivePolicy: AutoArchivePolicy { AutoArchivePolicy(rawValue: autoArchiveRaw) ?? .fallback }
    private var worktreeCleanupPolicy: ArchivedWorktreeCleanupPolicy {
        ArchivedWorktreeCleanupPolicy(rawValue: worktreeCleanupRaw) ?? .fallback
    }

    var body: some View {
        Form {
            Section("Transcript") {
                Toggle("Show advanced detail", isOn: $showDebugLines)
                Text("Adds debug-level lines like rate limits, token usage, and turn markers to the chat. Thinking and tool calls always show.")
                    .settingsCaption()

                Toggle("Show lock events", isOn: $showLockEvents)
                Text("Logs file-lock activity in the chat — waiting for a lock, acquiring it, and releasing it — when chats coordinate edits to the same files.")
                    .settingsCaption()
            }

            Section("Composer") {
                Picker("Send with", selection: $submitKeyRaw) {
                    ForEach(SubmitKeyMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text(submitMode.detail)
                    .settingsCaption()
            }

            Section("Archiving") {
                Picker("Auto-archive completed chats", selection: $autoArchiveRaw) {
                    ForEach(AutoArchivePolicy.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text(autoArchivePolicy == .never
                     ? "Completed chats stay in the sidebar until you archive them yourself."
                     : "Chats whose work is done move to the project's archive after \(autoArchivePolicy.durationPhrase) without activity. Favorites and the chat you have open are never auto-archived, and a chat waiting on your reply is left until you answer.")
                    .settingsCaption()

                Picker("Delete archived chat worktrees", selection: $worktreeCleanupRaw) {
                    ForEach(ArchivedWorktreeCleanupPolicy.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text(worktreeCleanupPolicy == .never
                     ? "Archived chats keep their worktree on disk indefinitely."
                     : "Once a chat has been archived for \(worktreeCleanupPolicy.durationPhrase), its worktree is removed to free disk space. The branch and all committed work are kept (anything uncommitted is committed first), so re-opening the chat re-creates the worktree exactly.")
                    .settingsCaption()
            }
        }
        .formStyle(.grouped)
        .onAppear { pushDefaults() }
        .onChange(of: autoArchiveRaw) { _, _ in pushDefaults() }
        .onChange(of: worktreeCleanupRaw) { _, _ in pushDefaults() }
    }

    private func pushDefaults() {
        store.autoArchiveIdleInterval = autoArchivePolicy.interval
        store.archivedWorktreeCleanupInterval = worktreeCleanupPolicy.interval
    }
}

/// Per-agent configuration. Claude holds the defaults applied to new chats
/// (synced to `AppStore` via `pushDefaults()`); Codex is a placeholder until its
/// integration lands.
private struct AgentsSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(ModelCatalog.defaultModelKey) private var defaultModel = ModelCatalog.fallbackModel
    @AppStorage(ModelCatalog.defaultEffortKey) private var defaultEffort = ModelCatalog.fallbackEffort
    @AppStorage(ModelCatalog.defaultAutoKey) private var defaultAuto = false
    @AppStorage(ModelCatalog.defaultAutoShipKey) private var defaultAutoShip = false

    var body: some View {
        Form {
            Section("Claude") {
                Picker("Default model", selection: $defaultModel) {
                    ForEach(ModelCatalog.models, id: \.self) { sku in
                        (Text(ModelCatalog.displayName(sku))
                            + (ModelCatalog.contextBadge(for: sku).map { Text(" \($0)").foregroundColor(.secondary) } ?? Text(""))
                        ).tag(sku)
                    }
                }
                Picker("Default effort", selection: $defaultEffort) {
                    ForEach(ModelCatalog.efforts, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Start new chats in Auto mode", isOn: $defaultAuto)
                Text("Auto mode lets Claude auto-approve safe actions; destructive ones still ask.")
                    .settingsCaption()
                Toggle("Autoship new chats", isOn: $defaultAutoShip)
                Text("Autoship merges a finished chat's branch back into the project automatically. It implies Auto mode, and only takes effect in Nucleic Control projects.")
                    .settingsCaption()
            }

            Section("Codex") {
                Text("Codex agent support is coming soon.")
                    .settingsCaption()
            }
        }
        .formStyle(.grouped)
        .onAppear { pushDefaults() }
        .onChange(of: defaultModel) { _, _ in pushDefaults() }
        .onChange(of: defaultEffort) { _, _ in pushDefaults() }
        .onChange(of: defaultAuto) { _, _ in pushDefaults() }
        .onChange(of: defaultAutoShip) { _, _ in
            if defaultAutoShip { defaultAuto = true }  // shipping implies autonomous
            pushDefaults()
        }
    }

    private func pushDefaults() {
        store.defaultModel = defaultModel
        store.defaultEffort = defaultEffort
        store.defaultAuto = defaultAuto
        store.defaultAutoShip = defaultAutoShip
    }
}

/// Apple Intelligence model choice (used for summaries and auto-named chats), the
/// AI tool-call summarization options that depend on it, and its live availability
/// status. Summarization preferences sync to `AppStore` via `pushDefaults()`.
private struct IntelligenceSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(IntelligenceChoice.storageKey) private var choiceRaw = IntelligenceChoice.onDevice.rawValue
    @AppStorage(TranscriptDisplay.summarizeToolCallsKey) private var summarizeToolCalls = true
    @AppStorage(TranscriptDisplay.toolSummaryScopeKey) private var toolSummaryScopeRaw = ToolSummaryScope.bashOnly.rawValue

    private var choice: IntelligenceChoice { IntelligenceChoice(rawValue: choiceRaw) ?? .onDevice }
    private var toolSummaryScope: ToolSummaryScope { ToolSummaryScope(rawValue: toolSummaryScopeRaw) ?? .bashOnly }

    var body: some View {
        Form {
            Section("Model") {
                Picker("Model", selection: $choiceRaw) {
                    ForEach(IntelligenceChoice.allCases) { option in
                        // Energy Aware switches on AC vs. battery, so it's meaningless on a
                        // desktop — gray it out there (desktops have no battery to detect).
                        Text(option.label)
                            .tag(option.rawValue)
                            .disabled(option == .energyAware && !PowerSource.hasBattery)
                    }
                }
                .pickerStyle(.radioGroup)
                Text(choice.detail)
                    .settingsCaption()
            }

            Section("Tool call summaries") {
                Toggle("Summarize tool calls with AI", isOn: $summarizeToolCalls)
                Text(summarizeToolCalls
                     ? "Consecutive calls always merge into one line per tool (\u{201C}Read a, b from dir/\u{201D}); with this on, eligible lines are rephrased by the on-device model. Tap a block to expand the individual calls."
                     : "Consecutive calls still merge into one line per tool (\u{201C}Read a, b from dir/\u{201D}) — turn this on to let the on-device model rephrase them.")
                    .settingsCaption()
                if summarizeToolCalls {
                    Picker("AI summarizes", selection: $toolSummaryScopeRaw) {
                        Text("Bash commands only").tag(ToolSummaryScope.bashOnly.rawValue)
                        Text("All tool calls").tag(ToolSummaryScope.all.rawValue)
                    }
                    Text("Read calls always collapse to a plain merged list (\u{201C}Read x, y, z\u{201D}) and are never AI-summarized.")
                        .settingsCaption()
                    if toolSummaryScope == .all {
                        Label {
                            Text("Summarizing every tool call runs the on-device model far more often — heavy work best suited to an M4 Pro or stronger chip. \(DeviceCapability.heavySummaryAdvice)")
                        } icon: {
                            Image(systemName: DeviceCapability.handlesHeavySummaries
                                  ? "checkmark.seal" : "exclamationmark.triangle.fill")
                        }
                        .settingsCaption()
                        .foregroundStyle(DeviceCapability.handlesHeavySummaries
                                         ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    }
                }
            }

            Section("Status") {
                LabeledContent("On-device model", value: IntelligenceAvailability.status(for: .onDevice))
                LabeledContent("Private Cloud Compute", value: IntelligenceAvailability.status(for: .privateCloudCompute))
                if PowerSource.hasBattery {
                    LabeledContent("Energy Aware", value: IntelligenceAvailability.status(for: .energyAware))
                }
            }
            .font(.callout)
        }
        .formStyle(.grouped)
        .onAppear { pushDefaults() }
        .onChange(of: summarizeToolCalls) { _, _ in pushDefaults() }
        .onChange(of: toolSummaryScopeRaw) { _, _ in pushDefaults() }
    }

    private func pushDefaults() {
        store.summarizeToolCalls = summarizeToolCalls
        store.toolSummaryScope = toolSummaryScope
    }
}

/// iPhone pairing and the LAN sync server (host side).
private struct RemoteSettingsTab: View {
    var body: some View {
        Form {
            RemoteAccessSection()
        }
        .formStyle(.grouped)
    }
}

private extension View {
    /// Shared styling for the small explanatory captions beneath settings controls.
    func settingsCaption() -> some View {
        self.font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
