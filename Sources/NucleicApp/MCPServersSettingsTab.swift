import SwiftUI
import NucleicCore

/// Shared placement copy. The secrets caveat used to sit in a single footer far from the pickers it
/// warns about, so it read as boilerplate; both strings now appear beside every placement control.
enum MCPPlacementCopy {
    static let secretsCaveat =
        "Container placement passes this server’s environment, including secrets, into the sandbox process environment. Keep real keys on host placement."
    static let requiresSandbox =
        "Container placement requires a sandboxed project; this server will be skipped."
    /// Shown wherever a repo-supplied entry would otherwise get a placement picker. The registry
    /// pins these to the container and ignores a saved Host placement, so offering Host here would
    /// be offering a setting that silently does nothing.
    static let repoSuppliedContainerOnly =
        "A server defined in the repository always runs in the sandbox; it cannot be moved to host placement."
}

/// Statuses are per (session, server): a container-placed server contributes one row per session
/// that attached it, and the host bridge contributes its own. The settings pane shows one dot per
/// server, so the rows have to be collapsed — with a merge rather than
/// `Dictionary(uniqueKeysWithValues:)`, which trapped as soon as a second session attached.
enum MCPStatusMerge {
    /// Ranked so the dot reports the best thing happening anywhere: if the server is running for
    /// some session it *is* working, and a stale failure from a torn-down session shouldn't hide it.
    /// Live states outrank terminal ones; among terminal states a failure outranks a clean stop,
    /// because a failure is the one the user needs to see.
    static func rank(_ state: MCPServerStatus.State) -> Int {
        switch state {
        case .running: 5
        case .starting: 4
        case .failed: 3
        case .missingRuntime: 2
        case .stopped: 1
        case .idle: 0
        }
    }

    static func preferred(_ lhs: MCPServerStatus, _ rhs: MCPServerStatus) -> MCPServerStatus {
        if rank(rhs.state) != rank(lhs.state) { return rank(rhs.state) > rank(lhs.state) ? rhs : lhs }
        // Same state: keep a stable winner so the dot doesn't flicker between equal rows.
        return rhs.id < lhs.id ? rhs : lhs
    }

    static func byServerID(_ statuses: [MCPServerStatus]) -> [String: MCPServerStatus] {
        Dictionary(statuses.map { ($0.serverID, $0) }, uniquingKeysWith: preferred)
    }
}

/// Presentation for entries Nucleic found in a repository rather than in its own registry. These
/// are never launched on discovery: a checked-in `.mcp.json` is code from whoever wrote the repo,
/// so it is shown for review and only runs once the user enables it, and only while the file still
/// hashes to what they approved.
enum MCPRepoSourced {
    static let sources: Set<MCPServerSource> = [.mcpJSON, .claudeProject]

    enum Trust: Equatable {
        case notEnabled
        case trusted
        /// Enabled once, but the entry changed since — needs another look before it runs again.
        case changed
        /// Enabled, but one of the two hashes is missing, so there is nothing to compare.
        case needsReview
    }

    static func trust(config: MCPServerConfig, override: MCPServerOverride?) -> Trust {
        guard override?.enabled == true else { return .notEnabled }
        // Both hashes have to exist. `nil == nil` is true, so comparing the optionals directly used
        // to report "trusted" for an entry with no hash on either side — while the registry's own
        // guard drops exactly that entry, leaving Settings claiming a server was running when it
        // never started.
        guard let trusted = override?.trustedContentHash, let current = config.sourceContentHash
        else { return .needsReview }
        return trusted == current ? .trusted : .changed
    }

    static func statusText(config: MCPServerConfig, override: MCPServerOverride?) -> String {
        switch trust(config: config, override: override) {
        case .notEnabled: "Found in \(foundIn(config)) — review and enable"
        case .trusted: "Enabled from \(foundIn(config))"
        case .changed: "\(foundIn(config)) changed since trusted — review again"
        case .needsReview: "No reviewed content recorded for \(foundIn(config)) — turn this off and on to review it"
        }
    }

