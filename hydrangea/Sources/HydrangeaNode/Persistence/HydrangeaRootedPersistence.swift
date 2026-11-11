import Foundation
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

// A node whose persistence lives below one directory the host names (D1 slice 7).
//
// `HydrangeaPersistenceRuntime.live` derives everything from the user running the process:
// Application Support, the user defaults domain and the platform secret medium. That is right for
// an app and wrong for a daemon, in two ways. Two daemons run by one user collide on the host
// identity, and a daemon run as a service account with no home directory (`nobody`,
// `/nonexistent`) cannot create the per-user paths at all, so its paired-devices gate fails with
// `verificationFailed`. `live(root:)` takes both from one directory instead: documents, secrets,
// and the three values the app keeps in user defaults.
//
// Layout below `root` (the same `hydrangea/` document subtree the app uses below its store root):
//
//     <root>/hydrangea/identity/paired-devices.json     node documents (HydrangeaPersistencePaths)
//     <root>/hydrangea/settings/...
//     <root>/hydrangea/secrets/<account>                0600 files in a 0700 directory
//     <root>/hydrangea/legacy/<document>.json           what the app keeps in user defaults
//     <root>/hydrangea/legacy/paired-devices.json       the pre-node paired-devices file

extension HydrangeaPersistenceRuntime {
    /// Persistence rooted at `root`: no Application Support, no user defaults, no keychain. The
    /// app never passes a root and keeps `live` byte for byte; a daemon passes its state
    /// directory.
    public static func live(root: URL) -> HydrangeaPersistenceRuntime {
        let layout = HydrangeaRootedPersistenceLayout(root: root)
        // The store-root claim (node tenancy §3.11, T0): held for the process's lifetime before
        // anything below the root is read. A root another process holds yields a runtime that
        // fails closed, every secret read, legacy document and preparation answering the refusal
        // that names the holder, instead of a second writer wedging the lock ledger.
        let refusal = claimStoreRoot(root)
        let markers = HydrangeaImportMarkerStore(url: layout.paths.importMarkers)
        let secrets = HydrangeaRootedFileSecretStore(
            directory: layout.secretsDirectory, refusal: refusal)
        return HydrangeaPersistenceRuntime(
            // Never read or written: the rooted legacy port below does not use user defaults.
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: UserDefaults(suiteName: "org.hydrangea.node.rooted") ?? .standard,
                domainName: "org.hydrangea.node.rooted"),
            legacyPortFactory: { _ -> any HydrangeaLegacyPersistencePort in
                if let refusal { return HydrangeaRefusedLegacyPersistencePort(reason: refusal) }
                return HydrangeaRootedLegacyPersistencePort(
                    documentsDirectory: layout.legacyDirectory,
                    pairedDevicesURL: layout.legacyPairedDevices)
            },
            legacySecretStore: secrets,
            nodeSecretStore: secrets,
            persistencePaths: layout.paths,
            legacyPairedDevicesURL: layout.legacyPairedDevices,
            importMarkers: markers,
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: { refusal == nil }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: {}, disable: {}, isEnabled: { refusal == nil }))
    }

    /// Claim `root` for this process (reusing this process's claim when it already holds one, as
    /// the daemon does from its start). Nil when claimed; otherwise the refusal, naming the holder.
    static func claimStoreRoot(_ root: URL) -> String? {
        do {
            _ = try HydrangeaStoreRootLock.claimForProcess(storeRoot: root)
            return nil
        } catch {
            return String(describing: error)
        }
    }
}

/// The legacy-document medium of a rooted runtime whose store root another process holds: every
/// read and write fails with the store-root refusal.
struct HydrangeaRefusedLegacyPersistencePort: HydrangeaLegacyPersistencePort {
    struct Refused: Error, CustomStringConvertible {
        let description: String
    }

    let reason: String

    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        throw Refused(description: reason)
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        throw Refused(description: reason)
    }
}

extension HydrangeaPersistenceRuntime {
    /// The LAN listener's remembered port for a rooted node: `<root>/hydrangea/legacy/lan-port`
    /// (decimal text), where the app keeps it in the user defaults. Unreadable or out of range is
    /// no preference; a failed write only loses the preference.
    public static func lanPortStore(root: URL) -> HydrangeaLANPortStore {
        let url = HydrangeaRootedPersistenceLayout(root: root).legacyDirectory
            .appendingPathComponent("lan-port")
        return HydrangeaLANPortStore(
            load: {
                guard let data = try? Data(contentsOf: url),
                    let text = String(data: data, encoding: .utf8),
                    let raw = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                    raw > 0, raw <= 65_535
                else { return nil }
                return UInt16(raw)
            },
            save: { port in
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                try? Data("\(port)\n".utf8).write(to: url, options: .atomic)
            })
    }
}

