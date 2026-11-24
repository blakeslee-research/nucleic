import Foundation
import HydrangeaMesh
import HydrangeaNode
import HydrangeaProtocol

// Track S, S3: Nucleic per-project settings shared across the owner's Macs
// (hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §6). The SDK carries a schema-blind record per
// repo identity (`SharedProjectSettingsRecord`, the `org.hydrangea.project.settings` live view);
// this file is the app side: which `Project` fields are shared, how they map to and from a record,
// and the rules for applying what arrives.
//
// - A user-facing edit publishes the fields it changed: `updateProject(_:publishShared:)` hands
//   them to `noteSharedProjectSettingsEdit`. Every other write passes `publishShared: false`: a
//   remote arrival, a confirmed held setting, and a dispatch adopting `sshOverCloudflared`.
// - An incoming record is folded into the ledger whether or not a project matches it. It applies
//   per field, the newest clock across every record whose identity matches a registered project.
//   No match keeps it dormant until the repo is registered. S3 never creates a project.
// - A fork and its upstream share a root commit, so their records' keys collide. Neither ever
//   writes into or applies the other's record: whichever repo holds the key first keeps it, and
//   the other shares nothing and logs `identity-conflict`.
// - A branch field (`defaultBranch`, `autoShipBranch`, `nvrsion.trunkBranch`) applies only when
//   the ref exists in the local repo, else it waits.
// - `setupScript` and `nvrsion.prelandHook` run code. They travel, and a new or changed one is held
//   in a persisted list until the user confirms it on this Mac.
// - A change that widens what agents may do here is held the same way, and a narrowing one applies
//   at once: `sandbox.enabled` turning off, `sandbox.image` set or changed, `autoShipBranch` set or
//   retargeted, `suppressPushPRPrompt` turning on, and `mcp.overrides` under which a server becomes
//   launchable, auto-allowed or host-placed, as `MCPServerRegistry` resolves it on this Mac.
// - Local-only fields (`sandbox.allowHostExec`, `sandbox.perSessionContainers`, `worktreeBase`,
//   `obsidian`, `resuscitationOptOut`) are not in `SharedProjectSettingsFields.policy`, so the
//   ledger cannot publish them even if handed them.
// - The state belongs to one owner device ID: a new identity (Settings ▸ Hydrangea ▸ Reset) starts
//   it over, as does `resetSharedProjectSettings`.
// - `nucleic.sharedState.projectSettings` (default on) turns all of it off, the peer views too.

/// The shared field table: wire names, the mapping to `Project`, and the rules for applying.
enum SharedProjectSettingsFields {
    static let defaultBranch = "defaultBranch"
    static let autoShipBranch = "autoShipBranch"
    static let suppressPushPRPrompt = "suppressPushPRPrompt"
    static let defaultBackend = "defaultBackend"
    static let sandboxEnabled = "sandbox.enabled"
    static let sandboxImage = "sandbox.image"
    static let sandboxIdleTimeoutSeconds = "sandbox.idleTimeoutSeconds"
    static let sandboxSSHOverCloudflared = "sandbox.sshOverCloudflared"
    static let nvrsionEnabled = "nvrsion.enabled"
    static let nvrsionTrunkBranch = "nvrsion.trunkBranch"
    static let nvrsionPrelandHook = "nvrsion.prelandHook"
    static let nvrsionKeepWarmIdleSeconds = "nvrsion.keepWarmIdleSeconds"
    static let setupPolicy = "setupPolicy"
    static let setupScript = "setupScript"
    static let mcpOverrides = "mcp.overrides"

    static let shared: [String] = [
        defaultBranch, autoShipBranch, suppressPushPRPrompt, defaultBackend, sandboxEnabled,
        sandboxImage, sandboxIdleTimeoutSeconds, sandboxSSHOverCloudflared, nvrsionEnabled,
        nvrsionTrunkBranch, nvrsionPrelandHook, nvrsionKeepWarmIdleSeconds, setupPolicy, setupScript,
        mcpOverrides,
    ]

    /// Run code on the receiving Mac: held until confirmed there (plan §9, owner decision 2026-11-01).
    static let executable: Set<String> = [setupScript, nvrsionPrelandHook]

    /// Changes that widen what agents may do on the receiving Mac: held there like an executable
    /// entry, while the opposite change (a narrowing) applies at once. `mcp.overrides` is not
    /// here: whether its value widens depends on the servers each Mac configures, so `reconcile`
    /// resolves it with the registry (`AppStore.sharedMCPOverridesWiden`).
    static let widening: [String: SharedProjectSettingsWidening] = [
        // Off moves the project's agents out of the container onto the host.
        sandboxEnabled: .leaves(.bool(true)),
        // Any registry reference is pulled and run here; clearing it returns to the bundled image.
        sandboxImage: .set,
        // Where autoship lands each session's work, the push token included; clearing it returns
        // to merging into `defaultBranch`.
        autoShipBranch: .set,
        // Hides the pull-request suggestion after an autoship push.
        suppressPushPRPrompt: .becomes(.bool(true)),
    ]

    /// Never published, whatever a caller passes. Listed for the record and for the tests; the
    /// ledger's policy is what enforces it.
    static let localOnly: [String] = [
        "sandbox.allowHostExec", "sandbox.perSessionContainers", "worktreeBase", "obsidian",
        "resuscitationOptOut",
    ]

    /// Fields naming a git branch of the repo: applied only once the ref exists locally.
    static let branchFields: Set<String> = [defaultBranch, autoShipBranch, nvrsionTrunkBranch]

    static let policy = SharedProjectSettingsPolicy(
        shared: Set(shared), executable: executable, widening: widening)

    /// Why a held field waits, for the log line and the held list.
    static func heldReason(_ field: String) -> String {
        executable.contains(field) ? "executable" : "widens authority"
    }

