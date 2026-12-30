import Foundation
import HydrangeaMesh
import HydrangeaNode
import HydrangeaProtocol

// Track S, S2: Nucleic app preferences shared across the owner's Macs
// (hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §5). The SDK carries a schema-blind record per
// Mac (`SharedPreferencesRecord`, the `org.hydrangea.shared.values` live view); this file is the
// app side: which `nucleic.*` defaults are shared, how they map to and from a record, and the
// rules for publishing and applying them.
//
// - The registry (`SharedPreferencesRegistry`) classifies every `nucleic.*` key as shared (and
//   whether the phone projection carries it) or local. A key outside the shared list never enters
//   a record, however a caller reaches the ledger: `SharedPreferencesRegistry.policy` is the
//   ledger's share list. `SharedPreferencesRegistryTests` fails on a literal in `Sources/` or
//   `hydrangea/Sources` that is in neither list.
// - Publishing. Preferences are `@AppStorage` bindings the Settings panes write straight to
//   `UserDefaults`, so there is no single setter to hook. The chokepoint is the defaults
//   themselves: `UserDefaults.didChangeNotification` is observed (a burst is handled once, on the
//   main actor), and a change to a registered shared key is a user edit unless it is one of these,
//   which stay local:
//     * a write this file made applying a remote value (the baseline is moved first, so the
//       notification finds nothing changed: the echo rule);
//     * a write inside `suppressSharedPreferencePublishing { }`, the scope for a write that is not
//       the user's: Autoship's toggle turning Auto on with it (Settings ▸ Control), and the
//       launch settling the default model on this Mac's connected providers (`AppBootstrap`);
//     * a write in the launch-quiet window (`launchQuietSeconds` after the observer first starts),
//       when bootstrap migrations run;
//     * a write to a key this Mac keeps to itself ("Keep on this Mac only"), or one a
//       configuration profile forces.
//   Anything else is published: the changed keys take a new stamp (a removed key is a tombstone).
//   The baseline is persisted, so an edit made while nothing listened (before the node has an
//   identity, or with the switch off) is not lost: when the observer starts it seeds what the Mac
//   already holds, then publishes each key that differs from the baseline, unless the ledger
//   already holds that value.
// - Apply. An incoming key is folded into the ledger and applied to `UserDefaults` on the main
//   actor, per key the newest stamp across every record held, except this install's own writes
//   (what an earlier install of this Mac wrote, relayed back to it, applies like another Mac's).
//   A value this build cannot read (a wrong type, a number it does not offer) stays in the map
//   and is never applied, repaired or re-published. A clock-zero value only fills a key this Mac
//   never set, and two different ones leave it at its default. The app copies some preferences
//   into the store at launch; `sharedPreferencesAppliedHook` re-runs that copy after every write.
// - A change that widens what this Mac does is held until confirmed on this Mac, and a narrowing
//   one applies at once: Auto, host-exec auto-approval or Autoship turning on, the worker cap
//   becoming unlimited, archive cleanup leaving Never, and cloud approvals turning on while the
//   relay is off here (that would turn the relay on). The held entries are listed beside the
//   project settings' (`heldSharedStateItems`, the Mesh Viewer's Shared state section).
// - The state belongs to one owner device ID: a new identity (Settings ▸ Hydrangea ▸ Reset) starts
//   it over, as does `resetSharedPreferences` (leaving the mesh).
// - Only a Mac runs any of it. `nucleic.sharedState.preferences` (default on) turns all of it off,
//   the peer views too, and turning it back on restarts them; the same observer restarts the
//   project settings' peer views when their switch turns back on.
// - The log lines go to the Mesh Viewer's diagnostics ring (`meshDiag`).

// MARK: - Registry

/// How a key's value is held in `UserDefaults` and on the wire.
enum SharedPreferenceKind: Sendable, Equatable {
    case bool
    case string
    /// A whole number within the range.
    case int(ClosedRange<Int>)
    /// One of these whole numbers: a picker's choices.
    case choice([Int])
}

/// One shared key.
struct SharedPreferenceSpec: Sendable {
    let key: String
    let kind: SharedPreferenceKind
    /// What a Mac that never set the key behaves as, when this build knows it: a clock-zero value
    /// only fills a key that is unset or still at it.
    let fallback: JSONValue?
    /// Which incoming changes widen agent authority here.
    let widening: SharedProjectSettingsWidening?
    /// Whether the iOS app shows it, so the phone projection carries it (`SyncedSettings.preferences`).
    let phone: Bool

    init(
        _ key: String, _ kind: SharedPreferenceKind, fallback: JSONValue? = nil,
        widening: SharedProjectSettingsWidening? = nil, phone: Bool = false
    ) {
        self.key = key
        self.kind = kind
        self.fallback = fallback
        self.widening = widening
        self.phone = phone
    }
}

/// The key registry: data, not code. Every `nucleic.*` key is `synced`, `syncedPhone` or `local`.
enum SharedPreferencesRegistry {
    enum Class: Sendable, Equatable {
        case synced
        case syncedPhone
        case local
    }

    static let longestString = 1024

