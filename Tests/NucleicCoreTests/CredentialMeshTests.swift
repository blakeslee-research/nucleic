import Foundation
import Testing
import NucleicProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

/// The credential-mesh crypto seams (docs/COVALENCE_RUNNER.md §6, item 5): the runner landing a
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

    /// Every kind the provider advertises has a runner landing row, and vice versa — the two
    /// tables stay in lockstep (a new kind needs both, or it half-works).
    @Test func providerAndVaultKindsAgree() {
        let vaultKinds = Set(RunnerCredentialVault.supportedKinds)
        let providerKinds = Set(CredentialProvider.allKinds)
        #expect(vaultKinds == providerKinds)
        // The rotating logins mirror back; static keys / the git bundle don't.
        #expect(Set(RunnerCredentialVault.mirrorableKinds) == [.claudeOAuth, .codexAuth])
        // The git bundle is store-backed, so it has no file `Landing` row.
        #expect(!RunnerCredentialVault.landings.map(\.kind).contains(.gitCredentialBundle))
    }

    /// The Git-identity bundle survives a full JSON round-trip (the sealed payload shape) with every
    /// field — mode, secrets, and flags — intact.
    @Test func gitBundleEncodesAndDecodes() throws {
        let bundle = GitCredentialBundle(
            authMode: "managed", token: "ghp_x", sshPrivateKey: nil, sshPassphrase: nil,
            managedPrivateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nk\n-----END OPENSSH PRIVATE KEY-----",
            managedPublicKey: "ssh-ed25519 AAAA nucleic-managed", signCommits: false,
            ghForceSSH: true, gitForceSSH: true, availableInSandbox: false,
            sshConfig: "Host github.com\n  Port 443", commitName: "Nucleic", commitEmail: "n@x.dev")
        #expect(try GitCredentialBundle.decode(bundle.encoded()) == bundle)
    }

    /// A device with no usable Git credential (mode `.none` / empty slots) offers nothing to forward.
    /// Runs in the test process's own defaults domain, so it reflects an unconfigured device.
    @Test func gitBundleCaptureNilWhenInactive() {
        // The test binary has no Managed Git configured, so capture is nil (nothing to forward).
        #expect(GitCredentialBundle.capture() == nil)
    }

    /// A fresh runner (no active Git identity yet) lists the bundle in what it asks devices for, so
    /// the clone-first dispatch can seed it before it ever tries a private clone.
    @Test func freshRunnerAsksForGitBundle() {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        #expect(vault.missingKinds().contains(.gitCredentialBundle))
    }

    /// A newly added kind (Codex auth) lands to its CLI path and mirrors back like Claude.
    @Test func codexAuthLandsAndMirrors() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)

        let auth = Data(#"{"tokens":{"refresh_token":"r"},"last_refresh":"2026-07-09T10:56:59Z"}"#.utf8)
        let stub = SealedCredentialRecord(
            kind: .codexAuth, updatedAt: Date(),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            auth, to: runnerKey.publicKey.rawRepresentation, additionalData: stub.additionalData)
        let path = try vault.land(SealedCredentialRecord(kind: .codexAuth, updatedAt: Date(), box: box))
        #expect(path.hasSuffix(".codex/auth.json"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == auth)
        // Codex is mirrorable, so a device key can receive the rotation.
        let deviceKey = Curve25519.KeyAgreement.PrivateKey()
        let env = vault.mirrorBackEnvelope(for: [.codexAuth], toSealingKey: deviceKey.publicKey.rawRepresentation)
        let record = try #require(env?.records.first)
        #expect(try record.box.open(with: deviceKey, additionalData: record.additionalData) == auth)
    }

    /// An env-backed key (xAI) lands to its file AND exports its env var for spawned agents.
    @Test func apiKeyLandsToFileAndEnv() throws {
        let home = tempHome()
        defer {
            try? FileManager.default.removeItem(at: home)
            unsetenv("XAI_API_KEY")
        }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let stub = SealedCredentialRecord(
            kind: .xaiAPIKey, updatedAt: Date(),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            Data("xai-key-123".utf8), to: runnerKey.publicKey.rawRepresentation,
            additionalData: stub.additionalData)
        _ = try vault.land(SealedCredentialRecord(kind: .xaiAPIKey, updatedAt: Date(), box: box))
        #expect(ProcessInfo.processInfo.environment["XAI_API_KEY"] == "xai-key-123")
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
