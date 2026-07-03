import Foundation
import Security

/// Shared helper for storing Nucleic's **own** secrets in the login Keychain so the app reads them
/// back *silently* — without the "Nucleic wants to use your confidential information stored in
/// <item>" authorization panel.
///
/// **Why the panel appears at all.** On the macOS login Keychain, an item's access control list
/// (ACL) — not its `kSecAttrAccessible` attribute — is what decides between a silent read and the
/// authorization panel: an application named in the item's trusted-application list reads it with no
/// prompt; every other process is gated behind the panel. A generic-password item added with no
/// explicit `kSecAttrAccess` gets a *default* ACL whose lone trusted app is captured from the
/// creating binary at add-time, and that capture is brittle across app updates — a new version, a
/// re-sign, or a move can leave the running Nucleic no longer matching the stored trust, so the
/// system prompts the user to re-authorize Nucleic's access to a secret Nucleic itself owns.
///
/// **The fix.** Attach an ACL built from `SecTrustedApplicationCreateFromPath(nil, …)`, which trusts
/// *this* application by its code-signing designated requirement (stable across versions for a
/// Developer-ID-signed app). Nucleic then reads its own items with no prompt, while any unrelated
/// process still hits the panel — the secret stays gated against everything that isn't Nucleic.
///
/// This is the pattern `GitHubCredentialStore` established; centralizing it here lets every
/// Nucleic-owned store (`HostIdentityStore`, `ControlAPIKeyStore`, `RelayCredentialStore`, the
/// heartbeat install-id) share one implementation and one migration.
///
/// Not for the `Claude Code-credentials` item: that one is deliberately *shared* with Claude Code
/// and other clients and only ever updated in place (see ``ClaudeLoginKeychain``), so it must keep
/// whatever ACL its creator gave it — owning it would lock the other clients out.
enum KeychainOwnedAccess {
    /// An access object naming the running app as the sole trusted application, or `nil` if the
    /// platform can't vend one (in which case callers should fall back to a plain add rather than
    /// dropping the secret). `label` is only the human-readable name shown in Keychain Access.
    ///
    /// Uses the legacy `SecTrustedApplication`/`SecAccess` API. It's deprecated (SecKeychain is), but
    /// it remains the only way to set a *login-Keychain ACL* — the data-protection keychain has no
    /// per-app trusted-application concept — so it's still current on the macOS 26 floor.
    static func appOwned(label: String = "Nucleic") -> SecAccess? {
        var trustedApp: SecTrustedApplication?
        // A nil path means "the application calling this function" — i.e. Nucleic itself.
        guard SecTrustedApplicationCreateFromPath(nil, &trustedApp) == errSecSuccess,
              let trustedApp
        else { return nil }
        var access: SecAccess?
        guard SecAccessCreate(label as CFString, [trustedApp] as CFArray, &access) == errSecSuccess
        else { return nil }
        return access
    }

    /// `SecItemAdd` `base` (which must already carry the class / identifying attributes / value)
    /// with the app-owned ACL attached, so Nucleic reads the new item without a prompt. If the ACL
    /// can't be built or the ACL-bearing add is rejected, falls back to a plain
    /// `kSecAttrAccessibleAfterFirstUnlock` add — the prior behavior — rather than failing the
    /// write. Returns the `OSStatus` of whichever add ran.
    @discardableResult
    static func add(_ base: [String: Any], label: String = "Nucleic") -> OSStatus {
        if let access = appOwned(label: label) {
            var owned = base
            owned[kSecAttrAccess as String] = access
            let status = SecItemAdd(owned as CFDictionary, nil)
            if status == errSecSuccess { return status }
            // The ACL-bearing add was rejected — fall through to a plain add rather than losing the
            // secret. (kSecAttrAccess and kSecAttrAccessible are mutually exclusive, so swap them.)
        }
        var plain = base
        plain[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(plain as CFDictionary, nil)
    }

    /// Best-effort, one-time migration for an item an *older* Nucleic stored with no app-owned ACL:
    /// give the existing item the app-owned ACL so it stops re-prompting on future app updates.
    ///
    /// `identity` selects exactly one item (class + account/service, no value). Uses `SecItemUpdate`
    /// to set `kSecAttrAccess` in place — the item and its secret are never deleted, so a failed
    /// migration can't lose the secret. Guarded by a `UserDefaults` flag keyed on `migrationKey` so
    /// it runs at most once per install (and only flips the flag when the update actually succeeds,
    /// so a transient failure is retried next launch). A no-op when the item doesn't exist.
    static func reownOnce(identity: [String: Any], migrationKey: String, label: String = "Nucleic") {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migrationKey) else { return }
        guard let access = appOwned(label: label) else { return }
        let status = SecItemUpdate(
            identity as CFDictionary,
            [kSecAttrAccess as String: access] as CFDictionary)
        // errSecItemNotFound → nothing stored yet; the next add() owns it from birth, so consider
        // the migration settled either way and don't keep re-checking on every launch.
        if status == errSecSuccess || status == errSecItemNotFound {
            defaults.set(true, forKey: migrationKey)
        }
    }
}
