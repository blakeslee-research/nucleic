import Foundation

#if canImport(Security)
import Security
#endif

/// Keeps the containerized Claude login coherent with Nucleic's own credential item.
///
/// Claude Code normally owns `Claude Code-credentials` in the legacy login Keychain. Reading that
/// cross-application item can make macOS show an ACL/partition-list authorization panel. Nucleic
/// adopts it only when it is *already* readable without UI — the read runs with the legacy Keychain's
/// interaction disabled (`KeychainOwnedAccess.copyLegacyDataWithoutUI`), so it silently fails rather
/// than prompt — then stores an independent copy through `KeychainOwnedAccess`. It never asks for
/// access and never mutates Claude's item. Since Nucleic now mints its own OAuth login, this adoption
/// is only a best-effort migration for users already signed in via the external `claude` CLI.
///
/// Nucleic mediates the OAuth flow itself (``ClaudeOAuth`` via ``ClaudeCredentialBroker``): sign-in
/// and refresh both write the rotated result here with newest-wins reconciliation, and the broker
/// briefly exports a 0600 `.credentials.json` into a session home only to seed the container, then
/// removes it. Legacy sandbox credentials — and a login completed by the external `claude` CLI —
/// remain adoptable for crash recovery and migration from older builds.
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

    /// The current OAuth access token, used to keep refresh-token ownership inside the broker.
    static func accessToken(_ json: String) -> String? {
        guard let token = oauthObject(json)?["accessToken"] as? String, !token.isEmpty else {
            return nil
        }
        return token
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

    // MARK: - Session-home export

    /// Reconcile a session's file with the canonical credential, then export the freshest login.
    /// This is shared by ordinary turn setup and the CLI broker so a refresh performed for one
    /// session is propagated before any concurrently-starting session can use an older token.
    static func reconcileAndExport(into claudeHome: String) {
        let path = (claudeHome as NSString).appendingPathComponent(".credentials.json")
        writeBackIfNewer(fromContainerFile: path)
        guard let json = read(), !json.isEmpty else { return }
        let existing = try? String(contentsOfFile: path, encoding: .utf8)
        guard shouldExport(keychain: json, toExistingFile: existing) else { return }
        guard (try? json.write(toFile: path, atomically: true, encoding: .utf8)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    /// Remove the full OAuth credential after a broker operation. Session processes authenticate
    /// with `CLAUDE_CODE_OAUTH_TOKEN` and never receive the rotating refresh-token lineage.
    static func removeExportedCredential(from claudeHome: String) {
        let path = (claudeHome as NSString).appendingPathComponent(".credentials.json")
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: - Keychain I/O

    #if canImport(Security)
    /// Nucleic's private OAuth JSON, reconciled with Claude Code's own login item when that item is
    /// already readable without UI. Checking the external item on every read is intentional:
    /// `claude /login` replaces or refreshes that value, and Nucleic must adopt the newer login
    /// instead of continuing to export its stale private snapshot into control containers.
    static func read() -> String? {
        guard !disabled else { return nil }
        let owned = KeychainOwnedAccess.copyData(ownedIdentity)
            .flatMap { String(data: $0, encoding: .utf8) }
        let legacyIdentity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
        ]
        let externalData = KeychainOwnedAccess.copyLegacyDataWithoutUI(legacyIdentity)
        let external = externalData.flatMap { String(data: $0, encoding: .utf8) }
        guard let preferred = preferredLogin(owned: owned, external: external) else { return nil }

        if preferred == external, preferred != owned, let externalData {
            var item = ownedIdentity
            item[kSecValueData as String] = externalData
            _ = KeychainOwnedAccess.set(item, label: "Nucleic Claude login")
        }
        return preferred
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

    /// Adopt the external credential after an explicit, successful CLI login. Unlike background
    /// reconciliation, the user's account switch is authoritative even when expiry does not increase.
    static func adoptExternalLoginAfterExplicitLogin() -> String? {
        guard !disabled else { return nil }
        #if canImport(Security)
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
        ]
        guard let data = KeychainOwnedAccess.copyLegacyDataWithoutUI(identity),
              let json = String(data: data, encoding: .utf8), isValidLogin(json),
              write(json)
        else { return nil }
        return json
        #else
        return read()
        #endif
    }

    /// Select the freshest usable login between Nucleic's private copy and Claude Code's own
    /// Keychain value. The external value wins only when it is demonstrably newer, which makes a
    /// completed `claude /login` flow into the next control turn without letting an older host CLI
    /// snapshot clobber a refresh token advanced by a container. Invalid owned data is repairable
    /// from a valid external login; equal/unknown expiries preserve the owned lineage.
    static func preferredLogin(owned: String?, external: String?) -> String? {
        let ownedValid = owned.flatMap { isValidLogin($0) ? $0 : nil }
        let externalValid = external.flatMap { isValidLogin($0) ? $0 : nil }

        guard let ownedValid else { return externalValid }
        guard let externalValid,
              let ownedExpiry = expiresAt(ownedValid),
              let externalExpiry = expiresAt(externalValid),
              externalExpiry > ownedExpiry
        else { return ownedValid }
        return externalValid
    }
}
