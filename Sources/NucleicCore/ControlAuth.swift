import Foundation
import HydrangeaMesh

// Secure stores for the user-supplied API keys Nucleic Control sessions use when the
// corresponding `ContainerServiceSettings.*AuthMode == .apiKey`. On macOS these are Keychain
// generic-password items Nucleic owns (never UserDefaults, a plist, or a command line); on
// Linux (the runner) they live in the 0600-file `LinuxSecretStore` — the CLOUD_RUNTIME §3.1
// Keychain seam — where they land via the sealed credential mesh (HYDRANGEA_RUNNER §6).
// All operations are best-effort and synchronous.

/// Shared shape of the two control-key stores: load/save/clear one secret string.
private enum ControlKeyBacking {
    /// The platform's `SecretStore` key for an item. Darwin items have always lived under
    /// `(service, account)` (e.g. `("Nucleic Control API Key", "anthropic")`) while the
    /// Linux/Windows file store keys by the reverse-DNS `linuxAccount` — both mappings predate
    /// the `SecretStore` seam and must be preserved so existing installs keep their keys.
    private static func storeKey(
        service: String, account: String, linuxAccount: String
    ) -> (service: String?, account: String) {
        #if canImport(Security)
        return (service, account)
        #else
        return (nil, linuxAccount)
        #endif
    }

    static func load(service: String, account: String, linuxAccount: String) -> String? {
        let key = storeKey(service: service, account: account, linuxAccount: linuxAccount)
        guard let data = SecretStores.default.get(service: key.service, account: key.account),
              let value = String(data: data, encoding: .utf8),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return value
    }

    static func save(service: String, account: String, linuxAccount: String, key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return clear(service: service, account: account, linuxAccount: linuxAccount)
        }
        let storeKey = storeKey(service: service, account: account, linuxAccount: linuxAccount)
        return SecretStores.default.set(
            service: storeKey.service, account: storeKey.account, data: Data(trimmed.utf8))
    }

    static func clear(service: String, account: String, linuxAccount: String) -> Bool {
        let key = storeKey(service: service, account: account, linuxAccount: linuxAccount)
        SecretStores.default.remove(service: key.service, account: key.account)
        return true
    }
}

/// Store for the user-supplied Anthropic API key (`controlAuthMode == .apiKey`).
public enum ControlAPIKeyStore {
    private static let service = "Nucleic Control API Key"
    private static let account = "anthropic"
    private static let linuxAccount = "com.nucleic.control.anthropic-api-key"

    /// The stored API key, or nil if none is set (or what's stored is blank).
    public static func load() -> String? {
        ControlKeyBacking.load(service: service, account: account, linuxAccount: linuxAccount)
    }

    /// Whether a (non-blank) API key is currently stored.
    public static var hasKey: Bool { load() != nil }

    /// Store (or replace) the API key. A blank value clears it instead. Returns whether the
    /// store ended in the intended state.
    @discardableResult
    public static func save(_ key: String) -> Bool {
        ControlKeyBacking.save(service: service, account: account, linuxAccount: linuxAccount, key: key)
    }

    /// Remove the stored API key. Succeeds whether or not one was present.
    @discardableResult
    public static func clear() -> Bool {
        ControlKeyBacking.clear(service: service, account: account, linuxAccount: linuxAccount)
    }
}

/// Store for the user-supplied xAI API key (`grokControlAuthMode == .apiKey`). The Grok sibling of
/// ``ControlAPIKeyStore``.
///
/// Note the extra step this mode needs that the others don't: grok's auth precedence is per-model
/// key → **stored session token** → `XAI_API_KEY`, so setting the env var is not enough — a seeded
/// `.grok/auth.json` would still win. ``SessionController`` therefore withholds `auth.json` from
/// the container entirely in this mode.
public enum XAIControlAPIKeyStore {
    private static let service = "Nucleic Control Grok API Key"
    private static let account = "xai"
    private static let linuxAccount = "com.nucleic.control.xai-api-key"

    /// The stored API key, or nil if none is set (or what's stored is blank).
    public static func load() -> String? {
        ControlKeyBacking.load(service: service, account: account, linuxAccount: linuxAccount)
    }

    /// Whether a (non-blank) API key is currently stored.
    public static var hasKey: Bool { load() != nil }

    /// Store (or replace) the API key. A blank value clears it instead. Returns whether the
    /// store ended in the intended state.
    @discardableResult
    public static func save(_ key: String) -> Bool {
        ControlKeyBacking.save(service: service, account: account, linuxAccount: linuxAccount, key: key)
    }

    /// Remove the stored API key. Succeeds whether or not one was present.
    @discardableResult
    public static func clear() -> Bool {
        ControlKeyBacking.clear(service: service, account: account, linuxAccount: linuxAccount)
    }
}

/// Store for the user-supplied OpenAI API key (`codexControlAuthMode == .apiKey`). The Codex
/// sibling of ``ControlAPIKeyStore`` — a static key sidesteps the ChatGPT OAuth refresh-token
/// rotation that otherwise revokes host and container against each other (see ``CodexAuthFile``).
public enum CodexControlAPIKeyStore {
    private static let service = "Nucleic Control Codex API Key"
    private static let account = "openai"
    private static let linuxAccount = "com.nucleic.control.openai-api-key"

    /// The stored API key, or nil if none is set (or what's stored is blank).
    public static func load() -> String? {
        ControlKeyBacking.load(service: service, account: account, linuxAccount: linuxAccount)
    }

    /// Whether a (non-blank) API key is currently stored.
    public static var hasKey: Bool { load() != nil }

    /// Store (or replace) the API key. A blank value clears it instead. Returns whether the
    /// store ended in the intended state.
    @discardableResult
    public static func save(_ key: String) -> Bool {
        ControlKeyBacking.save(service: service, account: account, linuxAccount: linuxAccount, key: key)
    }

    /// Remove the stored API key. Succeeds whether or not one was present.
    @discardableResult
    public static func clear() -> Bool {
        ControlKeyBacking.clear(service: service, account: account, linuxAccount: linuxAccount)
    }
}
