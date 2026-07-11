import Foundation
import Testing
import NucleicProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

/// The credential-mesh crypto seams (docs/ANTIMATTER_RUNNER.md §6, item 5): the runner landing a
/// sealed record, and the runner→device mirror-back — both exercised without touching a real
/// Keychain by driving the vault against a temp HOME and known keypairs.
@Suite("Credential mesh")
struct CredentialMeshTests {
    private func tempHome() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("nucleic-credmesh-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A device seals a credential to the runner's key; the runner lands it 0600 at the CLI path.
    @Test func runnerLandsASealedCredential() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)

        let secret = Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":9}}"#.utf8)
        let stub = SealedCredentialRecord(
            kind: .claudeOAuth, updatedAt: Date(),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            secret, to: runnerKey.publicKey.rawRepresentation, additionalData: stub.additionalData)
        let record = SealedCredentialRecord(kind: .claudeOAuth, updatedAt: Date(), box: box)

        let path = try vault.land(record)
        let landed = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(landed == secret)
        // 0600.
        let perms = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(perms?.int16Value == 0o600)
        // The kind is now held, so it drops out of the missing set.
        #expect(!vault.missingKinds().contains(.claudeOAuth))
    }

    /// The mirror-back: the runner seals its current credential to a *device's* key; the device
    /// opens it. Round-trips the plaintext and binds the kind as AAD (item 5, the
    /// syncClaudeLoginBack analogue).
    @Test func runnerMirrorsBackToADeviceKey() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)

        // Seed a landed claude credential (as if the CLI just refreshed it).
        let refreshed = Data(#"{"claudeAiOauth":{"accessToken":"new","refreshToken":"r2","expiresAt":99}}"#.utf8)
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try refreshed.write(to: claudeDir.appendingPathComponent(".credentials.json"))

        let deviceKey = Curve25519.KeyAgreement.PrivateKey()
        let envelope = vault.mirrorBackEnvelope(
            for: [.claudeOAuth], toSealingKey: deviceKey.publicKey.rawRepresentation)
        #expect(envelope != nil)
        let record = try #require(envelope?.records.first)
        let opened = try record.box.open(with: deviceKey, additionalData: record.additionalData)
        #expect(opened == refreshed)

        // A box sealed for this device must not open as a different kind (AAD binding).
        #expect(throws: SealedCredentialBox.SealedCredentialError.decryptFailed) {
            _ = try record.box.open(
                with: deviceKey, additionalData: Data(CredentialKind.githubToken.rawValue.utf8))
        }
    }

    /// The change-gate digest: identical bytes give one digest, a rotation gives another.
    @Test func mirrorDigestTracksRotation() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = RunnerCredentialVault(
            home: home, sealingKeyBytes: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        #expect(vault.digest(for: .claudeOAuth) == nil)  // nothing landed yet

        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let file = claudeDir.appendingPathComponent(".credentials.json")
        try Data("v1".utf8).write(to: file)
        let d1 = vault.digest(for: .claudeOAuth)
        try Data("v2".utf8).write(to: file)
        let d2 = vault.digest(for: .claudeOAuth)
        #expect(d1 != nil && d2 != nil && d1 != d2)
    }
}