    /// What a new project holds, to tell a field the user never touched from one they set.
    private static let pristine = Project(name: "", rootPath: "", defaultBranch: GitRef("main"))

    private static func string(_ value: String?) -> JSONValue {
        value.map { JSONValue.string($0) } ?? .null
    }

    static func identity(of descriptor: ProjectDescriptor) -> SharedProjectIdentity {
        SharedProjectIdentity(
            rootCommitSHA: descriptor.rootCommitSHA, normalizedRemote: descriptor.normalizedRemote)
    }

    /// Every shared field of `project` as a wire value. `mcp.overrides` leaves out
    /// `trustedContentHash`: that is a trust decision made on this Mac, not a setting.
    static func values(of project: Project) -> [String: JSONValue] {
        let sandbox = project.sandbox
        let nvrsion = project.nvrsion
        var values: [String: JSONValue] = [
            defaultBranch: .string(project.defaultBranch.value),
            autoShipBranch: string(project.autoShipBranch?.value),
            suppressPushPRPrompt: .bool(project.suppressPushPRPrompt),
            defaultBackend: string(project.defaultBackend?.rawValue),
            sandboxEnabled: .bool(sandbox?.enabled ?? false),
            sandboxImage: string(sandbox?.image),
            sandboxIdleTimeoutSeconds: .number(
                Double(sandbox?.idleTimeoutSeconds ?? ProjectSandbox.defaultIdleTimeoutSeconds)),
            sandboxSSHOverCloudflared: .bool(sandbox?.sshOverCloudflared ?? false),
            nvrsionEnabled: .bool(nvrsion?.enabled ?? false),
            nvrsionTrunkBranch: .string(nvrsion?.trunkBranch ?? ProjectNvrsion.defaultTrunkBranch),
            nvrsionPrelandHook: string(nvrsion?.prelandHook),
            nvrsionKeepWarmIdleSeconds: .number(
                Double(nvrsion?.keepWarmIdleSeconds ?? ProjectNvrsion.defaultKeepWarmIdleSeconds)),
            setupPolicy: .string(project.setupPolicy.rawValue),
            setupScript: string(project.setupScript),
        ]
        let overrides = (project.mcp?.overrides ?? []).sorted { $0.serverID < $1.serverID }.map {
            (override: MCPServerOverride) -> MCPServerOverride in
            var copy = override
            copy.trustedContentHash = nil
            return copy
        }
        values[mcpOverrides] =
            (try? JSONValue(parsing: JSONEncoder().encode(overrides))) ?? .array([])
        return values
    }

    /// A new project's value for a field: what a contested clock-zero fill is put back to.
    static func defaultValue(_ field: String) -> JSONValue? {
        values(of: pristine)[field]
    }

    /// Whether moving from the `before` to the `after` resolution of a project's MCP servers
    /// widens agent authority: a server that becomes launchable, auto-allowed or host-placed. Both
    /// come from `MCPServerRegistry` itself, so global overrides, the repo trust gate, the refusal
    /// to place a repo-supplied server on the host and name precedence all count. An override for
    /// a server this Mac does not configure widens when it asks for any of those, since it takes
    /// effect the moment such a server appears here.
    static func mcpWidens(
        before: [MCPServerConfig], after: [MCPServerConfig], overrides: [MCPServerOverride],
        configured: Set<String>
    ) -> Bool {
        let was = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for server in after {
            guard let old = was[server.id] else { return true }
            if server.approvalMode == .autoAllow, old.approvalMode != .autoAllow { return true }
            if server.placement == .host, old.placement != .host { return true }
        }
        return overrides.contains { override in
            !configured.contains(override.serverID)
                && (override.enabled == true || override.approvalMode == .autoAllow
                    || override.placement == .host)
        }
    }

    /// The local value of a field and whether it still holds a new project's default (a clock-zero
    /// value only fills a field left at it). `defaultBranch` has no default: a repo always has one.
    static func current(_ field: String, in project: Project) -> (value: JSONValue, isDefault: Bool) {
        let value = values(of: project)[field] ?? .null
        if field == defaultBranch { return (value, false) }
        return (value, value == values(of: pristine)[field])
    }

    /// The values a Mac seeds at clock zero: a field left at its default says nothing.
    static func seedValues(of project: Project) -> [String: JSONValue] {
        values(of: project).filter { field, _ in
            field == defaultBranch || !current(field, in: project).isDefault
        }
    }

    /// The branch a branch field names, or nil when it names none (cleared, or the push token).
    static func branchName(_ field: String, _ value: JSONValue) -> String? {
        guard branchFields.contains(field), let name = value.stringValue, !name.isEmpty,
            name != ShipDestination.pushToken
        else { return nil }
        return name
    }

    /// A whole number within `range`, or nil. JSON numbers are doubles and `Int(_:)` traps on one
    /// it cannot hold, so a peer's `1e300` (or `Infinity`, which ProtocolJSON reads as a number) is
    /// refused here.
    private static func integer(_ value: JSONValue, in range: ClosedRange<Int>) -> Int? {
        guard let number = value.numberValue, number.isFinite, number == number.rounded(),
            number >= Double(range.lowerBound), number <= Double(range.upperBound)
        else { return nil }
        return Int(number)
    }

