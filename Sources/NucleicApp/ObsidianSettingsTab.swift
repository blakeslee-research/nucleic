import SwiftUI
import NucleicCore

/// Configuration surface for Nucleic's local-only Obsidian bridge. Preferences live in
/// `ObsidianSettings`; this view only holds short-lived discovery/install progress.
struct ObsidianSettingsTab: View {
    @Environment(AppStore.self) private var store
    @AppStorage(ObsidianSettings.Keys.enabled) private var enabled = false
    @AppStorage(ObsidianSettings.Keys.defaultVaultID) private var defaultVaultID = ""
    @AppStorage(ObsidianSettings.Keys.cliPathOverride) private var cliPathOverride = ""
    @AppStorage(ObsidianSettings.Keys.kgSyncEnabled) private var kgSyncEnabled = false
    @AppStorage(ObsidianSettings.Keys.kgSyncFolder) private var kgSyncFolder = "Nucleic"

    @State private var vaults: [ObsidianVaultDescriptor] = []
    @State private var installedVersion: String?
    @State private var actionMessage: String?
    @State private var actionInFlight = false
    @State private var refreshInFlight = false

    var body: some View {
        Form {
            Section("Obsidian") {
                Toggle("Enable Obsidian integration", isOn: $enabled)
                    .onChange(of: enabled) { _, isEnabled in
                        Task { await store.setObsidianEnabled(isEnabled) }
                    }
                HStack(alignment: .firstTextBaseline) {
                    connectionRow
                    Spacer()
                    if refreshInFlight { ProgressView().controlSize(.small) }
                    Button("Refresh Status") { Task { await refreshConnection() } }
                        .disabled(!enabled || refreshInFlight)
                }
                Text("Nucleic uses Obsidian's local CLI and optional bridge plugin; no event token or secret is shown or stored here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Vault") {
                Picker("Default vault", selection: $defaultVaultID) {
                    Text("Choose a vault").tag("")
                    ForEach(vaults) { vault in
                        Text("\(vault.name) — \(vault.path)").tag(vault.id)
                    }
                }
                .onChange(of: defaultVaultID) { _, _ in
                    Task { await store.refreshObsidianConnection() }
                    Task { await refreshInstalledVersion() }
                }
                HStack {
                    Button("Refresh vaults") { Task { await reloadVaults() } }
                    if actionInFlight { ProgressView().controlSize(.small) }
                }
                if vaults.isEmpty {
                    Text("Open a vault in Obsidian first. Nucleic reads its local vault registry and stores the stable vault ID, not its name.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("CLI") {
                TextField("Obsidian executable path (optional)", text: $cliPathOverride)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await store.refreshObsidianConnection() } }
                Text("Leave blank to use the Obsidian installer-provided CLI. Obsidian 1.12.7 or later is required for bridge installation and enablement.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Nucleic Bridge") {
                LabeledContent("Installed version") {
                    Text(installedVersion ?? "Not installed").foregroundStyle(.secondary)
                }
                Button(installedVersion == nil ? "Install Bridge" : "Update Bridge") {
                    Task { await installBridge() }
                }
                .disabled(defaultVaultID.isEmpty || actionInFlight)
                if let actionMessage {
                    Text(actionMessage).font(.caption).foregroundStyle(.secondary)
                }
                Text("The bridge is copied atomically into the selected vault and preserves its existing settings. If Obsidian's CLI is unavailable, enable “Nucleic Bridge” manually in Community Plugins.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Knowledge graph sync") {
                Toggle("Sync this project's knowledge graph", isOn: $kgSyncEnabled)
                    .onChange(of: kgSyncEnabled) { _, _ in Task { await store.refreshObsidianKnowledgeSync() } }
                TextField("Vault folder", text: $kgSyncFolder)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!kgSyncEnabled)
                    .onSubmit { Task { await store.refreshObsidianKnowledgeSync() } }
                HStack {
                    Button("Sync Now") {
                        guard let project = store.currentProject else { return }
                        Task { await store.obsidianSyncNow(for: project) }
                    }
                    .disabled(!kgSyncEnabled || store.currentProject == nil || actionInFlight)
                    if store.obsidianSyncInFlight { ProgressView().controlSize(.small) }
                }
                if let summary = store.obsidianLastSyncSummary {
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
                if store.obsidianLastSyncConflictCount > 0 {
                    Label("\(store.obsidianLastSyncConflictCount) sync conflict(s) need review.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            // Re-probe on appear, not just discover vaults: the tier is otherwise whatever the
            // launch-time probe resolved, so opening this pane after starting Obsidian showed a
            // stale "Connected via vault file access" that only the Install/Update Bridge button
            // (which re-probes as a side effect of installing) appeared to fix.
            await refreshConnection()
            await reloadVaults()
        }
    }

    @ViewBuilder private var connectionRow: some View {
        switch store.obsidianConnectionState {
        case .unconfigured:
            Label("Unconfigured", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .connecting:
            HStack { ProgressView().controlSize(.small); Text("Connecting to Obsidian…") }
        case .connected(let tier, let bridgeVersion, let obsidianVersion):
            VStack(alignment: .leading, spacing: 2) {
                connectionTierLabel(tier)
                if bridgeVersion != nil || obsidianVersion != nil {
                    Text([bridgeVersion.map { "Bridge \($0)" }, obsidianVersion.map { "Obsidian \($0)" }]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        case .obsidianNotRunning:
            statusHint("Obsidian is not running", "Open Obsidian, then refresh this pane.")
        case .cliUnavailable:
            statusHint("Obsidian CLI unavailable", "Install Obsidian 1.12.7+ or set its executable path above.")
        case .restricted:
            statusHint("Restricted mode", "Obsidian's trust prompt must allow community plugins before the bridge can connect.")
        case .incompatibleBridge(let minimum, let found):
            statusHint("Bridge \(found) is incompatible", "Update it to version \(minimum) or newer.")
        }
    }

    @ViewBuilder private func connectionTierLabel(_ tier: ObsidianCapabilityTier) -> some View {
        switch tier {
        case .bridge:
            Label("Connected via Nucleic Bridge", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .builtinCLI:
            Label("Connected via Obsidian CLI", systemImage: "terminal.fill")
                .foregroundStyle(.yellow)
        case .fileAccess:
            Label("Connected via vault file access", systemImage: "folder.fill")
                .foregroundStyle(.orange)
        case .none:
            Label("No available Obsidian capability", systemImage: "questionmark.circle.fill")
                .foregroundStyle(.secondary)
        }
    }

    private func statusHint(_ title: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Re-probes the capability tier. Deliberately `refreshObsidianTier` rather than
    /// `refreshObsidianConnection`: nothing the probe depends on has changed, so there is no reason
    /// to tear the connection down, flicker this row through "Connecting…", and cost any live
    /// `obsidian_watch` subscriber the resync signal for the gap.
    private func refreshConnection() async {
        guard enabled, !refreshInFlight else { return }
        refreshInFlight = true
        defer { refreshInFlight = false }
        await store.refreshObsidianTier()
    }

    private func reloadVaults() async {
        actionInFlight = true
        defer { actionInFlight = false }
        vaults = await store.discoverObsidianVaults()
        await refreshInstalledVersion()
    }

    /// The bundled bridge directory. NucleicCore can't see this target's resource bundle, so both
    /// the version probe and the installer take it as an argument.
    private var bridgeResources: URL? {
        Bundle.module.url(forResource: "ObsidianBridge", withExtension: nil)
    }

    private func refreshInstalledVersion() async {
        guard let vault = vaults.first(where: { $0.id == defaultVaultID }) else {
            installedVersion = nil
            return
        }
        installedVersion = await store.obsidianInstalledBridgeVersion(
            in: vault, resources: bridgeResources)
    }

    private func installBridge() async {
        guard let vault = vaults.first(where: { $0.id == defaultVaultID }),
              let resources = bridgeResources
        else { return }
        actionInFlight = true
        defer { actionInFlight = false }
        do {
            let result = try await store.installObsidianBridge(
                in: vault, resources: resources)
            switch result.enablement {
            case .enabled: actionMessage = "Installed \(result.installedVersion) and enabled the bridge."
            case .manualRequired(let message):
                actionMessage = "Installed \(result.installedVersion). \(message)"
            }
            installedVersion = result.installedVersion
        } catch {
            actionMessage = error.localizedDescription
        }
    }
}
