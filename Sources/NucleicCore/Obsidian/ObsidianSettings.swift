import Foundation

public struct ObsidianProjectOverride: Sendable, Equatable {
    public let vaultID: String?
    public let kgSyncFolder: String?

    public init(vaultID: String? = nil, kgSyncFolder: String? = nil) {
        self.vaultID = vaultID
        self.kgSyncFolder = kgSyncFolder
    }
}

/// App-owned seam for per-project settings. NucleicCore deliberately knows neither `Project` nor
/// its persistence format; AppStore can resolve its project model behind this protocol later.
public protocol ObsidianProjectOverrideProviding: Sendable {
    func obsidianOverride(forProjectID projectID: String) async -> ObsidianProjectOverride?
}

/// Typed preferences only. The event-hub bearer token is runtime connection state and must never
/// pass through this façade (or any other persisted host store).
public struct ObsidianSettings: @unchecked Sendable {
    public enum Keys {
        public static let enabled = "nucleic.obsidian.enabled"
        public static let defaultVaultID = "nucleic.obsidian.defaultVaultID"
        public static let cliPathOverride = "nucleic.obsidian.cliPathOverride"
        public static let kgSyncEnabled = "nucleic.obsidian.kgSyncEnabled"
        public static let kgSyncFolder = "nucleic.obsidian.kgSyncFolder"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var enabled: Bool {
        get { defaults.bool(forKey: Keys.enabled) }
        nonmutating set { defaults.set(newValue, forKey: Keys.enabled) }
    }

    public var defaultVaultID: String? {
        get { nonempty(defaults.string(forKey: Keys.defaultVaultID)) }
        nonmutating set { setOptional(newValue, key: Keys.defaultVaultID) }
    }

    public var cliPathOverride: String? {
        get { nonempty(defaults.string(forKey: Keys.cliPathOverride)) }
        nonmutating set { setOptional(newValue, key: Keys.cliPathOverride) }
    }

    public var kgSyncEnabled: Bool {
        get { defaults.bool(forKey: Keys.kgSyncEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Keys.kgSyncEnabled) }
    }

    public var kgSyncFolder: String {
        get { nonempty(defaults.string(forKey: Keys.kgSyncFolder)) ?? "Nucleic" }
        nonmutating set { setOptional(newValue, key: Keys.kgSyncFolder) }
    }

    private func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty
        else { return nil }
        return value
    }

    private func setOptional(_ value: String?, key: String) {
        if let value = nonempty(value) { defaults.set(value, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
}