    /// The shared keys.
    static let specs: [SharedPreferenceSpec] = [
        // Model pins and Orchestra defaults, and the compaction model.
        .init("nucleic.defaultModel", .string),
        .init("nucleic.defaultEffort", .string),
        .init("nucleic.defaultSupervisorModel", .string),
        .init("nucleic.defaultSupervisorEffort", .string),
        .init("nucleic.defaultOrchestraWorkerModel", .string),
        // The worker cap takes the Settings picker's choices (`ModelCatalog.orchestraMaxWorkerChoices`,
        // which this module cannot see); `0` is unlimited, which widens.
        .init(
            "nucleic.defaultOrchestraMaxConcurrentWorkers", .choice([0, 2, 3, 4, 6, 8, 12, 16]),
            fallback: .number(4), widening: .becomes(.number(0))),
        .init("nucleic.compactionModel", .string),
        // Intelligence routing: the slider, level, pinned provider, context switch, misroute, and
        // the on-device model choice.
        .init("nucleic.intelligenceSliderEnabled", .bool, fallback: .bool(true)),
        .init("nucleic.defaultIntelligenceLevel", .int(1...5)),
        .init("nucleic.intelligencePinnedProvider", .string, fallback: .string("")),
        .init("nucleic.contextSwitchEnabled", .bool, fallback: .bool(false)),
        .init("nucleic.projectMisrouteEnabled", .bool, fallback: .bool(true)),
        .init("nucleic.intelligenceModel", .string),
        // Approval policy. Each of the first three widens agent authority when it turns on: Auto
        // approves tools, host-exec auto-approval runs host commands unasked, and Autoship lands
        // every new chat's work.
        .init("nucleic.defaultAuto", .bool, fallback: .bool(false), widening: .becomes(.bool(true))),
        .init(
            "nucleic.container.hostExecAutoApprove", .bool, fallback: .bool(false),
            widening: .becomes(.bool(true))),
        .init(
            "nucleic.defaultAutoShip", .bool, fallback: .bool(false),
            widening: .becomes(.bool(true))),
        // Joins the map so a Mac's change reaches the other Mac (today only a phone's does);
        // `updateSyncedSettings` keeps enforcing the relay when it turns on. Turning it on where the
        // relay is off would turn the relay on and restart the transports, so that change is held
        // too (`reconcileSharedPreferencesPass`: no static rule can see the relay).
        .init("nucleic.resolveApprovalsViaCloud", .bool, fallback: .bool(false)),
        // Theme.
        .init("nucleic.appearance", .string, phone: true),
        .init("nucleic.textSize", .string, phone: true),
        .init("nucleic.colorVision", .string, phone: true),
        .init("nucleic.appearance.highContrast", .bool, fallback: .bool(false)),
        .init("nucleic.appearance.ultraGlass", .bool, fallback: .bool(false)),
        .init("nucleic.triageEncouragingLabels", .bool, fallback: .bool(true)),
        // Composer and chat: submit key, sounds, transcript summary, archive policies.
        .init("nucleic.composer.submitKey", .string),
        .init("nucleic.chat.sound.done", .bool, fallback: .bool(true)),
        .init("nucleic.chat.sound.blocked", .bool, fallback: .bool(true)),
        .init("nucleic.chat.sound.alarm", .bool, fallback: .bool(false)),
        .init("nucleic.chat.dockBounce", .bool, fallback: .bool(true)),
        .init("nucleic.summarizeToolCalls", .bool, fallback: .bool(true)),
        .init("nucleic.toolSummaryScope", .string),
        .init("nucleic.autoArchivePolicy", .int(0...Int(Int32.max))),
        // Leaving Never (`0`) starts reclaiming archived chats' checkouts here, and their unlanded
        // commits too on a Mac that deletes the branches (a local key, below).
        .init(
            "nucleic.archivedWorktreeCleanupPolicy", .int(0...Int(Int32.max)),
            widening: .leaves(.number(0))),
    ]

    static let byKey: [String: SharedPreferenceSpec] = Dictionary(
        uniqueKeysWithValues: specs.map { ($0.key, $0) })

    /// The three keys the iOS app stores; the phone projection carries only these.
    static var phoneKeys: [String] { specs.filter(\.phone).map(\.key) }

    /// The ledger's share list and the widening rules.
    static let policy = SharedProjectSettingsPolicy(
        shared: Set(specs.map(\.key)),
        widening: Dictionary(
            uniqueKeysWithValues: specs.compactMap { spec in spec.widening.map { (spec.key, $0) } }))

    /// Why a held key waits, for the log line and the held list.
    static func heldReason(_ key: String) -> String {
        switch key {
        case SyncedSettings.resolveApprovalsViaCloudKey: return "turns the relay on"
        case "nucleic.archivedWorktreeCleanupPolicy": return "starts archive cleanup"
        default: return "widens authority"
        }
    }

    /// Keys that stay on this Mac, by exact name: standalone keys of no family below.
    static let localKeys: Set<String> = [
        // Fast mode's cost notice: whoever is at this Mac acknowledges the spend here.
        "nucleic.fastMode.costAcknowledged",
        // Session-storage numbers and retention policies (`ModelCatalog.swift`): per Mac, they size
        // this disk.
        "nucleic.sessionDataRetentionPolicy", "nucleic.sessionStorageCompressionPolicy",
        "nucleic.containerCloneRetentionPolicy", "nucleic.scratchContainerRetentionPolicy",
        // Deleting an archived chat's branch destroys the commits that never landed: an explicit
        // opt-in on each Mac, like the session data retention policy.
        "nucleic.archivedWorktreeCleanupDeletesBranch",
        // The cloud classifier sends prompts off the Mac, and the on-device classifier is a model
        // that may not be installed on the other one.
        "nucleic.intelligenceCloudClassifier", "nucleic.purposeClassifierEnabled",
        "nucleic.purposeClassifierModel",
        // Transcript debugging toggles.
        "nucleic.showDebugLines", "nucleic.showLockEvents", "nucleic.showPurposeDiagnostics",
        // Window and layout state, per Mac.
        "nucleic.panelRoot", "nucleic.transcript-bottom", "nucleic.working-indicator",
        // Privacy and diagnostics.
        "nucleic.shareAnonymousUsage", "nucleic.session-problem-report", "nucleic.cpu-runaway",
        "nucleic.cpuRunawayReportWritten", "nucleic.hang-watchdog", "nucleic.main-saturation",
        "nucleic.process-footprint",
        // Credentials, keys and per-install records.
        "nucleic.credentialTombstones", "nucleic.environmentUsage.v1", "nucleic.msg.v1",
        // Per-Mac wiring.
        "nucleic.covalenceSessionMirror", "nucleic.mcp", "nucleic.sqlite", "nucleic.ephemeral",
        // Not preferences: the vault executor class identifiers of the credential vault plan's table X2
        // (`VaultExecutorRegistry.macOSGuestClass` / `linuxGuestClass` in hydrangea), listed so the scan
        // classifies them; nothing stores or shares a value under these names.
        "nucleic.macos-guest-ax", "nucleic.linux-guest-atspi",
    ]

    /// Key families that stay on this Mac, by prefix: the interpolated families, and the
    /// subsystems whose every key is per device.
    static let localPrefixes: [String] = [
        // The plan's named families.
        "nucleic.sharedState.", "nucleic.convergence.", "nucleic.credentialLineage.",
        "nucleic.obsidian.", "nucleic.github.", "nucleic.sync.",
        // `nucleic.hydrangea.projectKeySharing` is consent, and the rest is the node's per-install
        // state: the standby Mac pin and the key material.
        "nucleic.hydrangea.", "nucleic.evacuation.", "nucleic.resuscitation.", "nucleic.leases.",
        "nucleic.mesh.", "nucleic.runner.", "nucleic.relay.", "nucleic.tailnet.",
        // Paths, VM and container sizes, and host execution (`hostExecEnabled` is a security
        // setting): everything under these is per Mac, bar `hostExecAutoApprove` above.
        "nucleic.container.", "nucleic.macvm.", "nucleic.linuxvm.", "nucleic.vm.", "nucleic.carbon.",
        "nucleic.host.", "nucleic.gitrunner.", "nucleic.agents.", "nucleic.harness.",
        "nucleic.claude.", "nucleic.power.", "nucleic.background.", "nucleic.singularityPreparation.",
        "nucleic.sessionStorage.", "nucleic.runtime.",
        // Window, sidebar and panel state; viewer modes.
        "nucleic.panels.", "nucleic.sidebar.", "nucleic.settings.", "nucleic.home.",
        "nucleic.meshViewer.", "nucleic.networkActivity.", "nucleic.knowledgeViewer.",
        "nucleic.notifications.", "nucleic.status.", "nucleic.feed.", "nucleic.heartbeat.",
        "nucleic.newchat.", "nucleic.composer.", "nucleic.ephemeral.", "nucleic.move.",
    ]