    /// Write one field of `project`. False when the value is not one this build can read (a wrong
    /// type, an unknown backend), so a newer peer's value is skipped, never repaired.
    static func apply(_ value: JSONValue, field: String, to project: inout Project) -> Bool {
        func newSandbox() -> ProjectSandbox {
            // A sandbox this change creates must not turn host execution on: `allowHostExec` is a
            // local-only security setting and its absent-value default is off.
            project.sandbox ?? ProjectSandbox(allowHostExec: false)
        }
        // H3 round 6d (honest-use review H1-5): a stored sandbox value makes the project's folders agent-writable for
        // Nucleic's git for good. A peer's field that leaves a project with no value exactly as no value reads (sandbox
        // off, no image, the default idle time, SSH over cloudflared off: the wire form of nil) is applied by keeping
        // nil; a value that differs (a sandbox switched on, an image, another idle time, SSH over cloudflared on) is
        // stored as before. A project that already has a value takes every field as before.
        // H3 round 6e (review C-7): "SSH over cloudflared" has no effect while the sandbox is off (it is read only through
        // `effectiveSandbox`), so for a project with no value it alone never creates one while the result stays off.
        func storeSandbox(_ sandbox: ProjectSandbox) {
            if project.sandbox == nil {
                var asNoValueReads = sandbox
                if !asNoValueReads.enabled { asNoValueReads.sshOverCloudflared = false }
                if asNoValueReads == ProjectSandbox(allowHostExec: false) { return }
            }
            project.sandbox = sandbox
        }
        func newNvrsion() -> ProjectNvrsion { project.nvrsion ?? ProjectNvrsion() }
        switch field {
        case defaultBranch:
            guard let name = value.stringValue, !name.isEmpty else { return false }
            project.defaultBranch = GitRef(name)
        case autoShipBranch:
            if value == .null {
                project.autoShipBranch = nil
            } else if let name = value.stringValue, !name.isEmpty {
                project.autoShipBranch = GitRef(name)
            } else {
                return false
            }
        case suppressPushPRPrompt:
            guard let flag = value.boolValue else { return false }
            project.suppressPushPRPrompt = flag
        case defaultBackend:
            if value == .null {
                project.defaultBackend = nil
            } else if let raw = value.stringValue, let backend = BackendID(rawValue: raw) {
                project.defaultBackend = backend
            } else {
                return false
            }
        case sandboxEnabled:
            guard let flag = value.boolValue else { return false }
            var sandbox = newSandbox()
            sandbox.enabled = flag
            storeSandbox(sandbox)
        case sandboxImage:
            var sandbox = newSandbox()
            if value == .null {
                sandbox.image = nil
            } else if let image = value.stringValue {
                sandbox.image = image
            } else {
                return false
            }
            storeSandbox(sandbox)
        case sandboxIdleTimeoutSeconds:
            guard let seconds = integer(value, in: 1...Int(Int32.max)) else { return false }
            var sandbox = newSandbox()
            sandbox.idleTimeoutSeconds = seconds
            storeSandbox(sandbox)
        case sandboxSSHOverCloudflared:
            guard let flag = value.boolValue else { return false }
            var sandbox = newSandbox()
            sandbox.sshOverCloudflared = flag
            storeSandbox(sandbox)
        case nvrsionEnabled:
            guard let flag = value.boolValue else { return false }
            var nvrsion = newNvrsion()
            nvrsion.enabled = flag
            project.nvrsion = nvrsion
        case nvrsionTrunkBranch:
            guard let name = value.stringValue,
                !name.trimmingCharacters(in: .whitespaces).isEmpty
            else { return false }
            var nvrsion = newNvrsion()
            nvrsion.trunkBranch = name
            project.nvrsion = nvrsion
        case nvrsionPrelandHook:
            var nvrsion = newNvrsion()
            if value == .null {
                nvrsion.prelandHook = nil
            } else if let hook = value.stringValue {
                nvrsion.prelandHook = hook
            } else {
                return false
            }
            project.nvrsion = nvrsion
        case nvrsionKeepWarmIdleSeconds:
            guard let seconds = integer(value, in: 0...Int(Int32.max)) else { return false }
            var nvrsion = newNvrsion()
            nvrsion.keepWarmIdleSeconds = seconds
            project.nvrsion = nvrsion
        case setupPolicy:
            guard let raw = value.stringValue, let policy = SetupPolicy(rawValue: raw) else {
                return false
            }
            project.setupPolicy = policy
        case setupScript:
            if value == .null {
                project.setupScript = nil
            } else if let script = value.stringValue {
                project.setupScript = script
            } else {
                return false
            }
        case mcpOverrides:
            guard case .array = value,
                let data = try? JSONEncoder().encode(value),
                let incoming = try? JSONDecoder().decode([MCPServerOverride].self, from: data)
            else { return false }
            // Each Mac keeps its own trust decisions: carry the local hash over by server.
            let trusted = Dictionary(
                (project.mcp?.overrides ?? []).compactMap { override in
                    override.trustedContentHash.map { (override.serverID, $0) }
                }, uniquingKeysWith: { first, _ in first })
            let merged = incoming.map { (override: MCPServerOverride) -> MCPServerOverride in
                var copy = override
                copy.trustedContentHash = trusted[override.serverID]
                return copy
            }
            project.mcp = merged.isEmpty ? nil : ProjectMCPConfiguration(overrides: merged)
        default:
            return false
        }
        return true
    }
}

/// A shared setting waiting for this Mac's user to allow it: it runs code, or it widens what
/// agents may do here.
public struct HeldSharedProjectSetting: Identifiable, Sendable, Equatable {
    public var id: String { "\(projectID.rawValue)/\(field)" }
    public let projectID: ProjectID
    public let projectName: String
    /// `setupScript` or `nvrsion.prelandHook` (they run code), or a widening change to
    /// `sandbox.enabled`, `sandbox.image`, `autoShipBranch`, `suppressPushPRPrompt` or
    /// `mcp.overrides`.
    public let field: String
    /// `executable` or `widens authority`.
    public let reason: String
    /// The value as the other Mac set it, in its wire form (`mcp.overrides` is an array of
    /// overrides); `null` clears the field.
    public let value: JSONValue
    /// The Mac that wrote it (first 16 characters of its device ID).
    public let device: String
    /// The paired Mac it arrived from, when that is known and is not the writer: a third Mac
    /// relayed it (first 16 characters).
    public let via: String?
    public let heldAt: Date
}

