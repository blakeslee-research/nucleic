import SwiftUI
import NucleicCore

/// App settings, organized into focused tabs so the panel stays legible as the
/// number of preferences grows: General, Appearance, Chats, Intelligence, Remote.
struct SettingsView: View {
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.dark.rawValue
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue

    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .dark }
    private var textSize: AppTextSize { AppTextSize(rawValue: textSizeRaw) ?? .medium }

    var body: some View {
        TabView {
            GeneralSettingsTab()
                .tabItem { Label("General", systemImage: "gearshape") }
            AppearanceSettingsTab()
                .tabItem { Label("Appearance", systemImage: "paintbrush") }
            ChatSettingsTab()
                .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
            IntelligenceSettingsTab()
                .tabItem { Label("Intelligence", systemImage: "sparkles") }
            RemoteSettingsTab()
                .tabItem { Label("Remote", systemImage: "iphone") }
        }
        .frame(width: 520, height: 420)
        .preferredColorScheme(appearance.colorScheme)
        .dynamicTypeSize(textSize.dynamicTypeSize)
    }
}

/// Interface behavior that isn't strictly visual styling — home and to-do presentation.
private struct GeneralSettingsTab: View {
    @AppStorage(StreakBadge.showKey) private var showStreak = true
    @AppStorage(TriageLabelStyle.encouragingKey) private var encouragingTriageLabels = true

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
/// send key, and the defaults applied to new chats. Defaults sync to `AppStore`
/// via `pushDefaults()`.
private struct ChatSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(TranscriptDisplay.showDebugKey) private var showDebugLines = false
    @AppStorage(TranscriptDisplay.summarizeToolCallsKey) private var summarizeToolCalls = true
    @AppStorage(SubmitKeyMode.storageKey) private var submitKeyRaw = SubmitKeyMode.returnSends.rawValue
    @AppStorage(ModelCatalog.defaultModelKey) private var defaultModel = ModelCatalog.fallbackModel
    @AppStorage(ModelCatalog.defaultEffortKey) private var defaultEffort = ModelCatalog.fallbackEffort
    @AppStorage(ModelCatalog.defaultAutoKey) private var defaultAuto = false
    @AppStorage(ModelCatalog.defaultAutoShipKey) private var defaultAutoShip = false

    private var submitMode: SubmitKeyMode { SubmitKeyMode(rawValue: submitKeyRaw) ?? .returnSends }

    var body: some View {
        Form {
            Section("Transcript") {
                Toggle("Show advanced detail", isOn: $showDebugLines)
                Text("Adds debug-level lines like rate limits, token usage, and turn markers to the chat. Thinking and tool calls always show.")
                    .settingsCaption()
                Toggle("Summarize tool calls", isOn: $summarizeToolCalls)
                Text(summarizeToolCalls
                     ? "Runs of consecutive tool calls collapse into one block headlined by a summary of what they did. Tap to expand the individual calls."
                     : "Runs of consecutive tool calls still collapse into one block, but it lists each call plainly instead of a summary.")
                    .settingsCaption()
            }

            Section("Composer") {
                Picker("Send with", selection: $submitKeyRaw) {
                    ForEach(SubmitKeyMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text(submitMode.detail)
                    .settingsCaption()
            }

            Section("New chat defaults") {
                Picker("Default model", selection: $defaultModel) {
                    ForEach(ModelCatalog.models, id: \.self) { Text(ModelCatalog.displayName($0)).tag($0) }
                }
                Picker("Default effort", selection: $defaultEffort) {
                    ForEach(ModelCatalog.efforts, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Start new chats in Auto mode", isOn: $defaultAuto)
                Text("Auto mode lets Claude auto-approve safe actions; destructive ones still ask.")
                    .settingsCaption()
                Toggle("Autoship new chats", isOn: $defaultAutoShip)
                Text("Autoship merges a finished chat's branch back into the project automatically. It implies Auto mode.")
                    .settingsCaption()
            }
        }
        .formStyle(.grouped)
        .onAppear { pushDefaults() }
        .onChange(of: summarizeToolCalls) { _, _ in pushDefaults() }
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
        store.summarizeToolCalls = summarizeToolCalls
    }
}

/// Apple Intelligence model choice (used for summaries and auto-named chats) and
/// its live availability status.
private struct IntelligenceSettingsTab: View {
    @AppStorage(IntelligenceChoice.storageKey) private var choiceRaw = IntelligenceChoice.onDevice.rawValue

    private var choice: IntelligenceChoice { IntelligenceChoice(rawValue: choiceRaw) ?? .onDevice }

    var body: some View {
        Form {
            Section("Model") {
                Picker("Model", selection: $choiceRaw) {
                    ForEach(IntelligenceChoice.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.radioGroup)
                Text(choice.detail)
                    .settingsCaption()
            }

            Section("Status") {
                LabeledContent("On-device model", value: IntelligenceAvailability.status(for: .onDevice))
                LabeledContent("Private Cloud Compute", value: IntelligenceAvailability.status(for: .privateCloudCompute))
            }
            .font(.callout)
        }
        .formStyle(.grouped)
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
