#if canImport(Security)
import Foundation
import Testing

@testable import HydrangeaMesh
@testable import NucleicCore

@Suite("Hydrangea real Keychain secret store")
struct HydrangeaSecretStoreIntegrationTests {
    @Test("status-bearing Keychain round trip distinguishes absence and verifies removal")
    func keychainRoundTrip() {
        let store = KeychainSecretStore()
        let service = "com.nucleic.tests.hydrangea.\(UUID().uuidString)"
        let account = HostIdentityStore.account
        let value = Data("keychain-integration-sentinel".utf8)
        defer { _ = store.removeSecret(service: service, account: account) }

        #expect(store.removeSecret(service: service, account: account) == .success)
        #expect(store.readSecret(service: service, account: account) == .absent)
        #expect(store.writeSecret(
            service: service, account: account, data: value) == .success)
        #expect(store.readSecret(
            service: service, account: account) == .present(value))
        #expect(store.removeSecret(service: service, account: account) == .success)
        #expect(store.readSecret(service: service, account: account) == .absent)
    }

    // MARK: List, presence and access class
    //
    // Every test below uses a service of its own (`com.nucleic.tests.hydrangea.<uuid>`, or
    // `hydrangea.vault.tests.<uuid>` for the access-class rule) and removes what it wrote. None
    // touches the real `hydrangea.vault` service or any real account. `KeychainOwnedAccess` exists
    // in both HydrangeaMesh and NucleicCore, so the SDK one is named by module.

    private typealias MeshKeychain = HydrangeaMesh.KeychainOwnedAccess

    private static let accessGroup = "L7UDTQ6F5W.xyz.blakeslee.nucleic"

    /// A signed build can use the data-protection Keychain; an ad-hoc build cannot and uses the
    /// 0600 fallback files. The list and presence tests are meaningful in both, the access-class
    /// tests only with the Keychain.
    private static func dataProtectionAvailable() -> Bool {
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrAccount as String: "com.nucleic.__dp_probe__",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ] as CFDictionary, nil)
        return status != errSecMissingEntitlement
    }

    private static func dataProtectionQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The access class the Keychain itself reports for the item, or nil when there is no item.
    private static func accessClass(service: String, account: String) -> String? {
        var query = dataProtectionQuery(service: service, account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
            let attributes = item as? [String: Any]
        else { return nil }
        return attributes[kSecAttrAccessible as String] as? String
    }

    private static func deleteRaw(service: String, account: String) {
        SecItemDelete(dataProtectionQuery(service: service, account: account) as CFDictionary)
    }

    @Test("keychain presence never reads data")
    func keychainPresenceNeverReadsData() {
        let store = KeychainSecretStore()
        let service = "com.nucleic.tests.hydrangea.\(UUID().uuidString)"
        let account = "presence.item"
        let emptyAccount = "presence.empty"
        defer {
            _ = store.removeSecret(service: service, account: account)
            _ = store.removeSecret(service: service, account: emptyAccount)
        }

        #expect(store.secretPresence(service: service, account: account) == .absent)
        #expect(store.writeSecret(
            service: service, account: account,
            data: Data("presence-sentinel".utf8)) == .success)
        #expect(store.secretPresence(service: service, account: account) == .present)
        #expect(store.secretPresence(service: service, account: emptyAccount) == .absent)
        // An empty item exists, so it is present (the old data-reading check called it missing).
        #expect(store.writeSecret(
            service: service, account: emptyAccount, data: Data()) == .success)
        #expect(store.secretPresence(service: service, account: emptyAccount) == .present)
        #expect(store.secretPresence(
            service: "com.nucleic.tests.hydrangea.\(UUID().uuidString)",
            account: account) == .absent)

        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let query = MeshKeychain.presenceQuery(identity)
        #expect(query[kSecReturnData as String] == nil)
        #expect(query[kSecValueData as String] == nil)
        #expect(query[kSecReturnAttributes as String] as? Bool == true)
        #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
        #expect(query[kSecUseAuthenticationUI as String] as? String
            == kSecUseAuthenticationUIFail as String)

        #expect(store.removeSecret(service: service, account: account) == .success)
        #expect(store.secretPresence(service: service, account: account) == .absent)
    }

    @Test("vault service items are stored this-device-only")
    func vaultServiceItemsAreThisDeviceOnly() throws {
        guard Self.dataProtectionAvailable() else { return }  // the file fallback has no class
        let store = KeychainSecretStore()
        let service = "hydrangea.vault.tests.\(UUID().uuidString)"
        let account = "hydrangea.vault.entry.\(UUID().uuidString.lowercased())"
        let thisDeviceOnly = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        defer {
            _ = store.removeSecret(service: service, account: account)
            Self.deleteRaw(service: service, account: account)
        }

        // A new item.
        #expect(store.writeSecret(
            service: service, account: account, data: Data("v1".utf8)) == .success)
        #expect(Self.accessClass(service: service, account: account) == thisDeviceOnly)
        // An update keeps the class.
        #expect(store.writeSecret(
            service: service, account: account, data: Data("v2".utf8)) == .success)
        #expect(Self.accessClass(service: service, account: account) == thisDeviceOnly)
        #expect(store.readSecret(
            service: service, account: account) == .present(Data("v2".utf8)))

        // An item created earlier with the old class is moved by the next update.
        _ = store.removeSecret(service: service, account: account)
        Self.deleteRaw(service: service, account: account)
        var legacyClass = Self.dataProtectionQuery(service: service, account: account)
        legacyClass[kSecValueData as String] = Data("old".utf8)
        legacyClass[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        #expect(SecItemAdd(legacyClass as CFDictionary, nil) == errSecSuccess)
        #expect(Self.accessClass(service: service, account: account)
            == kSecAttrAccessibleAfterFirstUnlock as String)
        #expect(store.writeSecret(
            service: service, account: account, data: Data("new".utf8)) == .success)
        #expect(Self.accessClass(service: service, account: account) == thisDeviceOnly)
    }

}
#endif