    static func foundIn(_ config: MCPServerConfig) -> String {
        switch config.source {
        case .mcpJSON:
            config.cwd.map { "\($0)/.mcp.json" } ?? ".mcp.json"
        case .claudeProject:
            config.cwd.map { "~/.claude.json (\($0))" } ?? "~/.claude.json"
        default:
            config.cwd ?? ""
        }
    }

    /// What the user reviews before enabling: the command line verbatim, and the *names* of the
    /// environment variables or headers the entry would set. Values are deliberately withheld —
    /// a repo file can inline a token, and the settings pane is not the place to display it.
    static func reviewDetail(_ config: MCPServerConfig) -> String {
        switch config.transport {
        case .stdio(let command, let args, let env):
            var text = "stdio · \(command) \(MCPServerEditorLogic.formatArguments(args))"
                .trimmingCharacters(in: .whitespaces)
            if !env.isEmpty { text += " · env: \(env.keys.sorted().joined(separator: ", "))" }
            return text
        case .http(let url, let headers):
            var text = "HTTP · \(url.absoluteString)"
            if !headers.isEmpty {
                text += " · headers: \(headers.keys.sorted().joined(separator: ", "))"
            }
            return text
        }
    }

    /// Repo-sourced entries grouped under the project they were found in, so a machine with a dozen
    /// checkouts doesn't present one flat list of same-named servers.
    static func grouped(
        _ configs: [MCPServerConfig],
        projectNames: [UUID: String]
    ) -> [(title: String, servers: [MCPServerConfig])] {
        let repo = configs.filter { sources.contains($0.source) }
        return Dictionary(grouping: repo) { config in
            config.projectID.flatMap { projectNames[$0] } ?? "Other repositories"
        }
        .map { (title: $0.key, servers: $0.value.sorted { ($0.name, $0.id) < ($1.name, $1.id) }) }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }
}

struct MCPServersSettingsTab: View {
    @Environment(AppStore.self) private var store
    @State private var owned: [MCPServerConfig] = []
    @State private var imported: MCPImportResult = .init(configs: [], warnings: [])
    @State private var overrides: [String: MCPServerOverride] = [:]
    @State private var statuses: [String: MCPServerStatus] = [:]
    @State private var projectNames: [UUID: String] = [:]
    @State private var selected: MCPServerConfig?
    @State private var presentingEditor = false
    @State private var result: String?
    @State private var error: String?