    /// The class of a key literal, or nil when it has none. A literal ending in `.` (or cut where
    /// a string interpolation begins) names a family: it is classified by prefix. Exact shared
    /// names win over local prefixes (`nucleic.composer.submitKey` against `nucleic.composer.`).
    static func classify(_ literal: String) -> Class? {
        if let spec = byKey[literal] { return spec.phone ? .syncedPhone : .synced }
        if localKeys.contains(literal) { return .local }
        if localPrefixes.contains(where: { literal.hasPrefix($0) }) { return .local }
        return nil
    }

    // MARK: Values

    /// A key's value as the wire carries it, or nil when the key was never set.
    static func jsonValue(_ spec: SharedPreferenceSpec, in defaults: UserDefaults) -> JSONValue? {
        guard defaults.object(forKey: spec.key) != nil else { return nil }
        switch spec.kind {
        case .bool: return .bool(defaults.bool(forKey: spec.key))
        case .string: return defaults.string(forKey: spec.key).map { JSONValue.string($0) }
        case .int, .choice: return .number(Double(defaults.integer(forKey: spec.key)))
        }
    }

    /// A whole number within `range`, or nil. JSON numbers are doubles and `Int(_:)` traps on one
    /// it cannot hold, so a peer's `1e300` (or `Infinity`, which ProtocolJSON reads as a number)
    /// is refused here.
    static func integer(_ value: JSONValue, in range: ClosedRange<Int>) -> Int? {
        guard let number = value.numberValue, number.isFinite, number == number.rounded(),
            number >= Double(range.lowerBound), number <= Double(range.upperBound)
        else { return nil }
        return Int(number)
    }

    /// The whole number `value` is, for a kind that holds one and takes it; else nil.
    static func wholeNumber(_ value: JSONValue, _ kind: SharedPreferenceKind) -> Int? {
        switch kind {
        case .bool, .string:
            return nil
        case .int(let range):
            return integer(value, in: range)
        case .choice(let choices):
            guard let low = choices.min(), let high = choices.max(),
                let number = integer(value, in: low...high), choices.contains(number)
            else { return nil }
            return number
        }
    }

    /// Whether `value` is one this build can write for the key. `null` (a reset) always is.
    static func accepts(_ value: JSONValue, _ spec: SharedPreferenceSpec) -> Bool {
        if value == .null { return true }
        switch spec.kind {
        case .bool: return value.boolValue != nil
        case .string: return value.stringValue.map { $0.utf8.count <= longestString } ?? false
        case .int, .choice: return wholeNumber(value, spec.kind) != nil
        }
    }

    /// Write `value` (or remove the key, for `null`). False when it is not one this build can read.
    @discardableResult
    static func write(_ value: JSONValue, _ spec: SharedPreferenceSpec, to defaults: UserDefaults) -> Bool {
        guard accepts(value, spec) else { return false }
        if value == .null {
            defaults.removeObject(forKey: spec.key)
            return true
        }
        switch spec.kind {
        case .bool: defaults.set(value.boolValue ?? false, forKey: spec.key)
        case .string: defaults.set(value.stringValue ?? "", forKey: spec.key)
        case .int, .choice: defaults.set(wholeNumber(value, spec.kind) ?? 0, forKey: spec.key)
        }
        return true
    }

    /// The local value of a key and whether it still holds its default (unset, or the known
    /// fallback): a clock-zero value only fills a key that does. An unset key reads as `null`, so
    /// a reset arriving for it changes nothing.
    static func current(_ spec: SharedPreferenceSpec, in defaults: UserDefaults)
        -> (value: JSONValue, isDefault: Bool)
    {
        guard let value = jsonValue(spec, in: defaults) else { return (.null, true) }
        return (value, value == spec.fallback)
    }

    /// Every shared key's present value: the baseline the observer diffs against.
    static func snapshot(in defaults: UserDefaults) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for spec in specs {
            if let value = jsonValue(spec, in: defaults) { result[spec.key] = value }
        }
        return result
    }

    /// The values a Mac seeds at clock zero: a key it set to something but its default.
    static func seedValues(in defaults: UserDefaults) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for spec in specs {
            if let value = jsonValue(spec, in: defaults), value != spec.fallback {
                result[spec.key] = value
            }
        }
        return result
    }
}

// MARK: - Held entries and attribution

/// A shared preference waiting for this Mac's user to allow it: it widens what this Mac does.
public struct HeldSharedPreference: Identifiable, Sendable, Equatable {
    public var id: String { key }
    /// The `UserDefaults` key: one whose change can widen what this Mac does
    /// (`SharedPreferencesRegistry`).
    public let key: String
    /// Why it waits: `widens authority`, `turns the relay on` or `starts archive cleanup`.
    public let reason: String
    /// The value as the other Mac set it; `null` resets the key.
    public let value: JSONValue
    /// The Mac that wrote it (first 16 characters of its device ID).
    public let device: String
    /// The paired Mac it arrived from, when that is known and is not the writer: a third Mac
    /// relayed it (first 16 characters).
    public let via: String?
    public let heldAt: Date
}

/// Where a preference's current value came from, when another Mac set it: the Settings caption
/// "synced from <device> at <time>".
public struct SharedPreferenceAttribution: Codable, Sendable, Equatable {
    /// The writer's device ID.
    public var device: String
    /// Its wall clock, milliseconds.
    public var ms: Int64

    public var date: Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    /// A clock-zero value: what the writer held before sharing began, with no time of its own.
    public var isSeeded: Bool { ms == 0 }
}

/// One entry of the combined held list: what one Settings surface lists for both kinds of shared
/// setting that wait on a confirmation.
public struct HeldSharedStateItem: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// A per-project setting (S3); confirm with `confirmHeldSharedProjectSetting`.
        case projectSetting(ProjectID, field: String)
        /// An app preference (S2); confirm with `confirmHeldSharedPreference`.
        case preference(key: String)
    }

    public let id: String
    public let kind: Kind
    /// The project's name, or `Preferences`.
    public let title: String
    /// The field or `UserDefaults` key.
    public let field: String
    public let reason: String
    /// The value as the other Mac set it, in its wire form; `null` clears or resets it.
    public let value: JSONValue
    public let device: String
    public let via: String?
    public let heldAt: Date
}

// MARK: - Store

/// The defaults observer's coalescing flag. A notification is posted on whichever thread wrote;
/// the first of a burst schedules one pass on the main actor, which clears the flag before it
/// reads the defaults, so a change after that read schedules another.
final class SharedPreferencesPendingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false

    /// True for the first call since the last `clear()`.
    func raise() -> Bool {
        lock.withLock {
            defer { pending = true }
            return !pending
        }
    }

    func clear() {
        lock.withLock { pending = false }
    }
}

