import Foundation

/// The Track S kill switches (hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §10), kept in
/// `UserDefaults` and read per decision. Each gates one transport of "the same on every device":
///
/// - `files` (S1): the shared home files and `gitconfig.global.*`. On, but inert until a Mac shares
///   its files; apply and host-git injection stay off.
/// - `preferences` (S2): app preferences. On: the bootstrap rule stops a first contact overriding.
/// - `projectSettings` (S3): per-project settings. On.
/// - `repoConfig` (S4): portable per-repo `.git/config` keys. Off for the first canary, because it
///   writes into real repos; then on.
///
/// Only `projectSettings` has a consumer today (`AppStore+SharedProjectSettings`); the others are
/// placeholders carrying the plan's defaults, so S1, S2 and S4 read one place. All four are local
/// to a Mac by design (`nucleic.sharedState.*` is a `local` key in S2's registry).
public enum SharedStateSettings {
    public static let filesKey = "nucleic.sharedState.files"
    public static let preferencesKey = "nucleic.sharedState.preferences"
    public static let projectSettingsKey = "nucleic.sharedState.projectSettings"
    public static let repoConfigKey = "nucleic.sharedState.repoConfig"

    public static let filesDefault = true
    public static let preferencesDefault = true
    public static let projectSettingsDefault = true
    public static let repoConfigDefault = false

    /// A switch that was never set reads as its default; an explicit stored value wins.
    private static func flag(
        _ key: String, default fallback: Bool, in defaults: UserDefaults
    ) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    public static func filesEnabled(in defaults: UserDefaults = .standard) -> Bool {
        flag(filesKey, default: filesDefault, in: defaults)
    }

    public static func preferencesEnabled(in defaults: UserDefaults = .standard) -> Bool {
        flag(preferencesKey, default: preferencesDefault, in: defaults)
    }

    public static func projectSettingsEnabled(in defaults: UserDefaults = .standard) -> Bool {
        flag(projectSettingsKey, default: projectSettingsDefault, in: defaults)
    }

    public static func repoConfigEnabled(in defaults: UserDefaults = .standard) -> Bool {
        flag(repoConfigKey, default: repoConfigDefault, in: defaults)
    }
}
