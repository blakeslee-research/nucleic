// Darwin-only by nature: distribution builds use the data-protection Keychain. On Linux the
// callers branch to the 0600-file `LinuxSecretStore` instead.
#if canImport(Security)
import Foundation
import Security

// `SecKeychainGet/SetUserInteractionAllowed` are formally deprecated but remain the ONLY API that
// suppresses the legacy Keychain ACL/partition-list password panel (the data-protection
// `kSecUseAuthenticationUI*` flags govern only Touch ID / passcode presence, not that dialog). Bind
// the C symbols directly — the deprecation rides on their Swift imports, not the raw symbols — so
// the required calls in `withoutLegacyKeychainUI` compile without deprecation warnings.
@_silgen_name("SecKeychainGetUserInteractionAllowed")
private func nucleic_SecKeychainGetUserInteractionAllowed(_ state: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus
@_silgen_name("SecKeychainSetUserInteractionAllowed")
private func nucleic_SecKeychainSetUserInteractionAllowed(_ state: DarwinBoolean) -> OSStatus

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
/// For pre-migration items, `copyLegacyDataWithoutUI` adopts an already-readable login-Keychain
/// value while `SecKeychainSetUserInteractionAllowed(false)` guarantees the read can never present
/// the legacy ACL/partition-list password panel: if macOS would need to ask, the lookup fails and
/// the old item is left untouched. No automatic Nucleic code path is allowed to raise authorization UI.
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

    /// Accounts that identify the *machine* rather than a user credential, and so must resolve to
    /// the same bytes for every Nucleic build installed on it.
    ///
    /// The backend a build reaches is a property of how it was signed: a Developer-ID build claims
    /// the shared access group and uses the data-protection Keychain, an ad-hoc dev build cannot
    /// and uses the 0600 file store. That is a fine split for a per-build credential and a
    /// correctness bug for the host identity, because both builds open the *same* data root on
    /// macOS (`NucleicPaths.dataRoot` is channel-shared here by design) — including the same
    /// Hydrangea store, whose lock ledger is stamped with the writing device's host ID
    /// (HYDRANGEA_SHARDING §17.2). Two identities over one ledger means each build reads the
    /// other's stamp as a foreign, unreachable lock authority (§17.3) and every lock wedges.
    ///
    /// Worse, the split used to be self-perpetuating: the data-protection branch adopted the file
    /// value and then *deleted* the file, so the next ad-hoc launch found nothing and minted a
    /// fresh identity, which the next Developer-ID launch ignored (its Keychain item now existed).
    /// Each round produced another orphaned device ID on the ledgers.
    ///
    /// For these accounts the file is therefore kept as a durable mirror of the Keychain value
    /// rather than consumed by it: Keychain stays authoritative for builds that have one, the file
    /// is written through on every resolution, and builds without a Keychain read the mirror. One
    /// machine, one host identity, whichever build launched first.
    private static let machineAnchoredAccounts: Set<String> = [HostIdentityStore.account]

    private static func isMachineAnchored(_ identity: [String: Any]) -> Bool {
        guard let account = identity[kSecAttrAccount as String] as? String else { return false }
        return machineAnchoredAccounts.contains(account)
    }

    /// Bring the file mirror of a machine-anchored account in line with `data`. Never removes:
    /// the mirror outliving a Keychain item is the point — it is what an ad-hoc build reads.
    private static func syncMachineAnchor(_ identity: [String: Any], data: Data) {
        guard isMachineAnchored(identity) else { return }
        var anchor = identity
        anchor.removeValue(forKey: kSecValueData as String)
        guard FileStore.read(anchor) != data else { return }
        _ = FileStore.write(anchor, data: data)
    }

    /// Reads from the owned store, silently adopting an accessible legacy value when necessary.
    static func copyData(_ identity: [String: Any]) -> Data? {
        if dataProtectionAvailable {
            if let data = rawRead(dataProtection(identity)) {
                syncMachineAnchor(identity, data: data)
                return data
            }
            // A previous ad-hoc build may already have moved this item to the stable file store.
            if let data = FileStore.read(identity) {
                var add = dataProtection(identity)
                add[kSecValueData as String] = data
                add[kSecAttrAccessible as String] = accessibility(identity)
                if SecItemAdd(add as CFDictionary, nil) == errSecSuccess,
                    !isMachineAnchored(identity)
                {
                    FileStore.remove(identity)
                }
                return data
            }
            guard !FileStore.legacyHandled(identity),
                  let legacy = copyLegacyDataWithoutUI(identity)
            else { return nil }
            var add = dataProtection(identity)
            add[kSecValueData as String] = legacy
            add[kSecAttrAccessible as String] = accessibility(identity)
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

    /// Status-bearing owned-store read for verified persistence import. Unlike `copyData`, every
    /// terminal Keychain or fallback-file error stays distinct from a genuinely absent item.
    static func copyDataStatus(_ identity: [String: Any]) -> SecretStoreReadStatus {
        if dataProtectionAvailable {
            switch rawReadStatus(dataProtection(identity)) {
            case .present(let data):
                syncMachineAnchor(identity, data: data)
                return .present(data)
            case .failure(let failure): return .failure(failure)
            case .absent: break
            }

            switch FileStore.readStatus(identity) {
            case .present(let data):
                var add = identity
                add[kSecValueData as String] = data
                let status = setStatus(add)
                guard status == errSecSuccess else {
                    return keychainFailure(.write, status)
                }
                if !isMachineAnchored(identity) { FileStore.remove(identity) }
                return .present(data)
            case .failure(let failure): return .failure(failure)
            case .absent: break
            }

            guard !FileStore.legacyHandled(identity) else { return .absent }
            switch copyLegacyDataStatusWithoutUI(identity) {
            case .present(let legacy):
                var add = identity
                add[kSecValueData as String] = legacy
                let status = setStatus(add)
                guard status == errSecSuccess else {
                    return keychainFailure(.write, status)
                }
                return .present(legacy)
            case .absent: return .absent
            case .failure(let failure): return .failure(failure)
            }
        }

        switch FileStore.readStatus(identity) {
        case .present(let data): return .present(data)
        case .failure(let failure): return .failure(failure)
        case .absent: break
        }
        guard !FileStore.legacyHandled(identity) else { return .absent }
        switch copyLegacyDataStatusWithoutUI(identity) {
        case .present(let legacy):
            var add = identity
            add[kSecValueData as String] = legacy
            let status = setStatus(add)
            guard status == errSecSuccess else {
                return keychainFailure(.write, status)
            }
            return .present(legacy)
        case .absent: return .absent
        case .failure(let failure): return .failure(failure)
        }
    }

    /// Reads a legacy login-Keychain item ONLY when this app is already trusted for it — never
    /// showing a password panel.
    ///
    /// The legacy (file-based) login Keychain shows an ACL / partition-list authorization panel
    /// ("<app> wants to use … in your keychain") when an app that isn't already in an item's access
    /// list reads it — e.g. Nucleic reading Claude Code's `Claude Code-credentials`. The
    /// data-protection flags (`kSecUseAuthenticationUI*`) govern only that Keychain's user-*presence*
    /// (Touch ID / passcode) and do NOT suppress the legacy ACL panel. The one switch that does is
    /// `SecKeychainSetUserInteractionAllowed(false)`: a read that would need the panel returns an
    /// error instead of prompting. We flip it off around the read and restore it immediately, so
    /// Nucleic can NEVER raise a Keychain password prompt — an already-trusted item still reads
    /// silently; anything else fails silently and Nucleic falls back to its own mediated credential.
    static func copyLegacyDataWithoutUI(_ identity: [String: Any]) -> Data? {
        withoutLegacyKeychainUI { rawRead(identity) }
    }

    private static func copyLegacyDataStatusWithoutUI(
        _ identity: [String: Any]
    ) -> SecretStoreReadStatus {
        var previous = DarwinBoolean(true)
        let getStatus = nucleic_SecKeychainGetUserInteractionAllowed(&previous)
        guard getStatus == errSecSuccess else { return keychainFailure(.read, getStatus) }
        let disableStatus = nucleic_SecKeychainSetUserInteractionAllowed(false)
        guard disableStatus == errSecSuccess else {
            return keychainFailure(.read, disableStatus)
        }
        let result = rawReadStatus(identity)
        let restoreStatus = nucleic_SecKeychainSetUserInteractionAllowed(previous)
        guard restoreStatus == errSecSuccess else {
            return keychainFailure(.read, restoreStatus)
        }
        return result
    }

    /// Run `body` with the legacy Keychain's interactive authorization panel disabled, restoring the
    /// prior setting afterward. `SecKeychain*` is formally deprecated but remains the ONLY API that
    /// suppresses that panel — its data-protection successors don't govern the legacy ACL dialog at
    /// all. The three symbols are bound directly (`nucleic_SecKeychain*`, top of file) so the
    /// required calls compile without deprecation warnings.
    private static func withoutLegacyKeychainUI<T>(_ body: () -> T) -> T {
        var previous = DarwinBoolean(true)
        _ = nucleic_SecKeychainGetUserInteractionAllowed(&previous)
        _ = nucleic_SecKeychainSetUserInteractionAllowed(false)
        defer { _ = nucleic_SecKeychainSetUserInteractionAllowed(previous) }
        return body()
    }

    /// Replaces the owned value. Neither backend is capable of presenting authorization UI.
    @discardableResult
    static func set(_ base: [String: Any], label _: String = "Nucleic") -> OSStatus {
        let status = persistOwnedValue(base)
        if status == errSecSuccess {
            var identity = base
            identity.removeValue(forKey: kSecValueData as String)
            FileStore.markLegacyHandled(identity)
        }
        return status
    }

    /// Status-bearing form used by `VerifiedSecretStore`.
    static func setStatus(_ base: [String: Any]) -> OSStatus {
        let status = persistOwnedValue(base)
        var identity = base
        identity.removeValue(forKey: kSecValueData as String)
        // Only suppress the legacy value once the replacement is safely stored.
        if status == errSecSuccess, !FileStore.markLegacyHandled(identity) { return errSecIO }
        return status
    }

    private static func persistOwnedValue(_ base: [String: Any]) -> OSStatus {
        var identity = base
        identity.removeValue(forKey: kSecValueData as String)
        guard let data = base[kSecValueData as String] as? Data else { return errSecParam }

        let status: OSStatus
        if dataProtectionAvailable {
            let query = dataProtection(identity)
            var updateAttributes: [String: Any] = [kSecValueData as String: data]
            // An update otherwise keeps the access class the item was created with, so a vault item
            // that predates the this-device-only rule would keep its old class. Non-vault items
            // pass only the data, exactly as before.
            if isVaultService(identity) {
                updateAttributes[kSecAttrAccessible as String] = accessibility(identity)
            }
            let update = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if update == errSecItemNotFound {
                var add = dataProtection(base)
                add[kSecAttrAccessible as String] = accessibility(base)
                status = SecItemAdd(add as CFDictionary, nil)
            } else {
                status = update
            }
            // Keep the cross-build mirror current on writes too, not only on resolution — a reset
            // that mints a new host identity must not leave an ad-hoc build reading the old one.
            if status == errSecSuccess { syncMachineAnchor(identity, data: data) }
        } else {
            status = FileStore.write(identity, data: data) ? errSecSuccess : errSecIO
        }
        return status
    }

    /// Removes only Nucleic-owned copies. A legacy item is never touched because doing so can ask
    /// for authorization, and it may belong to an older installation or another application.
    static func remove(_ identity: [String: Any]) {
        SecItemDelete(dataProtection(identity) as CFDictionary)
        FileStore.remove(identity)
        FileStore.markLegacyHandled(identity)
    }

    /// Removes all owned representations and verifies the legacy-suppression marker write.
    static func removeStatus(_ identity: [String: Any]) -> OSStatus {
        if dataProtectionAvailable {
            let status = SecItemDelete(dataProtection(identity) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { return status }
        }
        guard FileStore.removeStatus(identity), FileStore.markLegacyHandled(identity) else {
            return errSecIO
        }
        return errSecSuccess
    }

    /// Services that hold credential-vault entries start with this. Vault items are the one family
    /// stored this-device-only (HYDRANGEA_CREDENTIAL_VAULT_PLAN §3.2).
    private static let vaultServicePrefix = "hydrangea.vault"

    private static func isVaultService(_ identity: [String: Any]) -> Bool {
        guard let service = identity[kSecAttrService as String] as? String else { return false }
        return service.hasPrefix(vaultServicePrefix)
    }

    /// The access class a new or updated item is stored with.
    ///
    /// RULE: an item whose service starts with `hydrangea.vault` is
    /// `AfterFirstUnlockThisDeviceOnly` (never restored to another Mac from a backup). EVERY other
    /// item keeps `AfterFirstUnlock`, exactly what this file has always used, so no existing Claude,
    /// Git or host-identity item changes class. The service is the only input: a wrong test here
    /// would either weaken vault items or strand existing items after a migration.
    private static func accessibility(_ identity: [String: Any]) -> CFString {
        isVaultService(identity)
            ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            : kSecAttrAccessibleAfterFirstUnlock
    }

    // MARK: Listing and presence (attributes only — never returns data, never raises UI)

    /// The data-protection query behind `listAccounts`: attributes only, every match, and the
    /// authentication-UI-fail flag so an item that would need UI errors instead of prompting.
    /// NEVER sets `kSecReturnData`. Internal so the tests can assert exactly what is asked for.
    static func listQuery(service: String?) -> [String: Any] {
        var q = dataProtection([kSecClass as String: kSecClassGenericPassword])
        if let service { q[kSecAttrService as String] = service }
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        q[kSecReturnAttributes as String] = true
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return q
    }

    /// The same shape for one item: attributes only, match limit ONE. `identity` carries the class,
    /// the account and (when present) the service; the caller adds the data-protection keys.
    static func presenceQuery(_ identity: [String: Any]) -> [String: Any] {
        var q = identity
        q.removeValue(forKey: kSecValueData as String)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecReturnAttributes as String] = true
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return q
    }

    /// Account names of the owned generic-password items under `service` that start with `prefix`.
    /// `service == nil` leaves the service out of the Keychain query (any service) and matches only
    /// fallback files with an empty service field. A failure is never an empty list. The legacy
    /// login Keychain is deliberately not listed.
    static func listAccounts(
        service: String?, prefix: String
    ) -> Result<[String], SecretStoreFailure> {
        var accounts = Set<String>()
        if dataProtectionAvailable {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(listQuery(service: service) as CFDictionary, &item)
            if status == errSecSuccess {
                guard let rows = item as? [[String: Any]] else {
                    return .failure(listFailure(errSecDecode))
                }
                for row in rows {
                    if let account = row[kSecAttrAccount as String] as? String,
                        account.hasPrefix(prefix)
                    {
                        accounts.insert(account)
                    }
                }
            } else if status != errSecItemNotFound {
                return .failure(listFailure(status))
            }
        }
        // A file from an earlier ad-hoc build may not have been adopted yet; a read would adopt
        // it, so the list must already count it.
        switch FileStore.listAccounts(service: service) {
        case .success(let names):
            for name in names where name.hasPrefix(prefix) { accounts.insert(name) }
        case .failure(let failure):
            return .failure(failure)
        }
        return .success(accounts.sorted())
    }

    /// Whether the owned item exists, agreeing with what `copyDataStatus` would find (Keychain,
    /// then the ad-hoc fallback file, then a not-yet-migrated legacy item) but asking for
    /// attributes only. A failure is never `.absent`.
    static func presence(_ identity: [String: Any]) -> SecretStorePresence {
        if dataProtectionAvailable {
            switch attributesPresence(presenceQuery(dataProtection(identity))) {
            case .present: return .present
            case .failure(let failure): return .failure(failure)
            case .absent: break
            }
        }
        switch FileStore.presence(identity) {
        case .present: return .present
        case .failure(let failure): return .failure(failure)
        case .absent: break
        }
        guard !FileStore.legacyHandled(identity) else { return .absent }
        // Attributes only, so even the legacy login Keychain neither decrypts nor prompts.
        return withoutLegacyKeychainUI { attributesPresence(presenceQuery(identity)) }
    }

    private static func attributesPresence(_ query: [String: Any]) -> SecretStorePresence {
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecSuccess { return .present }
        if status == errSecItemNotFound { return .absent }
        return .failure(SecretStoreFailure(
            operation: .read, code: Int(status), message: "Keychain presence failed"))
    }

    private static func listFailure(_ status: OSStatus) -> SecretStoreFailure {
        SecretStoreFailure(operation: .list, code: Int(status), message: "Keychain list failed")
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

    private static func rawReadStatus(_ query: [String: Any]) -> SecretStoreReadStatus {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return .absent }
        guard status == errSecSuccess else { return keychainFailure(.read, status) }
        guard let data = item as? Data else { return keychainFailure(.read, errSecDecode) }
        return .present(data)
    }

    private static func keychainFailure(
        _ operation: SecretStoreOperation, _ status: OSStatus
    ) -> SecretStoreReadStatus {
        .failure(SecretStoreFailure(
            operation: operation, code: Int(status), message: "Keychain operation failed"))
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

        static func readStatus(_ identity: [String: Any]) -> SecretStoreReadStatus {
            do {
                return .present(try Data(contentsOf: url(identity)))
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSCocoaErrorDomain,
                    nsError.code == CocoaError.fileReadNoSuchFile.rawValue
                {
                    return .absent
                }
                return .failure(SecretStoreFailure(
                    operation: .read, code: nsError.code,
                    message: "Keychain fallback-file read failed"))
            }
        }

        /// Whether the fallback file exists, without opening it. `stat` rather than
        /// `FileManager.fileExists`, which hides `EACCES`; it follows a symlink as a read would.
        static func presence(_ identity: [String: Any]) -> SecretStorePresence {
            var info = stat()
            if stat(url(identity).path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFREG else {
                    return .failure(SecretStoreFailure(
                        operation: .read, code: Int(EINVAL),
                        message: "Keychain fallback-file presence failed"))
                }
                return .present
            }
            let code = errno
            if code == ENOENT { return .absent }
            return .failure(SecretStoreFailure(
                operation: .read, code: Int(code),
                message: "Keychain fallback-file presence failed"))
        }

        /// The account names of the fallback files for `service` (nil is the empty service field).
        /// A file name is the base64url of `class\0service\0account` (`name(_:)`); names that do not
        /// decode to a generic-password triple, dotfiles (this includes the `.legacy-*` markers and
        /// temporary files) and directories are skipped. Never opens a file. A missing directory is
        /// an empty success; any other error is a failure.
        static func listAccounts(service: String?) -> Result<[String], SecretStoreFailure> {
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSCocoaErrorDomain,
                    nsError.code == CocoaError.fileReadNoSuchFile.rawValue
                        || nsError.code == CocoaError.fileNoSuchFile.rawValue
                {
                    return .success([])
                }
                return .failure(SecretStoreFailure(
                    operation: .list, code: nsError.code,
                    message: "Keychain fallback-file list failed"))
            }
            let wantedClass = String(describing: kSecClassGenericPassword)
            var accounts: [String] = []
            for fileName in names where !fileName.hasPrefix(".") {
                var isDirectory: ObjCBool = false
                let path = directory.appendingPathComponent(fileName).path
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                    !isDirectory.boolValue,
                    let fields = decode(fileName), fields.count == 3,
                    fields[0] == wantedClass, fields[1] == (service ?? "")
                else { continue }
                accounts.append(fields[2])
            }
            return .success(accounts)
        }

        /// Inverse of `name(_:)`: the `class`, `service` and `account` fields, or nil.
        private static func decode(_ fileName: String) -> [String]? {
            var base64 = fileName
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            while base64.count % 4 != 0 { base64.append("=") }
            guard let data = Data(base64Encoded: base64),
                let text = String(data: data, encoding: .utf8)
            else { return nil }
            return text.components(separatedBy: "\u{0}")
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

        static func removeStatus(_ identity: [String: Any]) -> Bool {
            do {
                try FileManager.default.removeItem(at: url(identity))
                return true
            } catch {
                let nsError = error as NSError
                return nsError.domain == NSCocoaErrorDomain
                    && nsError.code == CocoaError.fileNoSuchFile.rawValue
            }
        }

        static func legacyHandled(_ identity: [String: Any]) -> Bool {
            FileManager.default.fileExists(atPath: markerURL(identity).path)
        }

        @discardableResult
        static func markLegacyHandled(_ identity: [String: Any]) -> Bool {
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                if FileManager.default.fileExists(atPath: markerURL(identity).path) { return true }
                return FileManager.default.createFile(
                    atPath: markerURL(identity).path,
                    contents: Data(), attributes: [.posixPermissions: 0o600])
            } catch {
                return false
            }
        }
    }
}
#endif