/// The persisted state: the ledger, this install's incarnation, what was last acted on per key,
/// the held entries, the keys this Mac keeps to itself, where each applied value came from, and
/// the defaults baseline. `<dataRoot>/shared-state/v1/preferences.json`, `0600`, written with
/// ProtocolJSON.
@MainActor
final class SharedPreferencesStore {
    struct HeldEntry: Codable, Equatable, Sendable {
        var key: String
        var entry: SharedProjectSettingsEntry
        var heldAt: Date
        /// The paired Mac the entry arrived from: the transport's device, which is not
        /// `entry.device` when a third Mac relayed it. Nil when it arrived before this launch.
        var source: String?
    }

    struct State: Codable, Equatable, Sendable {
        var ledger = SharedPreferencesLedger()
        var incarnation = UUID().uuidString
        var applied: [String: SharedProjectSettingsStamp] = [:]
        var held: [HeldEntry] = []
        var seeded = false
        /// Keys the user keeps to this Mac ("Keep on this Mac only"): neither published nor applied.
        var keepLocal: Set<String> = []
        var syncedFrom: [String: SharedPreferenceAttribution] = [:]
        /// The owner device ID this state was built under. Another one starts it over.
        var deviceID: String?
        /// Every shared key's value as this Mac last knew it (published, applied, or written by a
        /// scope that is not the user's): what the defaults observer diffs against. Kept across
        /// launches and stops, so an edit made while nothing listened is still found. Nil until
        /// first taken.
        var baseline: [String: JSONValue]?

        init() {}

        private enum CodingKeys: String, CodingKey {
            case ledger, incarnation, applied, held, seeded, keepLocal, syncedFrom, deviceID, baseline
        }

        // Lenient: a state written before a property existed still reads.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ledger = try c.decodeIfPresent(SharedPreferencesLedger.self, forKey: .ledger)
                ?? SharedPreferencesLedger()
            incarnation = try c.decodeIfPresent(String.self, forKey: .incarnation)
                ?? UUID().uuidString
            applied = try c.decodeIfPresent(
                [String: SharedProjectSettingsStamp].self, forKey: .applied) ?? [:]
            held = try c.decodeIfPresent([HeldEntry].self, forKey: .held) ?? []
            seeded = try c.decodeIfPresent(Bool.self, forKey: .seeded) ?? false
            keepLocal = try c.decodeIfPresent(Set<String>.self, forKey: .keepLocal) ?? []
            syncedFrom = try c.decodeIfPresent(
                [String: SharedPreferenceAttribution].self, forKey: .syncedFrom) ?? [:]
            deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID)
            baseline = try c.decodeIfPresent([String: JSONValue].self, forKey: .baseline)
        }
    }

    static let shared = SharedPreferencesStore(
        url: NucleicPaths.dataRoot.appendingPathComponent("shared-state/v1/preferences.json"))

    /// How long a change from a received page waits to be written, so a snapshot's pages share one
    /// write. A user's edit, a confirmation and an apply are written at once.
    static let saveDelay: Duration = .seconds(2)
    /// The most delivery sources remembered; past it the memory starts over.
    static let sourceMemory = 1024
    /// Seconds after the observer first starts in which a change is not a user edit: the bootstrap
    /// migrations run then.
    static let launchQuietSeconds: TimeInterval = 5
    /// The log lines kept until the log is attached.
    static let earlyLines = 16

    let url: URL
    var state: State
    /// Where the preferences live: `UserDefaults.standard`, or a suite in a test.
    var defaults: UserDefaults = .standard
    /// Not persisted: log-once memory, the re-entrancy guard, the peer views, the pending write,
    /// the paired Mac each recent stamp arrived from, the defaults observer and what it last saw,
    /// the app's re-push hook, and the log sink with the lines written before it was attached.
    var logged: Set<String> = []
    var reconciling = false
    var reconcileAgain = false
    var lastReconcile = Date.distantPast
    var peerTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    var pendingSave: Task<Void, Never>?
    var sources: [SharedProjectSettingsStamp: String] = [:]
    var observer: NSObjectProtocol?
    let pendingChange = SharedPreferencesPendingFlag()
    /// Whether the observer publishes: started under this identity, with the switch on.
    var listening = false
    /// The Track S switches as the observer last saw them.
    var switches: (preferences: Bool, projectSettings: Bool)?
    var quietUntil = Date.distantPast
    var suppressDepth = 0
    var appliedHook: (@MainActor () -> Void)?
    var sink: (@MainActor (String) -> Void)?
    private var early: [String] = []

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
                "shared-state: preferences state unreadable (\(error.localizedDescription)); "
                    + (kept ? "kept a copy as \(copy.lastPathComponent)" : "could not keep a copy")
                    + ", starting empty")
        }
    }

    /// The baseline the observer diffs against (`State.baseline`), empty before it is first taken.
    var baseline: [String: JSONValue] {
        get { state.baseline ?? [:] }
        set { state.baseline = newValue }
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
                "shared-state: preferences state not saved (\(error.localizedDescription))")
        }
    }

    /// Save once, soon, however many pages arrive meanwhile.
    func scheduleSave() {
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: SharedPreferencesStore.saveDelay)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// Start over under `deviceID`: a new ledger, incarnation and seeding, nothing applied, held
    /// or attributed, and the defaults as they are for the baseline. A key kept on this Mac stays
    /// kept: that is this Mac's own choice. The observer starts again on its next call.
    func reset(deviceID: String?) {
        let keepLocal = state.keepLocal
        state = State()
        state.deviceID = deviceID
        state.keepLocal = keepLocal
        state.baseline = SharedPreferencesRegistry.snapshot(in: defaults)
        listening = false
        sources = [:]
        logged = []
        save()
    }

    /// Remember the paired Mac `records` arrived from, as the source of an entry later held.
    func noteSources(_ records: [SharedPreferencesRecord], from deviceID: String) {
        if sources.count > Self.sourceMemory { sources = [:] }
        for record in records {
            for entry in record.values.values where sources[entry.stamp] == nil {
                sources[entry.stamp] = deviceID
            }
        }
    }

    /// Log a line: to the sink once one is attached, and until then kept, a few at most (the
    /// state file is read before anything attaches).
    func log(_ line: String) {
        guard let sink else {
            if early.count < Self.earlyLines { early.append(line) }
            return
        }
        sink(line)
    }

    /// Where the log lines go from now on; the lines kept until now go first.
    func attachLog(_ sink: @escaping @MainActor (String) -> Void) {
        self.sink = sink
        let kept = early
        early = []
        for line in kept { sink(line) }
    }

    /// Log a line once per `key` for the life of the process.
    func logOnce(_ key: String, _ line: String) {
        guard logged.insert(key).inserted else { return }
        log(line)
    }
}

extension AppStore {
    // MARK: Delegate hooks (HydrangeaConvergenceHostDelegate)