/// Every path a rooted node persists to, as a pure function of the root.
struct HydrangeaRootedPersistenceLayout: Sendable, Equatable {
    let root: URL

    var paths: HydrangeaPersistencePaths { HydrangeaPersistencePaths(durabilityStoreRoot: root) }
    var secretsDirectory: URL {
        paths.hydrangeaRoot.appendingPathComponent("secrets", isDirectory: true)
    }
    var legacyDirectory: URL {
        paths.hydrangeaRoot.appendingPathComponent("legacy", isDirectory: true)
    }
    var legacyPairedDevices: URL {
        legacyDirectory.appendingPathComponent("paired-devices.json")
    }
}

/// The platform secret medium for a rooted node: 0600 files in a 0700 directory, one per account
/// string, on every platform. A system daemon has no login keychain to use, and a file the
/// daemon's own account owns is what its state directory already is.
struct HydrangeaRootedFileSecretStore: VerifiedSecretStore {
    let directory: URL
    /// Set when the store root is held by another process (the store-root claim, T0): every
    /// operation fails with it and nothing below the root is touched.
    var refusal: String? = nil

    private func url(for account: String) -> URL {
        directory.appendingPathComponent(account.replacingOccurrences(of: "/", with: "_"))
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        if let refusal { return .failure(SecretStoreFailure(operation: .read, message: refusal)) }
        do {
            return .present(try Data(contentsOf: url(for: account)))
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain,
                nsError.code == CocoaError.fileReadNoSuchFile.rawValue
            {
                return .absent
            }
            return .failure(SecretStoreFailure(
                operation: .read, code: nsError.code, message: "Secret file read failed"))
        }
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        if let refusal { return .failure(SecretStoreFailure(operation: .write, message: refusal)) }
        do {
            try SecretFile.createDirectory(at: directory)
            try SecretFile.write(data, to: url(for: account))
            return .success
        } catch {
            let nsError = error as NSError
            return .failure(SecretStoreFailure(
                operation: .write, code: nsError.code, message: "Secret file write failed"))
        }
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        if let refusal { return .failure(SecretStoreFailure(operation: .remove, message: refusal)) }
        do {
            try FileManager.default.removeItem(at: url(for: account))
            return .success
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain,
                nsError.code == CocoaError.fileNoSuchFile.rawValue
            {
                return .success
            }
            return .failure(SecretStoreFailure(
                operation: .remove, code: nsError.code, message: "Secret file removal failed"))
        }
    }

    func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }
}

/// List and presence over `<root>/hydrangea/secrets/`, with the behaviour of the Linux file
/// store: nothing is ever opened, a missing directory lists empty, dotfiles (including
/// `SecretFile`'s temporary files), directories and symlinks are skipped, and a failure is never
/// reported as absent or as an empty list. `service` is ignored, as for every call on this store.
/// A held store root refuses both calls before the disk is touched.
extension HydrangeaRootedFileSecretStore: EnumerableSecretStore {
    func listAccounts(
        service: String?, accountPrefix: String
    ) -> Result<[String], SecretStoreFailure> {
        if let refusal { return .failure(SecretStoreFailure(operation: .list, message: refusal)) }
        guard !accountPrefix.contains("/") else {
            return .failure(SecretStoreFailure(
                operation: .list, message: "prefix contains a path separator"))
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            let nsError = error as NSError
            if Self.isMissing(nsError) { return .success([]) }
            return .failure(SecretStoreFailure(
                operation: .list, code: Self.errorCode(nsError),
                message: "Secret directory listing failed"))
        }
        var accounts: Set<String> = []
        for name in names where !name.hasPrefix(".") && name.hasPrefix(accountPrefix) {
            switch Self.lstatIsRegularFile(directory.appendingPathComponent(name).path) {
            case .success(let isRegular):
                if isRegular { accounts.insert(name) }
            case .failure(let failure):
                // Removed between the listing and the check: not an entry any more.
                if failure.code == Int(ENOENT) { continue }
                return .failure(SecretStoreFailure(
                    operation: .list, code: failure.code,
                    message: "Secret directory listing failed"))
            }
        }
        return .success(accounts.sorted())
    }

    func secretPresence(service: String?, account: String) -> SecretStorePresence {
        if let refusal { return .failure(SecretStoreFailure(operation: .read, message: refusal)) }
        guard !account.contains("/") else {
            return .failure(SecretStoreFailure(
                operation: .read, message: "account contains a path separator"))
        }
        switch Self.lstatIsRegularFile(url(for: account).path) {
        case .success(true):
            return .present
        case .success(false):
            return .failure(SecretStoreFailure(
                operation: .read, message: "Secret file is not a regular file"))
        case .failure(let failure):
            if failure.code == Int(ENOENT) { return .absent }
            return .failure(SecretStoreFailure(
                operation: .read, code: failure.code, message: "Secret file presence check failed"))
        }
    }

