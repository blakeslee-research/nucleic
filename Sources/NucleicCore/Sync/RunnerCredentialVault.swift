import Foundation
import NucleicProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Security)
import Security
#endif

/// The runner half of the credential mesh (docs/ANTIMATTER_RUNNER.md §6, §0.2 item 5): the
/// credential-**sealing** keypair a runner generates at provisioning (distinct from its Noise
/// identity, so credentials can be re-sealed across identity rotation), the
/// `credentialNeeded` inventory, and the landing of provisioned records as 0600 files exactly
/// where the local sandbox seeding puts them — so the existing per-turn seeding (and the CLIs
/// themselves) pick them up unchanged.
///
/// Landing map (the kinds this slice serves):
///   • `claude-oauth`  → `<home>/.claude/.credentials.json` — what the `claude` CLI reads.
///   • `github-token`  → `<home>/.nucleic/github-token` (0600) + `GITHUB_TOKEN` in the daemon's
///     environment, which every spawned agent inherits. Re-exported at boot from the file.
///
/// The device-side vault (manifest mirroring across the mesh, refresh leases, the Mac's
/// Keychain-backed capture) is the remaining half of item 5; this type is deliberately only
/// what a runner needs to RECEIVE.
public struct RunnerCredentialVault: Sendable {
    /// Landing root — the daemon's `$HOME` (agents and CLIs resolve their dot-dirs from it).
    public let home: URL
    /// Raw X25519 private key bytes (kept as `Data` — `Curve25519.*.PrivateKey` isn't
    /// `Sendable` on Linux, the DeviceIdentity gotcha from §11.2).
    private let sealingKeyBytes: Data

    private static let sealingAccount = "com.nucleic.runner.credential-sealing"

    /// The daemon's effective `$HOME` — the environment first (what spawned CLIs resolve their
    /// dot-dirs from; on Linux `homeDirectoryForCurrentUser` reads passwd and IGNORES an
    /// overridden `HOME`, which would land credentials where the CLIs never look).
    public static func processHome() -> URL {
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Load the persisted sealing key or mint one (first boot). The private key never leaves
    /// this machine's secret store (Keychain on a self-hosted Mac, the 0600-file store on
    /// Linux); only the public half rides `HostMsg.credentialNeeded`.
    public static func loadOrCreate(
        home: URL = RunnerCredentialVault.processHome()
    ) -> RunnerCredentialVault {
        if let data = SealingKeyStore.load(), data.count == 32 {
            return RunnerCredentialVault(home: home, sealingKeyBytes: data)
        }
        let fresh = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        SealingKeyStore.save(fresh)
        return RunnerCredentialVault(home: home, sealingKeyBytes: fresh)
    }

    init(home: URL, sealingKeyBytes: Data) {
        self.home = home
        self.sealingKeyBytes = sealingKeyBytes
    }

    /// The public key devices seal credentials to (rides in `credentialNeeded`).
    public var sealingPublicKey: Data {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        else { return Data() }
        return key.publicKey.rawRepresentation
    }

    // MARK: - Inventory

    private var claudeOAuthPath: URL {
        home.appendingPathComponent(".claude/.credentials.json")
    }
    private var githubTokenPath: URL {
        home.appendingPathComponent(".nucleic/github-token")
    }

    /// The kinds this runner is missing — what `credentialNeeded` asks connected devices for.
    public func missingKinds() -> [CredentialKind] {
        var missing: [CredentialKind] = []
        let fm = FileManager.default
        if !fm.fileExists(atPath: claudeOAuthPath.path) { missing.append(.claudeOAuth) }
        if ProcessInfo.processInfo.environment["GITHUB_TOKEN"] == nil,
           !fm.fileExists(atPath: githubTokenPath.path) {
            missing.append(.githubToken)
        }
        return missing
    }

    // MARK: - Landing

    public struct UnsupportedKind: Error, CustomStringConvertible {
        public let description: String
    }

    /// Open one sealed record (the kind string is the AAD — a box can't be replayed as a
    /// different kind) and land the plaintext at its path, 0600 under a 0700 parent. Returns
    /// the landed path for logging.
    @discardableResult
    public func land(_ record: SealedCredentialRecord) throws -> String {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        let plaintext = try record.box.open(with: key, additionalData: record.additionalData)

        let destination: URL
        switch record.kind {
        case .claudeOAuth: destination = claudeOAuthPath
        case .githubToken: destination = githubTokenPath
        default:
            throw UnsupportedKind(description: "no landing path for credential kind \(record.kind.rawValue)")
        }

        let fm = FileManager.default
        try fm.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try plaintext.write(to: destination, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)

        if record.kind == .githubToken,
           let token = String(data: plaintext, encoding: .utf8)?
               .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            setenv("GITHUB_TOKEN", token, 1)
        }
        return destination.path
    }

