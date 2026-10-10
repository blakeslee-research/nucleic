import Foundation
import HydrangeaCore
import HydrangeaMesh

#if !canImport(Security)
/// Where the Keychain-backed stores keep their secrets on Linux: 0600 files under a 0700 dir,
/// one per account string — the CLOUD_RUNTIME §3.1 "0600-file secret store" seam. Inside a
/// runner container this directory lives on the container's own disk (checkpointed per
/// CLOUD_RUNTIME §3.5), never in the repo or a mount the agent works in.
struct LinuxSecretStore: Sendable {
    static var defaultBaseDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["NUCLEIC_SECRETS_DIR"],
            !override.isEmpty
        {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #if os(Windows)
        // Windows has no XDG convention and no dot-dir habit: secrets belong in the same
        // per-channel data root as the store (docs/WINDOWS_PORT.md §4.2/§4.4), owner-only via
        // the DACL that `SecretFile` applies below.
        return NucleicPaths.secretsDirectory
        #else
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".config/nucleic/secrets", isDirectory: true)
        #endif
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
}
#endif
