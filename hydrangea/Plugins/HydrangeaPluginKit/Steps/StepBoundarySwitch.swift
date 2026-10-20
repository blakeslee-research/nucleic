import Foundation

/// A host's launch-time developer switch for A4 step boundaries, as host data (A2 P11b): the host names
/// the environment variable and the defaults key, and a plugin only reads the resolved value its host
/// hands it. Tri-state: the environment wins over the defaults string; `on`/`1`/`true`/`yes` enable,
/// `off`/`0`/`false`/`no` disable (an off-word in the environment beats an on-word in defaults), and
/// anything else leaves `compiledDefault`.
public struct StepBoundarySwitch: Sendable, Equatable {
    public let environmentKey: String
    public let defaultsKey: String
    public let compiledDefault: Bool

    public init(environmentKey: String, defaultsKey: String, compiledDefault: Bool = false) {
        self.environmentKey = environmentKey
        self.defaultsKey = defaultsKey
        self.compiledDefault = compiledDefault
    }

    /// The explicit on/off setting, or nil when neither source holds a recognized word.
    public func explicitSetting(environment: [String: String], defaults: UserDefaults) -> Bool? {
        let raw = environment[environmentKey] ?? defaults.string(forKey: defaultsKey)
        switch raw?.lowercased() {
        case "on", "1", "true", "yes": return true
        case "off", "0", "false", "no": return false
        default: return nil
        }
    }

    /// The setting, falling back to `compiledDefault`.
    public func resolve(environment: [String: String], defaults: UserDefaults) -> Bool {
        explicitSetting(environment: environment, defaults: defaults) ?? compiledDefault
    }
}
