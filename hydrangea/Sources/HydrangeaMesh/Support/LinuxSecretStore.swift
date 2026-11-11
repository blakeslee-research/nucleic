import Foundation
import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if !canImport(Security)
/// Where the Keychain-backed stores keep their secrets on Linux: 0600 files under a 0700 dir,
/// one per account string — the CLOUD_RUNTIME §3.1 "0600-file secret store" seam. Inside a
/// runner container this directory lives on the container's own disk (checkpointed per
/// CLOUD_RUNTIME §3.5), never in the repo or a mount the agent works in.
struct LinuxSecretStore: Sendable {
    static var defaultBaseDirectory: URL {
        // `NUCLEIC_SECRETS_DIR` override first. Windows has no XDG convention and no dot-dir
        // habit: secrets belong in the same per-channel data root as the store
        // (docs/WINDOWS_PORT.md §4.2/§4.4), owner-only via the DACL that `SecretFile` applies
        // below. The resolution lives in `NucleicPaths` so it is unit-testable on any host.
        NucleicPaths.secretsBaseDirectory(
            environment: ProcessInfo.processInfo.environment,
            channelSuffix: NucleicPaths.channelSuffix,
            windows: NucleicPaths.hostIsWindows,
            home: FileManager.default.homeDirectoryForCurrentUser)
    }

    let baseDirectory: URL

    init(baseDirectory: URL = Self.defaultBaseDirectory) {
        self.baseDirectory = baseDirectory
    }

    private func url(for account: String) -> URL {
        // Account strings are reverse-DNS-ish identifiers; keep the mapping readable while
        // guarding against separators.
        let safe = account.replacingOccurrences(of: "/", with: "_")
        return baseDirectory.appendingPathComponent(safe)
    }

    func read(account: String) -> Data? {
        guard case .present(let data) = readStatus(account: account) else { return nil }
        return data
    }

    func readStatus(account: String) -> SecretStoreReadStatus {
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

    @discardableResult
    func write(account: String, data: Data) -> Bool {
        writeStatus(account: account, data: data) == .success
    }

    func writeStatus(account: String, data: Data) -> SecretStoreMutationStatus {
        do {
            try SecretFile.createDirectory(at: baseDirectory)
            try SecretFile.write(data, to: url(for: account))
            return .success
        } catch {
            let nsError = error as NSError
            return .failure(SecretStoreFailure(
                operation: .write, code: nsError.code, message: "Secret file write failed"))
        }
    }

    func remove(account: String) {
        _ = removeStatus(account: account)
    }

    func removeStatus(account: String) -> SecretStoreMutationStatus {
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

    /// Accounts whose file name starts with `prefix`, sorted. Never opens a file: names come
    /// from the directory listing and the type of each from `lstat`. A missing directory is an
    /// empty success; every other error is a `.list` failure, never `[]`. Dotfiles (this
    /// includes `SecretFile`'s temporary files), directories and symlinks are skipped.
    func listAccounts(prefix: String) -> Result<[String], SecretStoreFailure> {
        guard !prefix.contains("/") else {
            return .failure(SecretStoreFailure(
                operation: .list, message: "prefix contains a path separator"))
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: baseDirectory.path)
        } catch {
            let nsError = error as NSError
            if Self.isMissing(nsError) { return .success([]) }
            return .failure(SecretStoreFailure(
                operation: .list, code: Self.errorCode(nsError),
                message: "Secret directory listing failed"))
        }
        var accounts: Set<String> = []
        for name in names where !name.hasPrefix(".") && name.hasPrefix(prefix) {
            switch Self.lstatIsRegularFile(baseDirectory.appendingPathComponent(name).path) {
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

    /// Whether the account's file exists, by `lstat` alone (no open, no read). `ENOENT` is
    /// absent; `EACCES`, a non-regular file or any other error is a `.read` failure.
    func presence(account: String) -> SecretStorePresence {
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
#endif