    /// The records this Mac publishes: its own and the ones it relays. The node re-reads this every
    /// few seconds per open view, so it is also where a pass over the winners is retried now and
    /// then. A host that is not a Mac publishes none.
    public func sharedPreferencesRecords() async -> [SharedPreferencesRecord] {
        guard meshSelfKind == .mac, SharedStateSettings.preferencesEnabled() else {
            stopSharedPreferencesPeers()
            return []
        }
        // Seeds what this Mac already holds, if the observer has not started yet.
        startSharedPreferencesObserver()
        guard let current = sharedPreferencesStore() else { return [] }
        let store = current.store
        if Date().timeIntervalSince(store.lastReconcile) > 30 {
            await reconcileSharedPreferences()
        }
        return store.state.ledger.published
    }

    /// Another Mac's records, from `deviceID`, the paired Mac the view is open on.
    public func applySharedPreferences(
        _ records: [SharedPreferencesRecord], from deviceID: String
    ) async {
        guard meshSelfKind == .mac, SharedStateSettings.preferencesEnabled() else {
            stopSharedPreferencesPeers()
            return
        }
        startSharedPreferencesObserver()
        guard let current = sharedPreferencesStore() else { return }
        let store = current.store
        let report = store.state.ledger.absorb(
            records, nowMS: sharedPreferencesNowMS(), device: current.deviceID,
            incarnation: store.state.incarnation)
        logSharedPreferencesAbsorb(report, from: deviceID, own: current.deviceID)
        guard !report.changed.isEmpty || !report.evicted.isEmpty else { return }
        let changed = Set(report.changed)
        store.noteSources(records.filter { changed.contains($0.device) }, from: deviceID)
        store.scheduleSave()
        await reconcileSharedPreferences()
    }

    /// The store, once the node has an identity. Started over when the owner device ID it was built
    /// under has changed: Settings ▸ Hydrangea ▸ Reset mints a new identity, and what the old one
    /// wrote, adopted, applied or held is not this device's.
    private func sharedPreferencesStore() -> (store: SharedPreferencesStore, deviceID: String)? {
        guard let deviceID = hydrangeaOwnerDeviceIDProvider.value() else { return nil }
        let store = SharedPreferencesStore.shared
        if store.state.deviceID != deviceID {
            if store.state.deviceID == nil {
                store.state.deviceID = deviceID
                store.save()
            } else {
                store.reset(deviceID: deviceID)
                store.log("shared-state: preferences state cleared (device identity changed)")
            }
        }
        return (store, deviceID)
    }

    private func sharedPreferencesNowMS() -> Int64 {
        Int64(now().timeIntervalSince1970 * 1000)
    }

    /// Forget the shared preferences state: the ledger, what was applied and held, the seeding, the
    /// attributions and the incarnation, and stop the peer views and publishing. For leaving the
    /// mesh and a Hydrangea reset (which is also caught on its own, by the owner device ID
    /// changing). Preference values stay as they are, and the next start seeds them afresh.
    public func resetSharedPreferences(reason: String) {
        attachSharedPreferencesLog()
        stopSharedPreferencesPeers()
        stopSharedPreferencesObserver()
        let store = SharedPreferencesStore.shared
        store.reset(deviceID: hydrangeaOwnerDeviceIDProvider.value())
        store.log("shared-state: preferences state cleared (\(reason))")
    }

    /// Called on the main actor after a shared preference was written to `UserDefaults` (applied,
    /// confirmed, or put back to its default): the app re-reads the preferences it copies into the
    /// store at launch, which the defaults alone do not reach. Set by the app, once.
    public var sharedPreferencesAppliedHook: (@MainActor () -> Void)? {
        get { SharedPreferencesStore.shared.appliedHook }
        set { SharedPreferencesStore.shared.appliedHook = newValue }
    }

    /// Send the store's log lines to the Mesh Viewer's diagnostics ring, with the rest of the
    /// mesh's. Idempotent.
    private func attachSharedPreferencesLog() {
        let store = SharedPreferencesStore.shared
        guard store.sink == nil else { return }
        store.attachLog { [weak self] line in self?.meshDiag(.peer, line) }
    }

    // MARK: Publishing