/// A shared field applied here from another Mac, for the Mesh Viewer's attribution list.
public struct AppliedSharedProjectSetting: Identifiable, Sendable, Equatable {
    public var id: String { "\(projectID.rawValue)/\(field)" }
    public let projectID: ProjectID
    public let projectName: String
    public let field: String
    /// The Mac that wrote it (first 16 characters of its device ID).
    public let device: String
    /// When it was written, by that Mac's clock.
    public let at: Date
}

/// The persisted state: the ledger, this install's incarnation, what was last acted on per field,
/// and the held entries. `<dataRoot>/shared-state/v1/project-settings.json`, `0600`, written with
/// ProtocolJSON.
@MainActor
final class SharedProjectSettingsStore {
    struct HeldEntry: Codable, Equatable, Sendable {
        var projectID: String
        var field: String
        var entry: SharedProjectSettingsEntry
        var heldAt: Date
        /// The paired Mac the entry arrived from: the transport's device, which is not
        /// `entry.device` when a third Mac relayed it. Nil when it arrived before this launch.
        var source: String?
    }

    struct State: Codable, Equatable, Sendable {
        var ledger = SharedProjectSettingsLedger()
        var incarnation = UUID().uuidString
        var applied: [String: [String: SharedProjectSettingsStamp]] = [:]
        var held: [HeldEntry] = []
        var seeded: Set<String> = []
        /// The owner device ID this state was built under. Another one starts it over.
        var deviceID: String?
        /// The stamp of each held entry the user dismissed, per project and field: acted on, never
        /// applied. Optional so a state written before it existed still reads.
        var dismissed: [String: [String: SharedProjectSettingsStamp]]?
    }

    static let shared = SharedProjectSettingsStore(
        url: NucleicPaths.dataRoot.appendingPathComponent("shared-state/v1/project-settings.json"))

    /// How long a change from a received page waits to be written, so a snapshot's pages share
    /// one write. A user's edit, a confirmation and an apply are written at once.
    static let saveDelay: Duration = .seconds(2)
    /// The most delivery sources remembered; past it the memory starts over.
    static let sourceMemory = 8192

    let url: URL
    var state: State
    /// Not persisted: log-once memory, the reconcile re-entrancy guard, the peer views, the
    /// pending write, and the paired Mac each recent stamp arrived from.
    var logged: Set<String> = []
    var reconcileFingerprint = ""
    var lastReconcile = Date.distantPast
    var reconciling = false
    var reconcileAgain = false
    var peerTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    var pendingSave: Task<Void, Never>?
    var sources: [SharedProjectSettingsStamp: String] = [:]
    var log: (String) -> Void = { print($0) }

    init(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else {
            state = State()
            return
        }
        do {
            state = try ProtocolJSON.decode(State.self, from: Data(contentsOf: url))
        } catch {
            // Never start over silently: keep the unreadable file beside the new one, and say so.
            state = State()
            let copy = url.deletingLastPathComponent().appendingPathComponent(
                "\(url.lastPathComponent).unreadable-\(Int64(Date().timeIntervalSince1970 * 1000))")
            let kept = (try? FileManager.default.copyItem(at: url, to: copy)) != nil
            log(
                "shared-state: project-settings state unreadable (\(error.localizedDescription)); "
                    + (kept ? "kept a copy as \(copy.lastPathComponent)" : "could not keep a copy")
                    + ", starting empty")
        }
    }

    func save() {
        pendingSave?.cancel()
        pendingSave = nil
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        do {
            try ProtocolJSON.encode(state).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            logOnce(
                "save-failed",
                "shared-state: project-settings state not saved (\(error.localizedDescription))")
        }
    }

    /// Save once, soon, however many pages arrive meanwhile.
    func scheduleSave() {
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: SharedProjectSettingsStore.saveDelay)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// Start over under `deviceID`: a new ledger, incarnation and seeding, nothing applied or held.
    func reset(deviceID: String?) {
        state = State()
        state.deviceID = deviceID
        sources = [:]
        logged = []
        reconcileFingerprint = ""
        save()
    }

    /// Remember the paired Mac `records` arrived from, as the source of an entry later held.
    func noteSources(_ records: [SharedProjectSettingsRecord], from deviceID: String) {
        if sources.count > Self.sourceMemory { sources = [:] }
        for record in records {
            for entry in record.fields.values where sources[entry.stamp] == nil {
                sources[entry.stamp] = deviceID
            }
        }
    }

    /// Log a line once per `key` for the life of the process.
    func logOnce(_ key: String, _ line: String) {
        guard logged.insert(key).inserted else { return }
        log(line)
    }
}

extension AppStore {
    // MARK: Delegate hooks (HydrangeaConvergenceHostDelegate)

    /// The records this Mac publishes: one per repo it holds settings for. The node re-reads this
    /// every few seconds per open view, so it is also where projects registered since the last
    /// read are seeded and matched against records that had been waiting for them.
    public func sharedProjectSettingsRecords() async -> [SharedProjectSettingsRecord] {
        guard SharedStateSettings.projectSettingsEnabled() else {
            stopSharedProjectSettingsPeers()
            return []
        }
        guard let current = sharedProjectSettingsStore() else { return [] }
        let store = current.store
        await seedSharedProjectSettings(store: store, deviceID: current.deviceID)
        let fingerprint = projects.filter { !$0.isArchived }
            .map { "\($0.id.rawValue)|\($0.rootPath)" }.sorted().joined(separator: ";")
        let due = fingerprint != store.reconcileFingerprint
            || (!store.state.ledger.records.isEmpty
                && Date().timeIntervalSince(store.lastReconcile) > 30)
        if due {
            store.reconcileFingerprint = fingerprint
            await reconcileSharedProjectSettings()
        }
        return store.state.ledger.published
    }

