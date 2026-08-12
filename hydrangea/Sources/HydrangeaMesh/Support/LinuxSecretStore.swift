// Extraction shim: copies only the LinuxSecretStore declaration from
// Sources/NucleicCore/LinuxSupport.swift because the rest of that file is app/runtime support
// unrelated to HydrangeaMesh. SecretStore.swift needs this non-Security backend on Linux.
import Foundation

#if !canImport(Security)
/// Where the Keychain-backed stores keep their secrets on Linux: 0600 files under a 0700 dir,
/// one per account string — the CLOUD_RUNTIME §3.1 "0600-file secret store" seam. Inside a
/// runner container this directory lives on the container's own disk (checkpointed per
/// CLOUD_RUNTIME §3.5), never in the repo or a mount the agent works in.
enum LinuxSecretStore {
    static var baseDirectory: URL {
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

    private static func url(for account: String) -> URL {
        // Account strings are reverse-DNS-ish identifiers; keep the mapping readable while
        // guarding against separators.
        let safe = account.replacingOccurrences(of: "/", with: "_")
        return baseDirectory.appendingPathComponent(safe)
    }

    static func read(account: String) -> Data? {
        try? Data(contentsOf: url(for: account))
    }

    @discardableResult
    static func write(account: String, data: Data) -> Bool {
        let dir = baseDirectory
        do {
            try SecretFile.createDirectory(at: dir)
            try SecretFile.write(data, to: url(for: account))
            return true
        } catch {
            return false
        }
    }

    static func remove(account: String) {
        try? FileManager.default.removeItem(at: url(for: account))
    }
}
#endif