    /// Watch the defaults, once for the process: the shared keys for user edits, and the Track S
    /// switches for turning their consumers back on. A burst of changes is handled once, on the
    /// main actor.
    private func installSharedPreferencesDefaultsObserver() {
        let store = SharedPreferencesStore.shared
        guard store.observer == nil else { return }
        store.switches = (
            preferences: SharedStateSettings.preferencesEnabled(in: store.defaults),
            projectSettings: SharedStateSettings.projectSettingsEnabled(in: store.defaults))
        let pending = store.pendingChange
        store.observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: store.defaults, queue: nil
        ) { [weak self] _ in
            guard pending.raise() else { return }
            Task { @MainActor [weak self] in
                pending.clear()
                self?.noteSharedPreferenceDefaultsChanged()
            }
        }
    }

    /// Start publishing this Mac's edits: once per identity and switch, seed what it already
    /// holds and publish what changed while nothing listened. The first start of the process also
    /// opens the launch-quiet window. Idempotent; nothing starts before the node has an identity,
    /// or on a host that is not a Mac.
    private func startSharedPreferencesObserver() {
        attachSharedPreferencesLog()
        installSharedPreferencesDefaultsObserver()
        let store = SharedPreferencesStore.shared
        guard meshSelfKind == .mac, SharedStateSettings.preferencesEnabled(in: store.defaults),
            let current = sharedPreferencesStore(), !store.listening
        else { return }
        store.listening = true
        seedSharedPreferences(store: store, deviceID: current.deviceID)
        publishSharedPreferencesChangedMeanwhile(store: store, deviceID: current.deviceID)
        if store.quietUntil == .distantPast {
            store.quietUntil = Date().addingTimeInterval(SharedPreferencesStore.launchQuietSeconds)
        }
    }

    /// Stop publishing. What changes from here is published by the next start, if it still
    /// differs then; the defaults stay watched, for the switches.
    private func stopSharedPreferencesObserver() {
        SharedPreferencesStore.shared.listening = false
    }

    /// Publish what changed while nothing listened: each shared key whose value differs from the
    /// persisted baseline (from this Mac's own entries, when none was ever taken). A value the
    /// ledger already holds is not an edit: this Mac's own entry, or the winner it took from
    /// another Mac. The baseline is then the defaults as they are.
    private func publishSharedPreferencesChangedMeanwhile(
        store: SharedPreferencesStore, deviceID: String
    ) {
        let latest = SharedPreferencesRegistry.snapshot(in: store.defaults)
        let persisted = store.state.baseline
        let own = store.state.ledger.records[deviceID]?.values ?? [:]
        let winners = store.state.ledger.winners
        var changed: [String: JSONValue] = [:]
        for spec in SharedPreferencesRegistry.specs
        where !sharedPreferenceStaysHere(spec.key, store: store) {
            let value = latest[spec.key]
            if let persisted {
                if persisted[spec.key] == value { continue }
            } else if own[spec.key] == nil, value == nil || value == spec.fallback {
                // Never shared from here, and still at its default: nothing to say.
                continue
            }
            // A key removed is a reset: it travels as a tombstone.
            let wire = value ?? .null
            if own[spec.key]?.value == wire || winners[spec.key]?.value == wire { continue }
            changed[spec.key] = wire
        }
        store.baseline = latest
        if !publishSharedPreferenceEdits(changed, store: store, deviceID: deviceID) {
            store.save()
        }
    }

    /// Run `body`, a write that is not the user's (a derived or normalising write, a migration), so
    /// that no key it changes is published: what it changed joins the baseline. A change made
    /// before it is handed to the observer first, so the scope never takes in a user's edit.
    public func suppressSharedPreferencePublishing<T>(_ body: () throws -> T) rethrows -> T {
        let store = SharedPreferencesStore.shared
        if store.suppressDepth == 0 { noteSharedPreferenceDefaultsChanged() }
        let before = SharedPreferencesRegistry.snapshot(in: store.defaults)
        store.suppressDepth += 1
        defer {
            store.suppressDepth -= 1
            // With no baseline yet, the first start diffs against this Mac's own entries, seeded
            // from the defaults as they are then: nothing to move.
            if var baseline = store.state.baseline {
                let after = SharedPreferencesRegistry.snapshot(in: store.defaults)
                for key in Set(before.keys).union(after.keys) where before[key] != after[key] {
                    baseline[key] = after[key]
                }
                if baseline != store.state.baseline {
                    store.state.baseline = baseline
                    store.scheduleSave()
                }
            }
        }
        return try body()
    }

    /// The defaults changed (a burst, handled once). A Track S switch that flipped starts or stops
    /// what it gates; otherwise publish what a registered shared key changed to, when it is a user
    /// edit (see the file header for what is not). Nothing moves while the observer is not
    /// listening (no identity yet, the switch off): its next start diffs against the baseline as
    /// it was.
    func noteSharedPreferenceDefaultsChanged() {
        let store = SharedPreferencesStore.shared
        guard !noteSharedStateSwitchesChanged(store: store),
            let current = sharedPreferencesStore(), store.listening
        else { return }
        let latest = SharedPreferencesRegistry.snapshot(in: store.defaults)
        guard let before = store.state.baseline else {
            store.baseline = latest
            store.scheduleSave()
            return
        }
        guard latest != before else { return }
        store.baseline = latest
        guard store.suppressDepth == 0, Date() >= store.quietUntil else {
            store.scheduleSave()
            return
        }
        var changed: [String: JSONValue] = [:]
        for key in Set(before.keys).union(latest.keys) where before[key] != latest[key] {
            // A key removed is a reset: it travels as a tombstone.
            changed[key] = latest[key] ?? .null
        }
        if !publishSharedPreferenceEdits(changed, store: store, deviceID: current.deviceID) {
            store.scheduleSave()
        }
    }

    /// A Track S switch that changed starts or stops what it gates: the preferences' peer views
    /// and publishing, the project settings' peer views. True when the preferences switch changed.
    private func noteSharedStateSwitchesChanged(store: SharedPreferencesStore) -> Bool {
        let switches = (
            preferences: SharedStateSettings.preferencesEnabled(in: store.defaults),
            projectSettings: SharedStateSettings.projectSettingsEnabled(in: store.defaults))
        let seen = store.switches ?? switches
        store.switches = switches
        if switches.projectSettings != seen.projectSettings { syncSharedProjectSettingsWithPeers() }
        guard switches.preferences != seen.preferences else { return false }
        syncSharedPreferencesWithPeers()
        return true
    }

    /// Stamp the user's edits. A key this Mac keeps to itself, or one a profile forces, is left
    /// out; the ledger's own policy leaves out any key the registry does not share. True when it
    /// stamped (and saved) anything.
    @discardableResult
    private func publishSharedPreferenceEdits(
        _ changed: [String: JSONValue], store: SharedPreferencesStore, deviceID: String
    ) -> Bool {
        let values = changed.filter { !sharedPreferenceStaysHere($0.key, store: store) }
        guard !values.isEmpty else { return false }
        let wrote = store.state.ledger.publish(
            values: values, policy: SharedPreferencesRegistry.policy, device: deviceID,
            incarnation: store.state.incarnation, nowMS: sharedPreferencesNowMS())
        guard !wrote.isEmpty else { return false }
        // Own writes need no apply, and the user's own decision ends a hold and an attribution.
        let winners = store.state.ledger.winners
        for key in wrote {
            store.state.applied[key] = winners[key]?.stamp
            store.state.syncedFrom[key] = nil
        }
        store.state.held.removeAll { wrote.contains($0.key) }
        store.save()
        return true
    }

    /// Whether `key` stays out of sharing on this Mac: it keeps the key to itself, or a
    /// configuration profile forces it (that value is the profile's, and cannot be written).
    private func sharedPreferenceStaysHere(_ key: String, store: SharedPreferencesStore) -> Bool {
        store.state.keepLocal.contains(key) || store.defaults.objectIsForced(forKey: key)
    }

    /// Pre-existing local state enters at clock zero, once: when the observer first starts.
    private func seedSharedPreferences(store: SharedPreferencesStore, deviceID: String) {
        guard !store.state.seeded else { return }
        let values = SharedPreferencesRegistry.seedValues(in: store.defaults)
            .filter { !sharedPreferenceStaysHere($0.key, store: store) }
        store.state.ledger.seed(
            values: values, policy: SharedPreferencesRegistry.policy, device: deviceID,
            incarnation: store.state.incarnation)
        store.state.seeded = true
        store.save()
    }

    /// What an absorb left out or folded from this Mac's own record, once per record (and peer)
    /// for the life of the process.
    private func logSharedPreferencesAbsorb(
        _ report: SharedPreferencesAbsorbReport, from deviceID: String, own: String
    ) {
        let store = SharedPreferencesStore.shared
        let peer = deviceID.prefix(16)
        for device in report.newer {
            store.logOnce(
                "newer|\(device)|\(deviceID)",
                "shared-state: preferences of \(device.prefix(16)) newer than "
                    + "v\(SharedPreferencesRecord.currentVersion) peer=\(peer), not folded")
        }
        for ref in report.outOfBounds {
            store.logOnce(
                "bound|\(ref.device)|\(ref.key)|\(deviceID)",
                "shared-state: preference \(ref.key) clock out of bounds peer=\(peer), dropped")
        }
        if report.changed.contains(own) {
            store.logOnce(
                "earlier-install|\(deviceID)",
                "shared-state: preferences an earlier install of this Mac wrote, folded "
                    + "peer=\(peer)")
        }
        if !report.evicted.isEmpty {
            store.log(
                "shared-state: preferences evicted \(report.evicted.count) record(s) "
                    + "past \(SharedPreferencesChannel.maxHeldRecords)")
        }
    }

    // MARK: Applying

    /// Apply the newest value of every shared key that another Mac wrote, with the bootstrap rule
    /// and the authority-widening hold. Re-entrant calls fold into one more pass.
    func reconcileSharedPreferences() async {
        guard SharedStateSettings.preferencesEnabled(),
            let current = sharedPreferencesStore()
        else { return }
        let store = current.store
        if store.reconciling {
            store.reconcileAgain = true
            return
        }
        store.reconciling = true
        defer { store.reconciling = false }
        repeat {
            store.reconcileAgain = false
            store.lastReconcile = Date()
            await reconcileSharedPreferencesPass(store: store, deviceID: current.deviceID)
        } while store.reconcileAgain
    }

    private func reconcileSharedPreferencesPass(
        store: SharedPreferencesStore, deviceID: String
    ) async {
        let defaults = store.defaults
        // This install's own entries are applied by definition (what an earlier install of this
        // Mac wrote is not); a key kept to itself, or forced by a profile, is left alone.
        let incarnation = store.state.incarnation
        let winners = store.state.ledger.winners.filter { key, entry in
            !(entry.device == deviceID && entry.incarnation == incarnation)
                && !sharedPreferenceStaysHere(key, store: store)
        }
        var dirty = false
        var wroteDefaults = false
        defer {
            if dirty { store.save() }
            // The app's copies of what changed in the defaults.
            if wroteDefaults { store.appliedHook?() }
        }
        // A held entry another write has superseded is no longer pending.
        let heldBefore = store.state.held.count
        store.state.held.removeAll { winners[$0.key]?.stamp != $0.entry.stamp }
        if store.state.held.count != heldBefore { dirty = true }

        var plan = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: SharedPreferencesRegistry.policy,
            applied: store.state.applied,
            contested: store.state.ledger.contestedKeys.filter {
                !sharedPreferenceStaysHere($0, store: store)
            },
            current: { key in
                guard let spec = SharedPreferencesRegistry.byKey[key] else { return (.null, false) }
                return SharedPreferencesRegistry.current(spec, in: defaults)
            })
        // Turning cloud approvals on where the relay is off would turn the relay on and restart the
        // transports (`updateSyncedSettings`): held like a widening change.
        let cloud = SyncedSettings.resolveApprovalsViaCloudKey
        if let entry = plan.apply[cloud], entry.value == .bool(true),
            !SyncTransportSetting.resolveEnabled().contains(.relay)
        {
            plan.apply[cloud] = nil
            plan.held[cloud] = entry
        }

        for (key, entry) in plan.held.sorted(by: { $0.key < $1.key }) {
            let source = store.sources[entry.stamp]
            store.state.held.removeAll { $0.key == key }
            store.state.held.append(.init(key: key, entry: entry, heldAt: now(), source: source))
            store.state.applied[key] = entry.stamp
            dirty = true
            store.log(Self.sharedPreferenceLine(
                key: key, entry: entry, held: true,
                reason: SharedPreferencesRegistry.heldReason(key), via: source))
        }

        // A clock-zero fill two Macs now contest goes back to the default it filled.
        for key in plan.revert.sorted() {
            store.state.applied[key] = nil
            dirty = true
            guard let spec = SharedPreferencesRegistry.byKey[key],
                !SharedPreferencesRegistry.current(spec, in: defaults).isDefault
            else { continue }
            await applySharedPreference(.null, spec: spec, store: store)
            store.state.syncedFrom[key] = nil
            wroteDefaults = true
            store.log(
                "shared-state: preference \(key) contested (two clock-zero values), "
                    + "put back to its default")
        }

        for (key, entry) in plan.apply.sorted(by: { $0.key < $1.key }) {
            guard let spec = SharedPreferencesRegistry.byKey[key] else { continue }
            guard SharedPreferencesRegistry.accepts(entry.value, spec) else {
                // A value this build cannot read stays in the map; it is never repaired.
                store.logOnce(
                    "unreadable|\(key)|\(entry.device)|\(entry.ms)",
                    "shared-state: preference \(key) <- \(entry.device.prefix(16)) not applied "
                        + "(a value this build does not read)")
                continue
            }
            await applySharedPreference(entry.value, spec: spec, store: store)
            store.state.applied[key] = entry.stamp
            store.state.syncedFrom[key] = .init(device: entry.device, ms: entry.ms)
            dirty = true
            wroteDefaults = true
            store.log(Self.sharedPreferenceLine(
                key: key, entry: entry, held: false, via: store.sources[entry.stamp]))
        }
    }

    /// Write one applied value. The baseline moves first, so the defaults notification the write
    /// causes finds nothing changed and the value is not published back (the echo rule). With no
    /// baseline yet there is nothing to move: the first start finds the value is the winner's.
    private func applySharedPreference(
        _ value: JSONValue, spec: SharedPreferenceSpec, store: SharedPreferencesStore
    ) async {
        if store.state.baseline != nil {
            if value == .null {
                store.baseline.removeValue(forKey: spec.key)
            } else {
                store.baseline[spec.key] = value
            }
        }
        guard spec.key == SyncedSettings.resolveApprovalsViaCloudKey else {
            SharedPreferencesRegistry.write(value, spec, to: store.defaults)
            return
        }
        if let flag = value.boolValue {
            // The relay it depends on is enforced where the phone's change is applied.
            await updateSyncedSettings(SyncedSettings(resolveApprovalsViaCloud: flag))
        } else {
            // A reset: the key goes, and the phones still hear what it reads as now.
            SharedPreferencesRegistry.write(value, spec, to: store.defaults)
            broadcast(.settings(syncedSettings))
        }
    }

    /// `shared-state: preference <key> <- <device16> @ <iso>`, with `held (<reason>)` after the
    /// key for an entry waiting on a confirmation, and ` via <peer16>` when a third Mac relayed
    /// it. A clock-zero entry has no time of its own: `@ seeded`. Never the value.
    static func sharedPreferenceLine(
        key: String, entry: SharedProjectSettingsEntry, held: Bool,
        reason: String = "widens authority", via source: String? = nil
    ) -> String {
        let at: String
        if entry.clock.isZero {
            at = "seeded"
        } else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            at = formatter.string(from: Date(timeIntervalSince1970: Double(entry.ms) / 1000))
        }
        let relay = source.flatMap { $0 == entry.device ? nil : " via \($0.prefix(16))" } ?? ""
        return "shared-state: preference \(key)\(held ? " held (\(reason))" : "")"
            + " <- \(entry.device.prefix(16)) @ \(at)\(relay)"
    }

    // MARK: Held entries

    /// The preferences waiting for this Mac's user: changes that widen what this Mac does. The Mesh
    /// Viewer lists them beside the project settings' held ones (`heldSharedStateItems`).
    public var heldSharedPreferences: [HeldSharedPreference] {
        SharedPreferencesStore.shared.state.held.map { held in
            HeldSharedPreference(
                key: held.key, reason: SharedPreferencesRegistry.heldReason(held.key),
                value: held.entry.value, device: String(held.entry.device.prefix(16)),
                via: held.source.flatMap { $0 == held.entry.device ? nil : String($0.prefix(16)) },
                heldAt: held.heldAt)
        }
    }

    /// Everything shared that waits on a confirmation on this Mac, project settings and
    /// preferences together, so one list covers both.
    public var heldSharedStateItems: [HeldSharedStateItem] {
        var items = heldSharedProjectSettings.map { held in
            HeldSharedStateItem(
                id: "project/\(held.id)",
                kind: .projectSetting(held.projectID, field: held.field), title: held.projectName,
                field: held.field, reason: held.reason, value: held.value, device: held.device,
                via: held.via, heldAt: held.heldAt)
        }
        items += heldSharedPreferences.map { held in
            HeldSharedStateItem(
                id: "preference/\(held.key)", kind: .preference(key: held.key),
                title: "Preferences", field: held.key, reason: held.reason, value: held.value,
                device: held.device, via: held.via, heldAt: held.heldAt)
        }
        return items
    }

    /// Allow a held preference on this Mac: it is written, and stays what this Mac runs until
    /// another write supersedes it. False when it is no longer pending (a newer write superseded
    /// it) or cannot be written here.
    @discardableResult
    public func confirmHeldSharedPreference(key: String) async -> Bool {
        let store = SharedPreferencesStore.shared
        guard let held = store.state.held.first(where: { $0.key == key }),
            let spec = SharedPreferencesRegistry.byKey[key],
            SharedPreferencesRegistry.accepts(held.entry.value, spec),
            !sharedPreferenceStaysHere(key, store: store),
            store.state.ledger.winners[key]?.stamp == held.entry.stamp
        else { return false }
        await applySharedPreference(held.entry.value, spec: spec, store: store)
        store.state.held.removeAll { $0.key == key }
        store.state.applied[key] = held.entry.stamp
        store.state.syncedFrom[key] = .init(device: held.entry.device, ms: held.entry.ms)
        store.save()
        store.log(
            "shared-state: preference \(key) confirmed <- \(held.entry.device.prefix(16))")
        store.appliedHook?()
        return true
    }

    /// Refuse a held preference. This Mac keeps its value; the next write from any Mac replaces the
    /// refused one.
    public func dismissHeldSharedPreference(key: String) {
        let store = SharedPreferencesStore.shared
        store.state.held.removeAll { $0.key == key }
        store.save()
    }

    // MARK: Attribution and keep-local

    /// Where a preference's current value came from, when another Mac set it and it has not been
    /// changed here since.
    public func sharedPreferenceAttribution(_ key: String) -> SharedPreferenceAttribution? {
        SharedPreferencesStore.shared.state.syncedFrom[key]
    }

    /// The caption a Settings row shows under a synced preference: `Synced from <device> at
    /// <time>`, `Synced from <device> (seeded)` for a value the other Mac held before sharing
    /// began, or nil when this Mac's own value is in use. The device is its mesh name when it is
    /// connected, else the start of its device ID.
    public func sharedPreferenceCaption(_ key: String) -> String? {
        guard let attribution = sharedPreferenceAttribution(key) else { return nil }
        let name = meshPeers.first(where: { $0.deviceID == attribution.device })?.label
        let device = (name?.isEmpty == false ? name : nil) ?? String(attribution.device.prefix(8))
        guard !attribution.isSeeded else { return "Synced from \(device) (seeded)" }
        let time = attribution.date.formatted(date: .abbreviated, time: .shortened)
        return "Synced from \(device) at \(time)"
    }

    /// Whether this Mac keeps `key` to itself: it neither publishes the key nor applies what
    /// another Mac set.
    public func sharedPreferenceKeepsLocal(_ key: String) -> Bool {
        SharedPreferencesStore.shared.state.keepLocal.contains(key)
    }

    /// "Keep on this Mac only". Turning it off lets the next pass apply the shared value again.
    public func setSharedPreferenceKeepsLocal(_ key: String, _ on: Bool) async {
        guard SharedPreferencesRegistry.byKey[key] != nil else { return }
        let store = SharedPreferencesStore.shared
        if on {
            store.state.keepLocal.insert(key)
            store.state.held.removeAll { $0.key == key }
            store.state.syncedFrom[key] = nil
        } else {
            store.state.keepLocal.remove(key)
            store.state.applied[key] = nil
        }
        store.save()
        if !on { await reconcileSharedPreferences() }
    }

    // MARK: Peers

    /// Keep `org.hydrangea.shared.values` open to every connected Mac peer, reopening it after it
    /// ends, and watch the defaults for user edits. Idempotent; call it when the node starts and
    /// when `meshPeers` changes. The serving side needs no call: the node routes opens to
    /// `sharedPreferencesRecords`. With the kill switch off every peer view stops and nothing is
    /// published, but the defaults stay watched so the switch turning back on restarts both. A
    /// host that is not a Mac runs none of it.
    public func syncSharedPreferencesWithPeers() {
        let store = SharedPreferencesStore.shared
        guard meshSelfKind == .mac else {
            stopSharedPreferencesPeers()
            stopSharedPreferencesObserver()
            return
        }
        guard SharedStateSettings.preferencesEnabled(), let node = hydrangeaNode else {
            attachSharedPreferencesLog()
            installSharedPreferencesDefaultsObserver()
            stopSharedPreferencesPeers()
            stopSharedPreferencesObserver()
            return
        }
        startSharedPreferencesObserver()
        // T3 (tenancy plan §7.1.2 table F): shared values flow between the user's own Macs only. A
        // guest that declares `mac` is not a peer, so no view is opened to it.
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
                    let opened = await node.syncSharedPreferences(with: id)
                    try? await Task.sleep(for: .seconds(opened ? 5 : 30))
                    guard let self, SharedStateSettings.preferencesEnabled(),
                        self.isConnectedMacPeerForPreferences(id)
                    else { return }
                }
            }
            store.peerTasks[id] = (token, task)
        }
    }

    /// End every peer view: the kill switch, or leaving the mesh.
    private func stopSharedPreferencesPeers() {
        let store = SharedPreferencesStore.shared
        guard !store.peerTasks.isEmpty else { return }
        for peer in store.peerTasks.values { peer.task.cancel() }
        store.peerTasks = [:]
        store.log("shared-state: shared-values peer views stopped")
    }

    private func isConnectedMacPeerForPreferences(_ id: String) -> Bool {
        meshPeers.contains { $0.deviceID == id && $0.connected && $0.kind == .mac }
            && !pairedGuestDeviceIDs.contains(id)
    }
}