    /// Another Mac's records, from `deviceID`, the paired Mac the view is open on. They enter the
    /// ledger even when no project matches yet.
    public func applySharedProjectSettings(
        _ records: [SharedProjectSettingsRecord], from deviceID: String
    ) async {
        guard SharedStateSettings.projectSettingsEnabled() else {
            stopSharedProjectSettingsPeers()
            return
        }
        guard let current = sharedProjectSettingsStore() else { return }
        let store = current.store
        let report = store.state.ledger.absorb(
            records, nowMS: sharedProjectSettingsNowMS(), device: current.deviceID)
        logSharedProjectSettingsAbsorb(report, from: deviceID)
        guard !report.changed.isEmpty || !report.evicted.isEmpty else { return }
        let changed = Set(report.changed)
        store.noteSources(records.filter { changed.contains($0.key) }, from: deviceID)
        store.scheduleSave()
        await reconcileSharedProjectSettings()
    }

    /// The store, once the node has an identity. Started over when the owner device ID it was
    /// built under has changed: Settings ▸ Hydrangea ▸ Reset mints a new identity, and what the old
    /// one wrote, adopted, applied or held is not this device's.
    private func sharedProjectSettingsStore() -> (store: SharedProjectSettingsStore, deviceID: String)? {
        guard let deviceID = hydrangeaOwnerDeviceIDProvider.value() else { return nil }
        let store = SharedProjectSettingsStore.shared
        if store.state.deviceID != deviceID {
            if store.state.deviceID == nil {
                store.state.deviceID = deviceID
                store.save()
            } else {
                store.reset(deviceID: deviceID)
                store.log("shared-state: project-settings state cleared (device identity changed)")
            }
        }
        return (store, deviceID)
    }

    private func sharedProjectSettingsNowMS() -> Int64 {
        Int64(now().timeIntervalSince1970 * 1000)
    }

    /// Forget the shared project settings state: the ledger, what was applied and held, the seeding
    /// and the incarnation, and stop the peer views. For leaving the mesh; a Hydrangea reset is
    /// caught on its own, by the owner device ID changing. Project values stay as they are, and the
    /// next records read seeds them afresh.
    public func resetSharedProjectSettings(reason: String) {
        stopSharedProjectSettingsPeers()
        let store = SharedProjectSettingsStore.shared
        store.reset(deviceID: hydrangeaOwnerDeviceIDProvider.value())
        store.log("shared-state: project-settings state cleared (\(reason))")
    }

    // MARK: Publishing

    /// A project write through `updateProject`: publish the shared fields that changed when the
    /// write is the user's (`publishShared`). Every other caller passes false: a remote arrival, a
    /// confirmed held setting, a dispatch adopting `sshOverCloudflared`. Migrations and derived
    /// writes do not come through here. `old` nil means a new project, which seeds instead.
    public func noteSharedProjectSettingsEdit(old: Project?, new: Project, publishShared: Bool) async {
        guard publishShared, SharedStateSettings.projectSettingsEnabled(), let old,
            let current = sharedProjectSettingsStore()
        else { return }
        let before = SharedProjectSettingsFields.values(of: old)
        let changed = SharedProjectSettingsFields.values(of: new).filter { before[$0.key] != $0.value }
        guard !changed.isEmpty, let identity = await sharedProjectIdentity(of: new) else { return }
        let store = current.store
        // A fork whose upstream holds its key (or the other way round) shares nothing.
        guard store.state.ledger.key(for: identity) != nil else {
            logSharedProjectIdentityConflict(new.id, identity: identity)
            return
        }
        let wrote = store.state.ledger.publish(
            identity: identity, values: changed, policy: SharedProjectSettingsFields.policy,
            device: current.deviceID, incarnation: store.state.incarnation,
            nowMS: sharedProjectSettingsNowMS())
        guard !wrote.isEmpty else { return }
        // Own writes need no apply.
        for (field, entry) in store.state.ledger.winners(for: identity).fields where wrote.contains(field) {
            store.state.applied[new.id.rawValue, default: [:]][field] = entry.stamp
        }
        store.state.held.removeAll { $0.projectID == new.id.rawValue && wrote.contains($0.field) }
        store.save()
    }

    /// Pre-existing local state enters at clock zero, once per project.
    private func seedSharedProjectSettings(store: SharedProjectSettingsStore, deviceID: String) async {
        let pending = projects.filter { !$0.isArchived && !store.state.seeded.contains($0.id.rawValue) }
        guard !pending.isEmpty else { return }
        let descriptors = await projectDescriptors()
        var changed = false
        for project in pending {
            guard let descriptor = descriptors.first(where: { $0.projectID == project.id }) else {
                continue
            }
            let identity = SharedProjectSettingsFields.identity(of: descriptor)
            // A repo that states no identity fact shares nothing.
            guard identity.key != nil else { continue }
            // Nor does one whose key another repo holds (a fork and its upstream). It is tried
            // again on the next pass, in case that record goes.
            guard store.state.ledger.key(for: identity) != nil else {
                logSharedProjectIdentityConflict(project.id, identity: identity)
                continue
            }
            store.state.ledger.seed(
                identity: identity, values: SharedProjectSettingsFields.seedValues(of: project),
                policy: SharedProjectSettingsFields.policy, device: deviceID,
                incarnation: store.state.incarnation)
            store.state.seeded.insert(project.id.rawValue)
            changed = true
        }
        if changed { store.save() }
    }

    private func sharedProjectIdentity(of project: Project) async -> SharedProjectIdentity? {
        let descriptors = await projectDescriptors()
        guard let descriptor = descriptors.first(where: { $0.projectID == project.id }) else {
            return nil
        }
        let identity = SharedProjectSettingsFields.identity(of: descriptor)
        return identity.key == nil ? nil : identity
    }

