// Darwin-only by nature: distribution builds use the data-protection Keychain. On Linux the
// callers branch to the 0600-file `LinuxSecretStore` (LinuxSupport.swift) instead.
#if canImport(Security)
import Foundation
import Security

/// Shared persistence for Nucleic's own secrets that is structurally incapable of presenting a
/// Keychain authorization panel.
///
/// Developer-ID builds use the data-protection Keychain. Its access-group model follows the app's
/// signed identity across updates and channels, unlike the legacy login Keychain's per-binary ACL
/// and private partition list. Distribution packaging requires an embedded provisioning profile
/// authorizing this group, so a release can never silently regress to the prompting implementation.
///
/// Ad-hoc dev builds have no Team ID and cannot claim that group. They use a Nucleic-owned 0600 file
/// under a 0700 Application Support directory; this is stable across constant ad-hoc re-signing.
///
/// For pre-migration items, a lookup with `kSecUseAuthenticationUIFail` adopts an already-readable
/// login-Keychain value. If macOS would need to ask for a password, the old item is left untouched
/// and the lookup fails instead. No automatic Nucleic code path is allowed to raise authorization UI.
///
/// The Claude Code item is not an owned secret. `ClaudeLoginKeychain` may use the same no-UI lookup
/// to adopt an already-authorized value and to notice a newer value after an explicit
/// `claude /login`. Writes still use a distinct Nucleic-owned item; the external item is never
/// mutated.
enum KeychainOwnedAccess {
    private static let accessGroup = "L7UDTQ6F5W.xyz.blakeslee.nucleic"

    /// A harmless lookup determines whether this signature was provisioned for the shared group.
    private static let dataProtectionAvailable: Bool = {
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrAccount as String: "com.nucleic.__dp_probe__",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ] as CFDictionary, nil)
        return status != errSecMissingEntitlement
    }()

    /// Reads from the owned store, silently adopting an accessible legacy value when necessary.
    static func copyData(_ identity: [String: Any]) -> Data? {
        if dataProtectionAvailable {
            if let data = rawRead(dataProtection(identity)) { return data }
            // A previous ad-hoc build may already have moved this item to the stable file store.
            if let data = FileStore.read(identity) {
                var add = dataProtection(identity)
                add[kSecValueData as String] = data
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                if SecItemAdd(add as CFDictionary, nil) == errSecSuccess {
                    FileStore.remove(identity)
                }
                return data
            }
            guard !FileStore.legacyHandled(identity),
                  let legacy = copyLegacyDataWithoutUI(identity)
            else { return nil }
            var add = dataProtection(identity)
            add[kSecValueData as String] = legacy
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            if SecItemAdd(add as CFDictionary, nil) == errSecSuccess {
                FileStore.markLegacyHandled(identity)
            }
            return legacy
        }

        if let data = FileStore.read(identity) { return data }
        guard !FileStore.legacyHandled(identity),
              let legacy = copyLegacyDataWithoutUI(identity)
        else { return nil }
        if FileStore.write(identity, data: legacy) {
            FileStore.markLegacyHandled(identity)
        }
        return legacy
    }

    /// Reads a legacy login-Keychain item only when it is already authorized. This is also the
    /// one narrow seam used to adopt Claude's external item without ever showing a password panel.
    static func copyLegacyDataWithoutUI(_ identity: [String: Any]) -> Data? {
        rawRead(identity, authenticationUI: kSecUseAuthenticationUIFail)
    }

    /// Replaces the owned value. Neither backend is capable of presenting authorization UI.
    @discardableResult
    static func set(_ base: [String: Any], label _: String = "Nucleic") -> OSStatus {
        var identity = base
        identity.removeValue(forKey: kSecValueData as String)
        guard let data = base[kSecValueData as String] as? Data else { return errSecParam }

        let status: OSStatus
        if dataProtectionAvailable {
            let query = dataProtection(identity)
            let update = SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary)
            if update == errSecItemNotFound {
                var add = dataProtection(base)
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                status = SecItemAdd(add as CFDictionary, nil)
            } else {
                status = update
            }
        } else {
            status = FileStore.write(identity, data: data) ? errSecSuccess : errSecIO
        }
        // Only suppress the legacy value once the replacement is safely stored.
        if status == errSecSuccess { FileStore.markLegacyHandled(identity) }
        return status
    }

    /// Removes only Nucleic-owned copies. A legacy item is never touched because doing so can ask
    /// for authorization, and it may belong to an older installation or another application.
    static func remove(_ identity: [String: Any]) {
        SecItemDelete(dataProtection(identity) as CFDictionary)
        FileStore.remove(identity)
        FileStore.markLegacyHandled(identity)
    }

    private static func dataProtection(_ query: [String: Any]) -> [String: Any] {
        var q = query
        q[kSecUseDataProtectionKeychain as String] = true
        q[kSecAttrAccessGroup as String] = accessGroup
        return q
    }

    private static func rawRead(
        _ query: [String: Any], authenticationUI: CFString? = nil
    ) -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        if let authenticationUI {
            q[kSecUseAuthenticationUI as String] = authenticationUI
        }
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private enum FileStore {
        private static var directory: URL {
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Nucleic/Secrets", isDirectory: true)
        }

        private static func name(_ identity: [String: Any]) -> String {
            let fields = [kSecClass, kSecAttrService, kSecAttrAccount].map { key in
                identity[key as String].map { String(describing: $0) } ?? ""
            }
            return Data(fields.joined(separator: "\u{0}").utf8).base64EncodedString()
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "=", with: "")
        }

        private static func url(_ identity: [String: Any]) -> URL {
            directory.appendingPathComponent(name(identity))
        }

        private static func markerURL(_ identity: [String: Any]) -> URL {
            directory.appendingPathComponent(".legacy-" + name(identity))
        }

        static func read(_ identity: [String: Any]) -> Data? {
            try? Data(contentsOf: url(identity))
        }

        static func write(_ identity: [String: Any], data: Data) -> Bool {
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                let target = url(identity)
                try data.write(to: target, options: .atomic)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: target.path)
                return true
            } catch {
                return false
            }
        }

        static func remove(_ identity: [String: Any]) {
            try? FileManager.default.removeItem(at: url(identity))
        }

        static func legacyHandled(_ identity: [String: Any]) -> Bool {
            FileManager.default.fileExists(atPath: markerURL(identity).path)
        }

        static func markLegacyHandled(_ identity: [String: Any]) {
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            _ = FileManager.default.createFile(
                atPath: markerURL(identity).path,
                contents: Data(), attributes: [.posixPermissions: 0o600])
        }
    }
}
#endif
