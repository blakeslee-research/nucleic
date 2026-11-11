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

    @Test("keychain lists accounts by service and prefix without returning data")
    func keychainListsAccountsWithoutData() throws {
        let store = KeychainSecretStore()
        let service = "com.nucleic.tests.hydrangea.\(UUID().uuidString)"
        let otherService = "com.nucleic.tests.hydrangea.\(UUID().uuidString)"
        let accounts = ["list.a.two", "list.a.one", "list.b.one"]
        defer {
            for account in accounts { _ = store.removeSecret(service: service, account: account) }
            _ = store.removeSecret(service: otherService, account: "list.a.other")
        }

        #expect(store.listAccounts(service: service, accountPrefix: "list.") == .success([]))
        for account in accounts {
            #expect(store.writeSecret(
                service: service, account: account,
                data: Data("list-sentinel".utf8)) == .success)
        }
        #expect(store.writeSecret(
            service: otherService, account: "list.a.other", data: Data("x".utf8)) == .success)

        #expect(store.listAccounts(service: service, accountPrefix: "list.a.")
            == .success(["list.a.one", "list.a.two"]))
        #expect(store.listAccounts(service: service, accountPrefix: "list.")
            == .success(["list.a.one", "list.a.two", "list.b.one"]))
        #expect(store.listAccounts(service: service, accountPrefix: "nothing.")
            == .success([]))
        #expect(store.listAccounts(service: otherService, accountPrefix: "list.")
            == .success(["list.a.other"]))

        // What the list asks the Keychain for: attributes only, never the data.
        let query = MeshKeychain.listQuery(service: service)
        #expect(query[kSecReturnData as String] == nil)
        #expect(query[kSecReturnAttributes as String] as? Bool == true)
        #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String)
        #expect(query[kSecAttrService as String] as? String == service)
        #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #expect(query[kSecUseAuthenticationUI as String] as? String
            == kSecUseAuthenticationUIFail as String)
        #expect(MeshKeychain.listQuery(service: nil)[kSecAttrService as String] == nil)

        // And what the Keychain really returns for that query: no `v_Data` in any row.
        if Self.dataProtectionAvailable() {
            var item: CFTypeRef?
            #expect(SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess)
            let rows = try #require(item as? [[String: Any]])
            #expect(rows.count == accounts.count)
            for row in rows { #expect(row[kSecValueData as String] == nil) }
        }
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

    @Test("non-vault items keep the existing access class")
    func nonVaultItemsKeepAfterFirstUnlock() {
        guard Self.dataProtectionAvailable() else { return }
        let store = KeychainSecretStore()
        let afterFirstUnlock = kSecAttrAccessibleAfterFirstUnlock as String
        let services = [
            "com.nucleic.tests.hydrangea.\(UUID().uuidString)",
            // Contains the vault name but does not start with it.
            "com.nucleic.tests.hydrangea.vault.\(UUID().uuidString)",
        ]
        let account = "access.class"
        defer {
            for service in services {
                _ = store.removeSecret(service: service, account: account)
                Self.deleteRaw(service: service, account: account)
            }
        }
        for service in services {
            #expect(store.writeSecret(
                service: service, account: account, data: Data("v1".utf8)) == .success)
            #expect(Self.accessClass(service: service, account: account) == afterFirstUnlock)
            #expect(store.writeSecret(
                service: service, account: account, data: Data("v2".utf8)) == .success)
            #expect(Self.accessClass(service: service, account: account) == afterFirstUnlock)
        }
    }

    @Test("ad-hoc fallback files are included in the list")
    func adHocFallbackFilesAreListed() throws {
        let store = KeychainSecretStore()
        let service = "com.nucleic.tests.hydrangea.\(UUID().uuidString)"
        let otherService = "com.nucleic.tests.hydrangea.\(UUID().uuidString)"
        let directory = try #require(FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("Nucleic/Secrets", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])

        // The same file name `KeychainOwnedAccess.FileStore` gives an item of this identity.
        func fileName(service: String, account: String) -> String {
            let fields = [String(describing: kSecClassGenericPassword), service, account]
            return Data(fields.joined(separator: "\u{0}").utf8).base64EncodedString()
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "=", with: "")
        }
        let adopted = fileName(service: service, account: "fallback.file")
        let foreign = fileName(service: otherService, account: "fallback.file")
        let marker = ".legacy-" + fileName(service: service, account: "fallback.marker")
        let urls = [adopted, foreign, marker].map { directory.appendingPathComponent($0) }
        defer {
            for url in urls { try? FileManager.default.removeItem(at: url) }
            _ = store.removeSecret(service: service, account: "fallback.keychain")
        }
        for url in urls {
            #expect(FileManager.default.createFile(
                atPath: url.path, contents: Data("fallback-sentinel".utf8),
                attributes: [.posixPermissions: 0o600]))
        }

        #expect(store.writeSecret(
            service: service, account: "fallback.keychain", data: Data("kc".utf8)) == .success)

        // Both a Keychain (or ad-hoc file) item and the not-yet-adopted file are listed; the
        // other service's file and the `.legacy-` marker are not.
        #expect(store.listAccounts(service: service, accountPrefix: "fallback.")
            == .success(["fallback.file", "fallback.keychain"]))
        #expect(store.secretPresence(service: service, account: "fallback.file") == .present)
        // Listing and presence leave the file alone: a read would adopt it into the Keychain and
        // delete it, so a surviving file shows neither call read its data.
        #expect(FileManager.default.fileExists(atPath: urls[0].path))
        #expect(try Data(contentsOf: urls[0]) == Data("fallback-sentinel".utf8))
    }
}
#endif