    /// `shared-state: project <id8> identity-conflict <keys>`, once per project and set of keys.
    private func logSharedProjectIdentityConflict(_ id: ProjectID, identity: SharedProjectIdentity) {
        let store = SharedProjectSettingsStore.shared
        let keys = store.state.ledger.conflictingKeys(for: identity).joined(separator: ",")
        store.logOnce(
            "conflict|\(id.rawValue)|\(keys)",
            "shared-state: project \(id.rawValue.prefix(8)) identity-conflict \(keys)")
    }

    /// What an absorb left out, once per record (and peer) for the life of the process.
    private func logSharedProjectSettingsAbsorb(
        _ report: SharedProjectSettingsAbsorbReport, from deviceID: String
    ) {
        let store = SharedProjectSettingsStore.shared
        let peer = deviceID.prefix(16)
        for key in report.conflicting {
            store.logOnce(
                "absorb-conflict|\(key)|\(deviceID)",
                "shared-state: project \(key) identity-conflict peer=\(peer), record skipped")
        }
        for key in report.newer {
            store.logOnce(
                "newer|\(key)|\(deviceID)",
                "shared-state: project \(key) newer than v\(SharedProjectSettingsRecord.currentVersion) "
                    + "peer=\(peer), not folded")
        }
        for ref in report.outOfBounds {
            store.logOnce(
                "bound|\(ref.key)|\(ref.field)|\(deviceID)",
                "shared-state: project \(ref.key) \(ref.field) clock out of bounds peer=\(peer), dropped")
        }
        for ref in report.contested {
            store.logOnce(
                "contested|\(ref.key)|\(ref.field)",
                "shared-state: project \(ref.key) \(ref.field) contested (two clock-zero values), left unset")
        }
        if !report.evicted.isEmpty {
            store.log(
                "shared-state: project-settings evicted \(report.evicted.count) record(s) "
                    + "past \(SharedProjectSettingsChannel.maxHeldRecords)")
        }
    }

    // MARK: Applying

    /// Apply the newest value of every shared field to each registered project it matches. A
    /// project no record matches is left alone; a record no project matches stays in the ledger.
    func reconcileSharedProjectSettings() async {
        guard SharedStateSettings.projectSettingsEnabled() else { return }
        let store = SharedProjectSettingsStore.shared
        if store.reconciling {
            store.reconcileAgain = true
            return
        }
        store.reconciling = true
        defer { store.reconciling = false }
        repeat {
            store.reconcileAgain = false
            store.lastReconcile = Date()
            let descriptors = await projectDescriptors()
            for project in projects where !project.isArchived {
                guard let descriptor = descriptors.first(where: { $0.projectID == project.id }) else {
                    continue
                }
                await reconcileSharedProjectSettings(project, identity: SharedProjectSettingsFields.identity(of: descriptor))
            }
        } while store.reconcileAgain
    }

    private func reconcileSharedProjectSettings(_ project: Project, identity: SharedProjectIdentity) async {
        guard identity.key != nil else { return }
        let store = SharedProjectSettingsStore.shared
        let pid = project.id.rawValue
        let (winners, conflicts) = store.state.ledger.winners(for: identity)
        let key = store.state.ledger.key(for: identity) ?? "?"
        if !conflicts.isEmpty { logSharedProjectIdentityConflict(project.id, identity: identity) }
        // Whatever changed here is written before returning, with what a received page changed.
        var dirty = false
        defer { if dirty { store.save() } }
        // A held entry another write has superseded is no longer pending.
        let heldBefore = store.state.held.count
        store.state.held.removeAll { $0.projectID == pid && winners[$0.field]?.stamp != $0.entry.stamp }
        if store.state.held.count != heldBefore { dirty = true }
        let contested = store.state.ledger.contestedFields(for: identity)
        guard !winners.isEmpty || !contested.isEmpty else { return }

        var plan = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: SharedProjectSettingsFields.policy,
            applied: store.state.applied[pid] ?? [:], contested: contested,
            current: { SharedProjectSettingsFields.current($0, in: project) })
        // `mcp.overrides` widens or not against the servers this Mac configures.
        if let entry = plan.apply[SharedProjectSettingsFields.mcpOverrides],
            await sharedMCPOverridesWiden(entry.value, in: project)
        {
            plan.apply[SharedProjectSettingsFields.mcpOverrides] = nil
            plan.held[SharedProjectSettingsFields.mcpOverrides] = entry
        }

        for (field, entry) in plan.held.sorted(by: { $0.key < $1.key }) {
            let source = store.sources[entry.stamp]
            store.state.held.removeAll { $0.projectID == pid && $0.field == field }
            store.state.held.append(
                .init(projectID: pid, field: field, entry: entry, heldAt: now(), source: source))
            store.state.applied[pid, default: [:]][field] = entry.stamp
            dirty = true
            store.log(Self.sharedStateLine(
                key: key, field: field, entry: entry, held: true,
                reason: SharedProjectSettingsFields.heldReason(field), via: source))
        }

