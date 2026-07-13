import Foundation

#if canImport(Security)
import Security
#endif

/// Keeps the containerized Claude login coherent with Nucleic's own credential item.
///
/// Claude Code normally owns `Claude Code-credentials` in the legacy login Keychain. Repeatedly
/// reading or updating that cross-application item made macOS show authorization panels after
/// Nucleic updates. Nucleic now adopts it only when `kSecUseAuthenticationUIFail` says it is already
/// readable, then stores an independent copy through `KeychainOwnedAccess`. It never asks for access
/// and never mutates Claude's item.
///
/// The sandbox receives a 0600 `.credentials.json`. If Claude refreshes and rotates that login,
/// newest-wins reconciliation writes the newer value back to Nucleic's store. A user can also log in
/// inside a fresh sandbox; a valid container login is adopted when Nucleic has no current value.
public enum ClaudeLoginKeychain {
    #if canImport(Security)
    private static let ownedService = "xyz.blakeslee.nucleic.credentials"
    private static let ownedAccount = "claude-oauth"
    private static let legacyService = "Claude Code-credentials"

    private static var ownedIdentity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ownedService,
            kSecAttrAccount as String: ownedAccount,
        ]
    }
    #endif

    /// Serializes the read-compare-write across sessions: every `SessionController` lives in one
    /// process, so an in-process lock is enough to keep two turns from racing the same update.
    private static let lock = NSLock()

    /// Kill switch for credential persistence. Tests set this before exercising session code so
    /// they never inspect or mutate the developer's real login; CI may also set
    /// `NUCLEIC_DISABLE_LOGIN_SYNC=1`.
    /// `nonisolated(unsafe)`: written once, before any session runs, then only read.
    public nonisolated(unsafe) static var disabled: Bool =
        ProcessInfo.processInfo.environment["NUCLEIC_DISABLE_LOGIN_SYNC"] == "1"

    // MARK: - Reconciliation (write-back)

    /// Adopt a valid container login when Nucleic has none, or write it back when it is strictly
    /// newer. This captures first-time sandbox login as well as access/refresh-token rotation.
    public static func writeBackIfNewer(fromContainerFile path: String) {
        guard !disabled else { return }
        guard let fileJSON = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        let current = read()
        guard shouldWriteBack(candidate: fileJSON, current: current) else { return }
        write(fileJSON)
    }

    /// Whether `candidate` should replace Nucleic's current credential. A valid container login is
    /// adopted when Nucleic has none (for example, after the user logs in inside a fresh sandbox).
    /// Otherwise the candidate must be strictly newer by `expiresAt`; an unparseable existing value
    /// is never overwritten.
    public static func shouldWriteBack(candidate: String, current: String?) -> Bool {
        guard isValidLogin(candidate), let candExp = expiresAt(candidate) else { return false }
        guard let current else { return true }
        guard current != candidate, let curExp = expiresAt(current) else { return false }
        return candExp > curExp
    }

    // MARK: - Reconciliation (export)

    /// Whether Nucleic's login should overwrite an existing sandbox `.credentials.json`. A sandbox
    /// can hold the newest rotated refresh-token lineage after a crash, so a strictly newer valid
    /// file is preserved; missing or invalid files are repaired from the owned value.
    public static func shouldExport(keychain: String, toExistingFile existing: String?) -> Bool {
        guard let existing, isValidLogin(existing), let fileExp = expiresAt(existing) else { return true }
        guard let keyExp = expiresAt(keychain) else { return true }
        return keyExp >= fileExp
    }

    // MARK: - Pure parsing

    /// The `claudeAiOauth.expiresAt` (milliseconds since epoch) from a credentials JSON string, or
    /// nil if absent/unparseable. Tolerates the value arriving as a JSON number or a numeric string.
    public static func expiresAt(_ json: String) -> Double? {
        guard let oauth = oauthObject(json) else { return nil }
        if let n = oauth["expiresAt"] as? Double { return n }
        if let n = oauth["expiresAt"] as? Int { return Double(n) }
        if let s = oauth["expiresAt"] as? String, let n = Double(s) { return n }
        return nil
    }

    /// Whether `json` is a usable OAuth login: a `claudeAiOauth` object carrying a non-empty
    /// `accessToken` and `refreshToken`. Guards write-back from ever pushing a truncated or
    /// half-written credential file back into Nucleic's store.
    public static func isValidLogin(_ json: String) -> Bool {
        guard let oauth = oauthObject(json),
            let access = oauth["accessToken"] as? String, !access.isEmpty,
            let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty
        else { return false }
        return true
    }

    private static func oauthObject(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let oauth = obj["claudeAiOauth"] as? [String: Any]
        else { return nil }
        return oauth
    }

    // MARK: - Keychain I/O

    #if canImport(Security)
    /// Nucleic's private OAuth JSON. On the first read only, an already-authorized Claude Code item
    /// is adopted without UI; an item that would require a panel is ignored.
    static func read() -> String? {
        guard !disabled else { return nil }
        if let data = KeychainOwnedAccess.copyData(ownedIdentity) {
            return String(data: data, encoding: .utf8)
        }
        let legacyIdentity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
        ]
        guard let data = KeychainOwnedAccess.copyLegacyDataWithoutUI(legacyIdentity),
              let json = String(data: data, encoding: .utf8), isValidLogin(json)
        else { return nil }
        var owned = ownedIdentity
        owned[kSecValueData as String] = data
        guard KeychainOwnedAccess.set(owned, label: "Nucleic Claude login") == errSecSuccess
        else { return nil }
        return json
    }

    /// Writes only Nucleic's item. Claude Code's external Keychain item is never modified.
    @discardableResult
    static func write(_ json: String) -> Bool {
        guard !disabled, isValidLogin(json), let data = json.data(using: .utf8) else { return false }
        var owned = ownedIdentity
        owned[kSecValueData as String] = data
        return KeychainOwnedAccess.set(owned, label: "Nucleic Claude login") == errSecSuccess
    }
    #else
    // Linux (runner): the shared source of truth is Claude's OWN credentials file —
    // `~/.claude/.credentials.json`, exactly where the Linux `claude` CLI keeps its login. The
    // reconciliation semantics above (newest-wins by `expiresAt`, never fabricate, never
    // downgrade) apply unchanged; only the hub moves from the Keychain to that file. Credentials
    // arrive here via the sealed credential mesh (COVALENCE_RUNNER §6).

    /// Claude's credentials file on Linux (`$CLAUDE_CONFIG_DIR` honored like the CLI does).
    static var linuxCredentialsFile: URL {
        let env = ProcessInfo.processInfo.environment
        let configDir = env["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude", isDirectory: true)
        return configDir.appendingPathComponent(".credentials.json")
    }

    static func read() -> String? {
        guard !disabled else { return nil }
        return try? String(contentsOf: linuxCredentialsFile, encoding: .utf8)
    }

    /// Update the credentials file in place. Like the Keychain path, this only ever *updates* an
    /// existing login — a missing file means logged out, and we never fabricate one.
    @discardableResult
    static func write(_ json: String) -> Bool {
        guard !disabled, FileManager.default.fileExists(atPath: linuxCredentialsFile.path) else {
            return false
        }
        do {
            try Data(json.utf8).write(to: linuxCredentialsFile, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: linuxCredentialsFile.path)
            return true
        } catch {
            return false
        }
    }
    #endif
}
