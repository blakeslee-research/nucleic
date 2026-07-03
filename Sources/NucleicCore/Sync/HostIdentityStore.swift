import Foundation
import Security
import NucleicProtocol

/// Persists the Mac host's long-term `DeviceIdentity` in the login Keychain (SYNC §4.1).
/// Generated once and reused, so paired iPhones keep recognizing this Mac across launches.
public enum HostIdentityStore {
    private static let account = "com.nucleic.host.identity"
    private static let reownKey = "nucleic.keychain.reowned.hostIdentity"

    public static func loadOrCreate() -> DeviceIdentity {
        if let data = read(), let identity = try? DeviceIdentity(importingRaw: data) {
            // An older Nucleic stored this without an app-owned ACL, so it re-prompts across app
            // updates; give it the app-owned ACL once so Nucleic reads it silently thereafter.
            KeychainOwnedAccess.reownOnce(
                identity: [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: account,
                ], migrationKey: reownKey)
            return identity
        }
        let identity = DeviceIdentity()
        write(identity.exportRaw())
        return identity
    }

    private static func read() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func write(_ data: Data) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
        // App-owned ACL so Nucleic reads its own host identity back without an authorization panel.
        KeychainOwnedAccess.add([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
        ])
    }
}