        // Branch fields wait for the ref (checked before the project is re-read, so no await
        // separates the read from the write below).
        var ready: [(String, SharedProjectSettingsEntry)] = []
        for (field, entry) in plan.apply.sorted(by: { $0.key < $1.key }) {
            if let branch = SharedProjectSettingsFields.branchName(field, entry.value),
                !(await sharedProjectBranchExists(branch, in: project.rootPath))
            {
                store.logOnce(
                    "waiting|\(pid)|\(field)|\(branch)",
                    "shared-state: project \(key) \(field) waiting (ref \(branch) not here)")
                continue
            }
            ready.append((field, entry))
        }
        let reverts = plan.revert.sorted()
        guard !ready.isEmpty || !reverts.isEmpty,
            var updated = projects.first(where: { $0.id == project.id })
        else { return }
        var done: [(String, SharedProjectSettingsEntry)] = []
        for (field, entry) in ready {
            if SharedProjectSettingsFields.apply(entry.value, field: field, to: &updated) {
                done.append((field, entry))
            }
        }
        // A clock-zero fill two Macs now contest goes back to the default it filled.
        var reverted: [String] = []
        for field in reverts {
            store.state.applied[pid]?[field] = nil
            dirty = true
            guard !SharedProjectSettingsFields.current(field, in: updated).isDefault,
                let value = SharedProjectSettingsFields.defaultValue(field),
                SharedProjectSettingsFields.apply(value, field: field, to: &updated)
            else { continue }
            reverted.append(field)
        }
        guard !done.isEmpty || !reverted.isEmpty else { return }
        await updateProject(updated, publishShared: false)
        for (field, entry) in done {
            store.state.applied[pid, default: [:]][field] = entry.stamp
            store.log(Self.sharedStateLine(
                key: key, field: field, entry: entry, held: false, via: store.sources[entry.stamp]))
        }
        for field in reverted {
            store.log(
                "shared-state: project \(key) \(field) contested (two clock-zero values), "
                    + "put back to its default")
        }
        dirty = true
    }

    /// Whether writing `value` as `project`'s `mcp.overrides` widens agent authority on this Mac:
    /// the registry resolves the project's servers with the current overrides and with the
    /// incoming ones (`SharedProjectSettingsFields.mcpWidens`). A value that does not apply, or a
    /// resolution that fails, counts as widening.
    private func sharedMCPOverridesWiden(_ value: JSONValue, in project: Project) async -> Bool {
        var candidate = project
        guard SharedProjectSettingsFields.apply(
            value, field: SharedProjectSettingsFields.mcpOverrides, to: &candidate),
            let id = UUID(uuidString: project.id.rawValue)
        else { return true }
        let imported = await mcpImportedServers(projectID: id)
        do {
            let before = try await mcpRegistry.resolveDetailed(
                projectID: id, projectPath: project.rootPath, worktree: project.rootPath,
                projectMCP: project.mcp, imported: imported).configs
            let after = try await mcpRegistry.resolveDetailed(
                projectID: id, projectPath: project.rootPath, worktree: project.rootPath,
                projectMCP: candidate.mcp, imported: imported).configs
            let owned = try await mcpRegistry.servers().map(\.id)
            return SharedProjectSettingsFields.mcpWidens(
                before: before, after: after, overrides: candidate.mcp?.overrides ?? [],
                configured: Set(owned + imported.configs.map(\.id)))
        } catch {
            return true
        }
    }

    /// `shared-state: project <key> <field> <- <device16> @ <iso>`, with `held (<reason>)` after
    /// the field for an entry waiting on a confirmation, and ` via <peer16>` when a third Mac
    /// relayed it.
    static func sharedStateLine(
        key: String, field: String, entry: SharedProjectSettingsEntry, held: Bool,
        reason: String = "executable", via source: String? = nil
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso = formatter.string(from: Date(timeIntervalSince1970: Double(entry.ms) / 1000))
        let relay = source.flatMap { $0 == entry.device ? nil : " via \($0.prefix(16))" } ?? ""
        return "shared-state: project \(key) \(field)\(held ? " held (\(reason))" : "")"
            + " <- \(entry.device.prefix(16)) @ \(iso)\(relay)"
    }

    /// Whether `branch` exists in the repo, as a local branch or on `origin`.
    private func sharedProjectBranchExists(_ branch: String, in root: String) async -> Bool {
        let git = GitRunner()
        for ref in ["refs/heads/\(branch)", "refs/remotes/origin/\(branch)"] {
            // H3 round 6d (delta review 8 F7): `ref` starts with `refs/`, so the marker is hygiene only.
            if let result = try? await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", ref], in: root),
                result.ok
            {
                return true
            }
        }
        return false
    }

    // MARK: Held entries

    /// The settings waiting for this Mac's user: code that would run, and changes that widen agent
    /// authority. There is no UI for them yet; this is the list a settings banner or sheet reads.
    public var heldSharedProjectSettings: [HeldSharedProjectSetting] {
        SharedProjectSettingsStore.shared.state.held.compactMap { held in
            guard let project = projects.first(where: { $0.id.rawValue == held.projectID }) else {
                return nil
            }
            return HeldSharedProjectSetting(
                projectID: project.id, projectName: project.name, field: held.field,
                reason: SharedProjectSettingsFields.heldReason(held.field), value: held.entry.value,
                device: String(held.entry.device.prefix(16)),
                via: held.source.flatMap { $0 == held.entry.device ? nil : String($0.prefix(16)) },
                heldAt: held.heldAt)
        }
    }

    /// Allow a held setting on this Mac: it is written, and stays what this Mac runs until another
    /// write supersedes it. False when it is no longer pending (gone, or superseded by a newer
    /// write), the project is gone, or a branch it names is not in the repo yet (it stays held).
    @discardableResult
    public func confirmHeldSharedProjectSetting(projectID: ProjectID, field: String) async -> Bool {
        let store = SharedProjectSettingsStore.shared
        guard let held = store.state.held.first(where: {
            $0.projectID == projectID.rawValue && $0.field == field
        }), let project = projects.first(where: { $0.id == projectID }) else { return false }
        // Still the newest write of the field: one that superseded the hold since is not what the
        // user is confirming (the next pass drops the hold).
        let descriptors = await projectDescriptors()
        guard let descriptor = descriptors.first(where: { $0.projectID == projectID }),
            store.state.ledger.winners(for: SharedProjectSettingsFields.identity(of: descriptor))
                .fields[field]?.stamp == held.entry.stamp
        else { return false }
        // A branch field applies only once its ref exists here, confirmed or not.
        if let branch = SharedProjectSettingsFields.branchName(field, held.entry.value),
            !(await sharedProjectBranchExists(branch, in: project.rootPath))
        {
            store.logOnce(
                "confirm-waiting|\(projectID.rawValue)|\(field)|\(branch)",
                "shared-state: project \(projectID.rawValue.prefix(8)) \(field) not confirmed, "
                    + "still held (ref \(branch) not here)")
            return false
        }
        // Re-read after the awaits: the hold may have gone, and the project changed.
        guard store.state.held.contains(where: {
            $0.projectID == projectID.rawValue && $0.field == field
                && $0.entry.stamp == held.entry.stamp
        }), var updated = projects.first(where: { $0.id == projectID }),
            SharedProjectSettingsFields.apply(held.entry.value, field: field, to: &updated)
        else { return false }
        await updateProject(updated, publishShared: false)
        store.state.held.removeAll { $0.projectID == projectID.rawValue && $0.field == field }
        store.state.applied[projectID.rawValue, default: [:]][field] = held.entry.stamp
        store.save()
        store.log(
            "shared-state: project \(projectID.rawValue.prefix(8)) \(field) "
                + "confirmed <- \(held.entry.device.prefix(16))")
        return true
    }

    /// Refuse a held setting. This Mac keeps its value; the next write from any Mac replaces the
    /// refused one.
    public func dismissHeldSharedProjectSetting(projectID: ProjectID, field: String) {
        let store = SharedProjectSettingsStore.shared
        if let held = store.state.held.first(where: {
            $0.projectID == projectID.rawValue && $0.field == field
        }) {
            store.state.dismissed = store.state.dismissed ?? [:]
            store.state.dismissed?[projectID.rawValue, default: [:]][field] = held.entry.stamp
        }
        store.state.held.removeAll { $0.projectID == projectID.rawValue && $0.field == field }
        store.save()
    }

    /// The shared fields most recently applied here from another Mac, newest first (at most 10).
    /// Left out: what this Mac wrote itself, an entry held or dismissed here (acted on, never
    /// written), and a clock-zero fill (it has no time of its own).
    public var recentlyAppliedSharedProjectSettings: [AppliedSharedProjectSetting] {
        let own = hydrangeaOwnerDeviceIDProvider.value()
        let state = SharedProjectSettingsStore.shared.state
        var applied: [AppliedSharedProjectSetting] = []
        for (projectID, fields) in state.applied {
            guard let project = projects.first(where: { $0.id.rawValue == projectID }) else {
                continue
            }
            for (field, stamp) in fields where stamp.device != own && stamp.ms > 0 {
                let held = state.held.contains {
                    $0.projectID == projectID && $0.field == field && $0.entry.stamp == stamp
                }
                guard !held, state.dismissed?[projectID]?[field] != stamp else { continue }
                applied.append(AppliedSharedProjectSetting(
                    projectID: project.id, projectName: project.name, field: field,
                    device: String(stamp.device.prefix(16)),
                    at: Date(timeIntervalSince1970: Double(stamp.ms) / 1000)))
            }
        }
        return Array(applied.sorted { $0.at > $1.at }.prefix(10))
    }

    // MARK: Peers

    /// Keep `org.hydrangea.project.settings` open to every connected Mac peer, reopening it after
    /// it ends. Idempotent; call it when the node starts and when `meshPeers` changes. The serving
    /// side needs no call: the node routes opens to `sharedProjectSettingsRecords`. With the kill
    /// switch off every peer view stops.
    public func syncSharedProjectSettingsWithPeers() {
        let store = SharedProjectSettingsStore.shared
        guard meshSelfKind == .mac, SharedStateSettings.projectSettingsEnabled(),
            let node = hydrangeaNode
        else {
            stopSharedProjectSettingsPeers()
            return
        }
        // T3 (tenancy plan §7.1.2 table F): project settings flow between the user's own Macs only.
        // A guest that declares `mac` is not a peer, so no view is opened to it.
        let guestIDs = pairedGuestDeviceIDs
        let wanted = Set(meshPeers
            .filter { $0.connected && $0.kind == .mac && !guestIDs.contains($0.deviceID) }
            .map(\.deviceID))
        for (id, peer) in store.peerTasks where !wanted.contains(id) {
            peer.task.cancel()
            store.peerTasks[id] = nil
        }
        for id in wanted where store.peerTasks[id] == nil {
            let token = UUID()
            let task = Task { [weak self] in
                // A loop that ends on its own (the kill switch, or the peer gone) forgets itself,
                // so a later call starts the peer again.
                defer {
                    if store.peerTasks[id]?.token == token { store.peerTasks[id] = nil }
                }
                while !Task.isCancelled {
                    let opened = await node.syncProjectSettings(with: id)
                    try? await Task.sleep(for: .seconds(opened ? 5 : 30))
                    guard let self, SharedStateSettings.projectSettingsEnabled(),
                        self.isConnectedMacPeer(id)
                    else { return }
                }
            }
            store.peerTasks[id] = (token, task)
        }
    }

    /// End every peer view: the kill switch, or leaving the mesh.
    private func stopSharedProjectSettingsPeers() {
        let store = SharedProjectSettingsStore.shared
        guard !store.peerTasks.isEmpty else { return }
        for peer in store.peerTasks.values { peer.task.cancel() }
        store.peerTasks = [:]
        store.log("shared-state: project-settings peer views stopped")
    }

    private func isConnectedMacPeer(_ id: String) -> Bool {
        meshPeers.contains { $0.deviceID == id && $0.connected && $0.kind == .mac }
            && !pairedGuestDeviceIDs.contains(id)
    }
}