    private struct LstatFailure: Error { let code: Int }

    /// `lstat` (never follows a symlink): true for a regular file, false for anything else.
    private static func lstatIsRegularFile(_ path: String) -> Result<Bool, LstatFailure> {
        #if os(Windows)
        return .failure(LstatFailure(code: -1))
        #else
        var status = stat()
        guard lstat(path, &status) == 0 else { return .failure(LstatFailure(code: Int(errno))) }
        return .success(status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG))
        #endif
    }

    /// The POSIX code when Foundation carries one, otherwise Foundation's own code.
    private static func errorCode(_ error: NSError) -> Int {
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
            underlying.domain == NSPOSIXErrorDomain
        {
            return underlying.code
        }
        return error.code
    }

    private static func isMissing(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
            error.code == CocoaError.fileReadNoSuchFile.rawValue
                || error.code == CocoaError.fileNoSuchFile.rawValue
        {
            return true
        }
        return errorCode(error) == Int(ENOENT)
            && (error.domain == NSPOSIXErrorDomain || error.userInfo[NSUnderlyingErrorKey] != nil)
    }
}

/// The legacy-document medium for a rooted node: the five documents the app keeps in user
/// defaults and in its paired-devices file, held as files below the root. The shapes and
/// validation are the standalone port's, so a document that imports from one medium imports from
/// the other.
struct HydrangeaRootedLegacyPersistencePort: HydrangeaLegacyPersistencePort {
    let documentsDirectory: URL
    let pairedDevicesURL: URL

    private func file(for source: HydrangeaPersistenceSourceID) -> URL? {
        switch source {
        case .sessionMirror: documentsDirectory.appendingPathComponent("session-mirrors.json")
        case .settings: documentsDirectory.appendingPathComponent("settings.json")
        case .credentialTombstones:
            documentsDirectory.appendingPathComponent("credential-tombstones.json")
        default: nil
        }
    }

    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        switch source {
        case .sessionAttribution:
            return try canonical([HydrangeaLegacySessionAttribution]())
        case .sessionMirror, .credentialTombstones:
            return try readFile(for: source)
        case .settings:
            // The standalone port always answers a settings document, `{}` when nothing is set.
            return try readFile(for: source) ?? canonical(
                HydrangeaLegacySettingsDocument(
                    storageMode: nil, diskCapGiB: nil, snapshotSeconds: nil,
                    relayAllowed: nil, paranoidMode: nil))
        case .pairedDevices:
            return try FilePairedDeviceStore.readDocument(from: pairedDevicesURL).map(
                FilePairedDeviceStore.canonicalBytes)
        default:
            throw HydrangeaPersistenceError.notPrepared([source])
        }
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        switch source {
        case .sessionAttribution:
            guard document == (try canonical([HydrangeaLegacySessionAttribution]())) else {
                throw HydrangeaPersistenceError.notPrepared([source])
            }
        case .sessionMirror:
            if let document { _ = try JSONDecoder().decode([HydrangeaSessionMirror].self, from: document) }
            try writeFile(document, for: source)
        case .settings:
            if let document {
                _ = try JSONDecoder().decode(HydrangeaLegacySettingsDocument.self, from: document)
            }
            try writeFile(document, for: source)
        case .credentialTombstones:
            if let document { _ = try JSONDecoder().decode([CredentialTombstone].self, from: document) }
            try writeFile(document, for: source)
        case .pairedDevices:
            if let document {
                try FilePairedDeviceStore.writeDocument(
                    FilePairedDeviceStore.decodeDocument(document), to: pairedDevicesURL)
            } else {
                try FilePairedDeviceStore.removeDocument(at: pairedDevicesURL)
            }
        default:
            throw HydrangeaPersistenceError.notPrepared([source])
        }
    }

    private func readFile(for source: HydrangeaPersistenceSourceID) throws -> Data? {
        guard let url = file(for: source) else {
            throw HydrangeaPersistenceError.notPrepared([source])
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain,
                nsError.code == CocoaError.fileReadNoSuchFile.rawValue
            {
                return nil
            }
            throw error
        }
    }

    private func writeFile(_ document: Data?, for source: HydrangeaPersistenceSourceID) throws {
        guard let url = file(for: source) else {
            throw HydrangeaPersistenceError.notPrepared([source])
        }
        guard let document else {
            do { try FileManager.default.removeItem(at: url) } catch {
                let nsError = error as NSError
                guard nsError.domain == NSCocoaErrorDomain,
                    nsError.code == CocoaError.fileNoSuchFile.rawValue
                else { throw error }
            }
            return
        }
        try SecretFile.createDirectory(at: documentsDirectory)
        try SecretFile.write(document, to: url)
        guard try Data(contentsOf: url) == document else {
            throw FileHydrangeaDocumentStoreError.readBackMismatch
        }
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
