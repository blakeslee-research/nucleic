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

/// The device half of the credential mesh (docs/ANTIMATTER_RUNNER.md §6, §0.2 item 5): the seam
/// a Mac (or any holding device) uses to answer a runner's `HostMsg.credentialNeeded` from the
/// credentials it already holds — the Keychain OAuth blob, the managed GitHub token — sealing
/// each directly to the runner's key so the relay and control plane only ever carry ciphertext.
///
/// Reads only; it never writes. The write direction (a runner's refreshed token flowing *back*)
/// is `credentialUpdate`, landed through `ClaudeLoginKeychain.writeBackIfNewer`, the exact
/// newest-wins reconciliation the sandbox already uses.
///
/// `plaintext(for:)` is the one platform-specific point: on macOS the sources are the login
/// Keychain (`ClaudeLoginKeychain`) and `GitHubCredentialStore`; the `#else` leg lets a Linux
/// device (a spare-Mac-less self-host acting as a holder) read the same files. A kind this
/// device doesn't hold returns nil and is simply omitted from the manifest / provision.
public struct CredentialProvider: Sendable {
    /// The device id stamped as each descriptor's provenance (this device produced the capture).
    public let deviceID: String
    /// This device's credential-sealing X25519 private key bytes — the recipient key a runner
    /// seals a rotated credential (`credentialUpdate`) back to. Persisted in the secret store
    /// (Keychain / 0600 file), minted on first use. Kept as `Data` (`Curve25519.*.PrivateKey`
    /// isn't `Sendable` on Linux — the §11.2 gotcha).
    private let sealingKeyBytes: Data

    public init(deviceID: String) {
        self.deviceID = deviceID
        self.sealingKeyBytes = DeviceSealingKeyStore.loadOrCreate()
    }

    /// The public half devices advertise in their manifest so a runner can seal updates back.
    public var sealingPublicKey: Data {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        else { return Data() }
        return key.publicKey.rawRepresentation
    }

    /// The credential kinds this device can currently serve, with their freshness — the
    /// `CredentialManifest` a device gossips so a runner (and peers) know what it can provide.
    /// Carries this device's sealing key so a runner can mirror a rotated credential back.
    /// `updatedAt` is best-effort: the OAuth blob's own `expiresAt` when present (so a fresher
    /// login sorts newer across devices), else now.
    public func manifest(leases: [CredentialRefreshLease] = []) -> CredentialManifest {
        var records: [CredentialRecordDescriptor] = []
        for kind in Self.allKinds where plaintext(for: kind) != nil {
            records.append(CredentialRecordDescriptor(
                kind: kind, updatedAt: freshness(of: kind), provenanceDeviceID: deviceID))
        }
        let key = sealingPublicKey
        return CredentialManifest(
            records: records, leases: leases,
            sealingPublicKey: key.isEmpty ? nil : key)
    }

