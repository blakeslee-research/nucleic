import Foundation
import Security

/// Secure store for the user-supplied Anthropic API key used by Nucleic Control container
/// sessions when `ContainerServiceSettings.controlAuthMode == .apiKey`. Backed by the macOS
/// Keychain (a generic-password item Nucleic owns), so the secret never lands in UserDefaults,
/// a plist, or a command line. All operations are best-effort and synchronous.
public enum ControlAPIKeyStore {
    private static let service = "Nucleic Control API Key"
    private static let account = "anthropic"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The stored API key, or nil if none is set (or what's stored is blank).
    public static func load() -> String? {
        guard let data = KeychainOwnedAccess.copyData(baseQuery),
              let key = String(data: data, encoding: .utf8),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return key
    }

    /// Whether a (non-blank) API key is currently stored.
    public static var hasKey: Bool { load() != nil }

    /// Store (or replace) the API key. A blank value clears it instead. Returns whether the
    /// Keychain ended in the intended state.
    @discardableResult
    public static func save(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return clear() }
        var add = baseQuery
        add[kSecValueData as String] = Data(trimmed.utf8)
        return KeychainOwnedAccess.set(add, label: "Nucleic Control API Key") == errSecSuccess
    }

    /// Remove the stored API key. Succeeds whether or not one was present.
    @discardableResult
    public static func clear() -> Bool {
        KeychainOwnedAccess.remove(baseQuery)
        return true
    }
}

/// Secure store for the user-supplied OpenAI API key used by Nucleic Control container sessions when
/// `ContainerServiceSettings.codexControlAuthMode == .apiKey`. The Codex sibling of
/// ``ControlAPIKeyStore`` — a static key sidesteps the ChatGPT OAuth refresh-token rotation that
/// otherwise revokes host and container against each other (see ``CodexAuthFile``). Backed by its own
/// Keychain generic-password item; all operations are best-effort and synchronous.
public enum CodexControlAPIKeyStore {
    private static let service = "Nucleic Control Codex API Key"
    private static let account = "openai"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The stored API key, or nil if none is set (or what's stored is blank).
    public static func load() -> String? {
        guard let data = KeychainOwnedAccess.copyData(baseQuery),
              let key = String(data: data, encoding: .utf8),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return key
    }

    /// Whether a (non-blank) API key is currently stored.
    public static var hasKey: Bool { load() != nil }

    /// Store (or replace) the API key. A blank value clears it instead. Returns whether the
    /// Keychain ended in the intended state.
    @discardableResult
    public static func save(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return clear() }
        var add = baseQuery
        add[kSecValueData as String] = Data(trimmed.utf8)
        return KeychainOwnedAccess.set(add, label: "Nucleic Control Codex API Key") == errSecSuccess
    }

    /// Remove the stored API key. Succeeds whether or not one was present.
    @discardableResult
    public static func clear() -> Bool {
        KeychainOwnedAccess.remove(baseQuery)
        return true
    }
}