    /// Boot-time re-export: a github token landed on a previous boot lives in the file; put it
    /// back into the daemon's environment so spawned agents inherit it.
    public func exportPersistedTokens() {
        guard ProcessInfo.processInfo.environment["GITHUB_TOKEN"] == nil,
              let data = try? Data(contentsOf: githubTokenPath),
              let token = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty
        else { return }
        setenv("GITHUB_TOKEN", token, 1)
    }

    // MARK: - Mirror-back (runner → device, the syncClaudeLoginBack analogue)

    /// The kinds whose in-place refresh the runner mirrors back to devices. `claude-oauth`
    /// rotates (~daily, refresh-token roll); `github-token` doesn't refresh, so it's excluded
    /// (a device change flows the other way, device→runner). Grows with the landing map.
    public static let mirrorableKinds: [CredentialKind] = [.claudeOAuth]

    /// The current on-disk plaintext for a kind the runner holds — what a session's CLI may have
    /// *refreshed* in place during a turn. Nil when absent.
    public func currentPlaintext(for kind: CredentialKind) -> Data? {
        switch kind {
        case .claudeOAuth: return try? Data(contentsOf: claudeOAuthPath)
        case .githubToken: return try? Data(contentsOf: githubTokenPath)
        default: return nil
        }
    }

    /// A content digest of the credential the runner holds for `kind` — the change signal that
    /// gates a mirror-back push (only rotated credentials propagate, so a device's Keychain isn't
    /// re-written every sweep). Nil when the runner holds none.
    public func digest(for kind: CredentialKind) -> String? {
        guard let data = currentPlaintext(for: kind) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Seal the runner's current credentials for `kinds` to a device's sealing key — the
    /// `credentialUpdate` envelope mirrored back after a refresh. Kind string is the AAD.
    /// Nil when nothing is held for any requested kind.
    public func mirrorBackEnvelope(
        for kinds: [CredentialKind], toSealingKey deviceKey: Data
    ) -> SealedCredentialEnvelope? {
        var records: [SealedCredentialRecord] = []
        for kind in kinds {
            guard let plaintext = currentPlaintext(for: kind) else { continue }
            let updatedAt = Date()
            let stub = SealedCredentialRecord(
                kind: kind, updatedAt: updatedAt,
                box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
            guard let box = try? SealedCredentialBox.seal(
                plaintext, to: deviceKey, additionalData: stub.additionalData) else { continue }
            records.append(SealedCredentialRecord(kind: kind, updatedAt: updatedAt, box: box))
        }
        return records.isEmpty ? nil : SealedCredentialEnvelope(records: records)
    }
}

/// Sealing-key persistence: Keychain on Darwin (a self-hosted Mac runner), the 0600-file
/// secret store on Linux (the runner container).
private enum SealingKeyStore {
    private static let account = "com.nucleic.runner.credential-sealing"

    #if canImport(Security)
    private static var identity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
    }

    static func load() -> Data? {
        KeychainOwnedAccess.copyData(identity)
    }

    static func save(_ data: Data) {
        var base = identity
        base[kSecValueData as String] = data
        KeychainOwnedAccess.set(base)
    }
    #else
    static func load() -> Data? {
        LinuxSecretStore.read(account: account)
    }

    static func save(_ data: Data) {
        _ = LinuxSecretStore.write(account: account, data: data)
    }
    #endif
}