    /// Land a credential a runner mirrored back (`HostMsg.credentialUpdate`) — the cloud
    /// analogue of `syncClaudeLoginBack`. Opens each box with this device's sealing key (AAD =
    /// the kind) and reconciles it into the local source of truth, newest-wins, never
    /// downgrading or fabricating. A box that fails to open (stale key, tampered) is skipped;
    /// returns the kinds actually written.
    @discardableResult
    public func landUpdate(_ envelope: SealedCredentialEnvelope) -> [CredentialKind] {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        else { return [] }
        var landed: [CredentialKind] = []
        for record in envelope.records {
            guard let plaintext = try? record.box.open(
                with: key, additionalData: record.additionalData) else { continue }
            switch record.kind {
            case .claudeOAuth:
                // Newest-wins into the Keychain/credentials hub — same reconciliation the
                // sandbox write-back uses, so a runner's refreshed token converges every copy.
                if let json = String(data: plaintext, encoding: .utf8),
                   ClaudeLoginKeychain.shouldWriteBack(candidate: json, current: ClaudeLoginKeychain.read()) {
                    _ = ClaudeLoginKeychain.write(json)
                    landed.append(.claudeOAuth)
                }
            case .githubToken:
                // A rotated GitHub token: replace the stored one (tokens carry no freshness
                // stamp, so the runner only pushes on an actual change).
                if let token = String(data: plaintext, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty,
                   token != GitHubCredentialStore.loadToken() {
                    GitHubCredentialStore.saveToken(token)
                    landed.append(.githubToken)
                }
            default:
                break
            }
        }
        return landed
    }

    /// Seal every kind in `need` this device holds to the runner's sealing key. The kind string
    /// is the AAD (a box can't be replayed as a different kind — `SealedCredentialRecord`'s
    /// contract). Kinds not held are skipped; an empty result means "nothing to offer".
    public func sealedEnvelope(for need: WireCredentialNeed) -> SealedCredentialEnvelope? {
        var records: [SealedCredentialRecord] = []
        for kind in need.kinds {
            guard let plaintext = plaintext(for: kind) else { continue }
            let updatedAt = freshness(of: kind)
            let stub = SealedCredentialRecord(
                kind: kind, updatedAt: updatedAt,
                box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
            guard let box = try? SealedCredentialBox.seal(
                plaintext, to: need.sealingPublicKey, additionalData: stub.additionalData)
            else { continue }
            records.append(SealedCredentialRecord(kind: kind, updatedAt: updatedAt, box: box))
        }
        return records.isEmpty ? nil : SealedCredentialEnvelope(records: records)
    }

    // MARK: - Local sources

    /// Every kind this provider knows how to read. `claude-oauth` + `github-token` today —
    /// the two the runner lands (`RunnerCredentialVault`); grows in lockstep with that map.
    public static let allKinds: [CredentialKind] = [.claudeOAuth, .githubToken]

    /// The plaintext bytes for a kind, or nil when this device doesn't hold it.
    public func plaintext(for kind: CredentialKind) -> Data? {
        switch kind {
        case .claudeOAuth:
            // The login blob in the exact `.credentials.json` shape the CLI reads — Keychain
            // stores it as the bare OAuth object, so wrap it under `claudeAiOauth` if needed.
            guard let raw = ClaudeLoginKeychain.read() else { return nil }
            return Self.claudeCredentialsFileBytes(fromKeychainBlob: raw)
        case .githubToken:
            guard let token = GitHubCredentialStore.loadToken(),
                  !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return Data(token.utf8)
        default:
            return nil
        }
    }

    /// Wrap the raw Keychain OAuth value into the `{ "claudeAiOauth": { … } }` file shape the
    /// `claude` CLI reads. The Keychain item is already that object (or already wrapped, on some
    /// versions) — detect and normalize so the landed file is always CLI-valid.
    static func claudeCredentialsFileBytes(fromKeychainBlob raw: String) -> Data? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if obj["claudeAiOauth"] != nil {
            return data  // already file-shaped
        }
        let wrapped = ["claudeAiOauth": obj]
        return try? JSONSerialization.data(withJSONObject: wrapped)
    }

    /// Best-effort freshness for a kind: the OAuth `expiresAt` (ms → s) when readable, else now.
    /// A later `expiresAt` means a fresher login, so cross-device merge picks the newest.
    private func freshness(of kind: CredentialKind) -> Date {
        if kind == .claudeOAuth, let raw = ClaudeLoginKeychain.read(),
           let expiresMs = ClaudeLoginKeychain.expiresAt(raw) {
            return Date(timeIntervalSince1970: expiresMs / 1000)
        }
        return Date()
    }
}

/// The device's credential-sealing keypair persistence — the recipient key a runner seals a
/// mirrored-back credential to (`credentialUpdate`). Keychain on macOS, the 0600-file store on
/// Linux. Distinct account from the runner's own sealing key (a device is never a runner).
private enum DeviceSealingKeyStore {
    private static let account = "com.nucleic.device.credential-sealing"

    static func loadOrCreate() -> Data {
        if let data = load(), data.count == 32 { return data }
        let fresh = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        save(fresh)
        return fresh
    }

    #if canImport(Security)
    private static var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account]
    }
    private static func load() -> Data? { KeychainOwnedAccess.copyData(identity) }
    private static func save(_ data: Data) {
        var base = identity
        base[kSecValueData as String] = data
        KeychainOwnedAccess.set(base)
    }
    #else
    private static func load() -> Data? { LinuxSecretStore.read(account: account) }
    private static func save(_ data: Data) { _ = LinuxSecretStore.write(account: account, data: data) }
    #endif
}