    var body: some View {
        Form {
            Section("Nucleic servers") {
                if owned.isEmpty { Text("No Nucleic-managed MCP servers yet.").foregroundStyle(.secondary) }
                ForEach(owned) { server in ownedRow(server) }
                Button { selected = nil; presentingEditor = true } label: { Label("Add MCP Server", systemImage: "plus") }
            }
            importedSection("From Claude Code", servers: imported.configs.filter { $0.source == .claudeUser })
            importedSection("From Codex", servers: imported.configs.filter { $0.source == .codex })
            ForEach(MCPRepoSourced.grouped(imported.configs, projectNames: projectNames), id: \.title) { group in
                Section("Found in \(group.title)") {
                    ForEach(group.servers) { server in repoSourcedRow(server) }
                    Text("Servers defined in a repository stay off until you review and enable them here. Enabling trusts the file exactly as it reads now.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if !imported.warnings.isEmpty {
                Section("Import warnings") { ForEach(imported.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) } }
            }
        }
        .formStyle(.grouped)
        .task { await refresh(); while !Task.isCancelled { try? await Task.sleep(for: .seconds(2)); await refreshStatuses() } }
        .sheet(isPresented: $presentingEditor, onDismiss: { Task { await refresh() } }) { MCPServerEditorSheet(existing: selected) }
        .alert("MCP Server", isPresented: Binding(get: { result != nil || error != nil }, set: { if !$0 { result = nil; error = nil } })) { Button("OK", role: .cancel) {} } message: { Text(result ?? error ?? "") }
    }

    private func ownedRow(_ server: MCPServerConfig) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                statusDot(statuses[server.id]); Text(server.name).bold(); Spacer()
                Toggle("Enabled", isOn: Binding(get: { server.enabled }, set: { enabled in updateOwned(server, enabled: enabled) })).labelsHidden()
            }
            Text(summary(server)).font(.caption).foregroundStyle(.secondary)
            HStack {
                Picker("Placement", selection: Binding(get: { server.placement }, set: { placement in updateOwned(server, placement: placement) })) { placementOptions }.labelsHidden()
                Picker("Approval", selection: Binding(get: { server.approvalMode }, set: { approval in updateOwned(server, approval: approval) })) { approvalOptions }.labelsHidden()
                Spacer(); Button("Test") { Task { await test(server) } }; Button("Edit") { selected = server; presentingEditor = true }; Button("Remove", role: .destructive) { Task { await remove(server) } }
            }
            placementFootnote
        }.padding(.vertical, 4)
    }

    @ViewBuilder private func importedSection(_ title: String, servers: [MCPServerConfig]) -> some View {
        Section(title) {
            if servers.isEmpty { Text("No imported servers found.").foregroundStyle(.secondary) }
            ForEach(servers) { server in importedRow(server) }
        }
    }

    private func importedRow(_ server: MCPServerConfig) -> some View {
        let override = overrides[server.id]
        return VStack(alignment: .leading, spacing: 5) {
            HStack { statusDot(statuses[server.id]); Text(server.name).bold() }
            Text(summary(server)).font(.caption).foregroundStyle(.secondary)
            Text(revealHint(server.source)).font(.caption2).foregroundStyle(.secondary)
            HStack {
                Toggle("Enabled", isOn: Binding(get: { override?.enabled ?? server.enabled }, set: { setOverride(server, enabled: $0, placement: override?.placement, approval: override?.approvalMode) }))
                Picker("Placement", selection: Binding(get: { override?.placement ?? server.placement }, set: { setOverride(server, enabled: override?.enabled, placement: $0, approval: override?.approvalMode) })) { placementOptions }
                Picker("Approval", selection: Binding(get: { override?.approvalMode ?? server.approvalMode }, set: { setOverride(server, enabled: override?.enabled, placement: override?.placement, approval: $0) })) { approvalOptions }
                Button("Reset") { Task { try? await store.mcpRegistry.clearOverride(serverID: server.id); await refresh() } }.disabled(override == nil)
            }
            placementFootnote
        }.padding(.vertical, 4)
    }

    /// A repo-sourced entry: review copy first, then an Enable toggle that records the hash the
    /// user approved. Flipping it off clears that trust, so re-enabling later re-reviews the file.
    private func repoSourcedRow(_ server: MCPServerConfig) -> some View {
        let override = overrides[server.id]
        let trust = MCPRepoSourced.trust(config: server, override: override)
        return VStack(alignment: .leading, spacing: 5) {
            HStack { statusDot(statuses[server.id]); Text(server.name).bold() }
            Text(MCPRepoSourced.statusText(config: server, override: override))
                .font(.caption)
                .foregroundStyle(
                    trust == .changed || trust == .needsReview
                        ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            Text(MCPRepoSourced.reviewDetail(server)).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Toggle("Enabled", isOn: Binding(get: { trust == .trusted }, set: { setTrust(server, enabled: $0) }))
                // No placement picker: the registry pins a repo-supplied entry to the container, so
                // the only honest control here is none at all.
                Text("Runs in the sandbox").font(.caption).foregroundStyle(.secondary)
                Picker("Approval", selection: Binding(get: { override?.approvalMode ?? server.approvalMode }, set: { setOverride(server, enabled: override?.enabled, placement: override?.placement, approval: $0, trustedContentHash: override?.trustedContentHash) })) { approvalOptions }
                Button("Reset") { Task { try? await store.mcpRegistry.clearOverride(serverID: server.id); await refresh() } }.disabled(override == nil)
            }
            repoPlacementFootnote
        }.padding(.vertical, 4)
    }

    /// The repo-sourced counterpart of ``placementFootnote``. It drops the "keep real keys on host
    /// placement" advice, which is not advice a user can act on for an entry that cannot leave the
    /// container.
    private var repoPlacementFootnote: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(MCPPlacementCopy.repoSuppliedContainerOnly)
            Text(MCPPlacementCopy.requiresSandbox)
        }.font(.caption2).foregroundStyle(.secondary)
    }

    /// Shown beside every placement picker rather than once at the bottom of the pane.
    private var placementFootnote: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(MCPPlacementCopy.requiresSandbox)
            Text(MCPPlacementCopy.secretsCaveat)
        }.font(.caption2).foregroundStyle(.secondary)
    }

    private var placementOptions: some View { Group { Text("Host").tag(MCPServerPlacement.host); Text("Container").tag(MCPServerPlacement.container) } }
    private var approvalOptions: some View { Group { Text("Gated").tag(MCPServerApprovalMode.gated); Text("Auto-allow").tag(MCPServerApprovalMode.autoAllow) } }
    private func summary(_ server: MCPServerConfig) -> String { switch server.transport { case .stdio(let command, let args, _): "stdio · \(command) \(MCPServerEditorLogic.formatArguments(args))"; case .http(let url, _): "HTTP · \(url.absoluteString)" } }
    private func revealHint(_ source: MCPServerSource) -> String { switch source { case .claudeUser: "Imported from ~/.claude.json"; case .claudeProject: "Imported from this project’s Claude config"; case .mcpJSON: "Imported from .mcp.json"; case .codex: "Imported from ~/.codex/config.toml"; case .nucleic: "" } }
    private func statusDot(_ status: MCPServerStatus?) -> some View { Circle().fill(status?.state == .running ? .green : status?.state == .failed ? .red : .secondary).frame(width: 8, height: 8).overlay { if let count = status?.toolCount { Text("\(count)").font(.caption2).offset(x: 18) } } }

    private func refresh() async {
        do {
            owned = try await store.mcpRegistry.servers()
            overrides = Dictionary(try await store.mcpRegistry.overrides().map { ($0.serverID, $0) },
                uniquingKeysWith: { _, later in later })
            projectNames = store.mcpProjectNames()
            imported = await store.mcpImportedServers(projectID: nil)
            await refreshStatuses()
        } catch { self.error = error.localizedDescription }
    }

    private func refreshStatuses() async { statuses = MCPStatusMerge.byServerID(await store.mcpStatuses()) }
    private func updateOwned(_ server: MCPServerConfig, enabled: Bool? = nil, placement: MCPServerPlacement? = nil, approval: MCPServerApprovalMode? = nil) { Task { do { var value = server; if let enabled { value.enabled = enabled }; if let placement { value.placement = placement }; if let approval { value.approvalMode = approval }; try await store.mcpRegistry.upsert(value); await refresh() } catch { self.error = error.localizedDescription } } }

    private func setOverride(_ server: MCPServerConfig, enabled: Bool?, placement: MCPServerPlacement?, approval: MCPServerApprovalMode?, trustedContentHash: String? = nil) {
        Task {
            do {
                var value = MCPServerOverride(serverID: server.id, enabled: enabled, placement: placement, approvalMode: approval)
                value.trustedContentHash = trustedContentHash
                try await store.mcpRegistry.setOverride(value)
                await refresh()
            } catch { self.error = error.localizedDescription }
        }
    }

    /// Enabling records the hash the user just reviewed; disabling drops it so the next enable is a
    /// fresh review rather than a silent re-trust of whatever the file says by then.
    private func setTrust(_ server: MCPServerConfig, enabled: Bool) {
        let override = overrides[server.id]
        setOverride(server, enabled: enabled, placement: override?.placement, approval: override?.approvalMode,
            trustedContentHash: enabled ? server.sourceContentHash : nil)
    }

    private func remove(_ server: MCPServerConfig) async { do { try await store.mcpRegistry.remove(id: server.id); await refresh() } catch { self.error = error.localizedDescription } }
    private func test(_ server: MCPServerConfig) async { do { let value = try await store.mcpTestConnection(server); result = "\(value.info.name) \(value.info.version ?? "unknown") — \(value.tools.count) tools" } catch { self.error = error.localizedDescription } }
}
