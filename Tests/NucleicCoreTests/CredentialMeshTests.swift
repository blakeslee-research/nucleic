import Foundation
import GRDB
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaTestSupport

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaCore
@testable import HydrangeaNode
@testable import NucleicCore

private let projectKeyPermissionChecksAreEffective = getuid() != 0

/// The credential-mesh crypto seams (docs/HYDRANGEA_RUNNER.md §6, item 5): the runner landing a
/// sealed record, and the runner→device mirror-back — both exercised without touching a real
/// Keychain by driving the vault against a temp HOME and known keypairs. Serialized: the
/// env-backed landing/removal tests mutate the process environment (`setenv`/`unsetenv`), so
/// parallel execution races their assertions against each other.
@Suite("Credential mesh", .serialized)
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
        // The rotating logins mirror back; static keys / the git bundle don't. (`grokConfig` is
        // Grok's non-secret model config — it rides along but never rotates.)
        #expect(Set(RunnerCredentialVault.mirrorableKinds)
            == [.claudeOAuth, .codexAuth, .grokAuth])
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

    #if !canImport(Security)
    /// A landed github token is adopted as the Managed Git credential (token mode) when nothing
    /// else is configured — closing the createProject-before-gitCredentialBundle race — and a
    /// mesh-wide token deletion tears the adopted config back down. Linux-only: adoption writes
    /// the real credential store, which on a Mac is the developer's own Keychain.
    @Test func landedGitHubTokenAdoptedAndRevoked() throws {
        let home = tempHome()
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(
            home: home, sealingKeyBytes: runnerKey.rawRepresentation,
            tombstones: tempTombstoneStore())
        defer {
            try? FileManager.default.removeItem(at: home)
            GitHubCredentialStore.deleteToken()
            UserDefaults.standard.removeObject(forKey: GitHubCredentialSettings.authModeKey)
            unsetenv("GITHUB_TOKEN")
        }
        #expect(!GitHubCredentialConfig.current().isActive)  // the test domain starts unconfigured

        // Land a sealed github token (writes the 0600 file + exports GITHUB_TOKEN).
        let token = Data("ghp_adopted".utf8)
        let stub = SealedCredentialRecord(
            kind: .githubToken, updatedAt: Date(),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            token, to: runnerKey.publicKey.rawRepresentation, additionalData: stub.additionalData)
        _ = try vault.land(SealedCredentialRecord(kind: .githubToken, updatedAt: Date(), box: box))

        #expect(vault.adoptGitHubTokenFallback())
        #expect(GitHubCredentialSettings.authMode == .token)
        #expect(GitHubCredentialStore.loadToken() == "ghp_adopted")
        #expect(GitHubCredentialConfig.current().isActive)
        // A second adopt is a no-op: the config is already active.
        #expect(!vault.adoptGitHubTokenFallback())

        // Mesh-wide deletion: the adopted token-mode config is torn down with the file.
        #expect(try vault.remove(.githubToken))
        #expect(GitHubCredentialSettings.authMode == .none)
        #expect(GitHubCredentialStore.loadToken() == nil)
    }
    #endif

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

    /// The Grok subscription login lands at the path the CLI reads and mirrors back like the other
    /// two rotating logins — a containerized `grok` refreshes its access token in place, so without
    /// the mirror-back the fresher token would stay trapped on the runner.
    @Test func grokAuthLandsAndMirrors() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)

        let auth = Data(Self.grokLogin(expiresAt: "2026-08-09T12:00:00Z").utf8)
        let stub = SealedCredentialRecord(
            kind: .grokAuth, updatedAt: Date(),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            auth, to: runnerKey.publicKey.rawRepresentation, additionalData: stub.additionalData)
        let path = try vault.land(
            SealedCredentialRecord(kind: .grokAuth, updatedAt: Date(), box: box))
        #expect(path.hasSuffix(".grok/auth.json"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == auth)
        #expect(!vault.missingKinds().contains(.grokAuth))

        let deviceKey = Curve25519.KeyAgreement.PrivateKey()
        let env = vault.mirrorBackEnvelope(
            for: [.grokAuth], toSealingKey: deviceKey.publicKey.rawRepresentation)
        let record = try #require(env?.records.first)
        #expect(try record.box.open(with: deviceKey, additionalData: record.additionalData) == auth)

        // "Sign out on all devices": the landed file goes, and the runner re-asks for the kind.
        #expect(try vault.remove(.grokAuth))
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(vault.missingKinds().contains(.grokAuth))
    }

    /// The suppression clock for a Grok record is the credential's own `expires_at` — the CLI
    /// rotates in place and pushes it forward, so it's what distinguishes a genuine post-deletion
    /// re-login from a stale holder replaying a revoked one.
    @Test func grokIntrinsicStampIsExpiresAt() {
        let json = Data(Self.grokLogin(expiresAt: "2026-08-09T12:00:00Z").utf8)
        #expect(CredentialProvider.intrinsicStamp(of: .grokAuth, json)
            == Date(timeIntervalSince1970: 1_786_276_800))
        // Junk and stampless kinds fall back to the wire stamp (nil here).
        #expect(CredentialProvider.intrinsicStamp(of: .grokAuth, Data("junk".utf8)) == nil)
        #expect(CredentialProvider.intrinsicStamp(of: .grokConfig, Data("model=x".utf8)) == nil)
    }

    /// A `~/.grok/auth.json` in the shape Nucleic writes and the CLI accepts.
    private static func grokLogin(
        expiresAt: String = "2026-08-09T12:00:00Z", authMode: String = "oidc"
    ) -> String {
        """
        {"\(GrokCredentialFormat.xaiScopeID)":{"key":"xai-acc","access_token":"xai-acc",\
        "refresh_token":"xai-ref","expires_at":"\(expiresAt)",\
        "create_time":"2026-08-09T11:00:00Z","user_id":"user-1","auth_mode":"\(authMode)"}}
        """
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

    // MARK: Mesh-wide credential deletion (tombstones)

    /// A tombstone store scoped to a throwaway defaults suite, so tests never touch the real
    /// domain and never see each other's stones.
    private func tempTombstoneStore() -> CredentialTombstoneStore {
        CredentialTombstoneStore(defaults: UserDefaults(
            suiteName: "nucleic-test-tombstones-\(UUID().uuidString)")!)
    }

    /// The store merges `deletedAt`-monotonic: a fresh stone lands (and persists), a replay
    /// and a stale copy are no-ops — that no-op is what terminates the gossip wave.
    @Test func tombstoneStoreMergesMonotonically() {
        let store = tempTombstoneStore()
        let early = CredentialTombstone(
            kind: .claudeOAuth, deletedAt: Date(timeIntervalSince1970: 1_000),
            originDeviceID: "dev-a")
        #expect(store.record([early]) == [early])
        #expect(store.record([early]).isEmpty)  // replay: no new information
        let stale = CredentialTombstone(
            kind: .claudeOAuth, deletedAt: Date(timeIntervalSince1970: 500),
            originDeviceID: "dev-b")
        #expect(store.record([stale]).isEmpty)  // older: no new information
        let bumped = CredentialTombstone(
            kind: .claudeOAuth, deletedAt: Date(timeIntervalSince1970: 2_000),
            originDeviceID: "dev-b")
        #expect(store.record([bumped]) == [bumped])  // a bump supersedes
        #expect(store.all() == [bumped])
        #expect(store.suppresses(kind: .claudeOAuth, updatedAt: Date(timeIntervalSince1970: 2_000)))
        #expect(!store.suppresses(kind: .claudeOAuth, updatedAt: Date(timeIntervalSince1970: 2_001)))
        #expect(!store.suppresses(kind: .codexAuth, updatedAt: Date(timeIntervalSince1970: 0)))
    }

    /// The runner's landing side of a deletion: the landed file is removed and the exported
    /// env var unset, so spawned agents stop inheriting the deleted secret.
    @Test func vaultRemoveDeletesFileAndEnv() throws {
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
        let path = try vault.land(SealedCredentialRecord(kind: .xaiAPIKey, updatedAt: Date(), box: box))
        #expect(FileManager.default.fileExists(atPath: path))

        #expect(try vault.remove(.xaiAPIKey))
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(ProcessInfo.processInfo.environment["XAI_API_KEY"] == nil)
        // The kind is missing again, so the runner re-asks connecting devices for it.
        #expect(vault.missingKinds().contains(.xaiAPIKey))
        // Idempotent: removing an absent kind reports nothing removed.
        #expect(!(try vault.remove(.xaiAPIKey)))
    }

    /// The resurrection gate: a stale holder re-provisioning a deleted revision is refused,
    /// while a strictly newer login (post-deletion re-auth) still lands.
    @Test func vaultRefusesRecordsATombstoneSuppresses() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let store = tempTombstoneStore()
        let vault = RunnerCredentialVault(
            home: home, sealingKeyBytes: runnerKey.rawRepresentation, tombstones: store)

        let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        store.record([CredentialTombstone(
            kind: .claudeOAuth, deletedAt: deletedAt, originDeviceID: "dev-a")])

        func sealedRecord(updatedAt: Date) throws -> SealedCredentialRecord {
            let stub = SealedCredentialRecord(
                kind: .claudeOAuth, updatedAt: updatedAt,
                box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
            let box = try SealedCredentialBox.seal(
                Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r"}}"#.utf8),
                to: runnerKey.publicKey.rawRepresentation, additionalData: stub.additionalData)
            return SealedCredentialRecord(kind: .claudeOAuth, updatedAt: updatedAt, box: box)
        }

        // The stale revision (at the deletion instant) is refused…
        #expect(throws: RunnerCredentialVault.SuppressedByTombstone.self) {
            _ = try vault.land(try sealedRecord(updatedAt: deletedAt))
        }
        // …a genuinely newer login lands.
        let fresh = try sealedRecord(updatedAt: deletedAt.addingTimeInterval(60))
        #expect(try vault.land(fresh).hasSuffix(".claude/.credentials.json"))
    }

    @Test func nodeOwnedTombstoneSnapshotSuppressesWithoutDefaultsAuthority() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let stone = CredentialTombstone(
            kind: .claudeOAuth, deletedAt: deletedAt, originDeviceID: "node-owner")
        let vault = RunnerCredentialVault(
            home: home,
            sealingKeyBytes: runnerKey.rawRepresentation)

        let stub = SealedCredentialRecord(
            kind: .claudeOAuth,
            updatedAt: deletedAt,
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r"}}"#.utf8),
            to: runnerKey.publicKey.rawRepresentation,
            additionalData: stub.additionalData)
        #expect(throws: RunnerCredentialVault.SuppressedByTombstone.self) {
            _ = try vault.land(SealedCredentialRecord(
                kind: .claudeOAuth, updatedAt: deletedAt, box: box),
                tombstones: [stone])
        }

        let provider = CredentialProvider(deviceID: "device-a", tombstones: [stone])
        #expect(provider.recordedTombstones() == [stone])
    }

    /// The suppression clock is the credential's OWN stamp, parsed from the payload: Claude's
    /// `expiresAt` (ms) and Codex's `last_refresh` (s). A mirror-back's wire stamp is just
    /// "now", so judging suppression on it would let a bumped Claude tombstone (future-dated)
    /// wrongly swallow a genuine post-deletion re-login.
    @Test func intrinsicStampParsesTheCredentialClock() {
        let claude = Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":2000000}}"#.utf8)
        #expect(CredentialProvider.intrinsicStamp(of: .claudeOAuth, claude)
            == Date(timeIntervalSince1970: 2_000))
        let codex = Data(#"{"tokens":{"refresh_token":"r"},"last_refresh":"2026-07-09T10:00:00Z"}"#.utf8)
        #expect(CredentialProvider.intrinsicStamp(of: .codexAuth, codex) != nil)
        // Stampless kinds (API keys) and junk fall back to the wire stamp (nil here).
        #expect(CredentialProvider.intrinsicStamp(of: .anthropicAPIKey, Data("sk-x".utf8)) == nil)
        #expect(CredentialProvider.intrinsicStamp(of: .claudeOAuth, Data("junk".utf8)) == nil)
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

    // MARK: - Hydrangea project keys, vault side (slice-4 §8.2)

    private func projectKeyBundle(
        producer: String = "mac-a",
        revision: UInt64 = 1,
        revisedAt: Date,
        _ generations: [UUID: [UInt64: UInt8]]
    ) -> HydrangeaProjectKeyBundle {
        HydrangeaProjectKeyBundle(
            producerDeviceID: producer, producerRevision: revision, revisedAt: revisedAt,
            projects: generations.map { projectUUID, seeds in
                HydrangeaProjectKeyBundle.Project(
                    projectUUID: projectUUID,
                    generations: seeds.map {
                        .init(generation: $0.key, keyBytes: Data(repeating: $0.value, count: 32))
                    },
                    activeGeneration: seeds.keys.max() ?? 1,
                    revisedAt: revisedAt)
            })
    }

    /// Seal a bundle to the runner exactly as `CredentialProvider.sealedEnvelope` does: kind as
    /// AAD, and the outer `updatedAt` equal to the bundle's own `revisedAt`.
    private func sealedProjectKeys(
        _ bundle: HydrangeaProjectKeyBundle, to publicKey: Data
    ) throws -> SealedCredentialRecord {
        let kind = CredentialKind.hydrangeaProjectKeyBundle
        let stub = SealedCredentialRecord(
            kind: kind, updatedAt: bundle.revisedAt,
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        return SealedCredentialRecord(
            kind: kind, updatedAt: bundle.revisedAt,
            box: try SealedCredentialBox.seal(
                bundle.encoded(), to: publicKey, additionalData: stub.additionalData))
    }

    /// The aggregate is a secret file: 0700 directory, 0600 file, at the one frozen path. A
    /// world-readable project key is the same failure as a world-readable OAuth token.
    @Test func projectKeyAggregateIsWrittenOwnerOnly() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try vault.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(revisedAt: at, [UUID(): [1: 0xA1]]),
                to: runnerKey.publicKey.rawRepresentation),
            from: "mac-a")

        let directory = home.appendingPathComponent(".nucleic", isDirectory: true)
        let file = directory.appendingPathComponent("hydrangea-project-keys.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        let fm = FileManager.default
        #expect(try (fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?
            .intValue == 0o700)
        #expect(try (fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?
            .intValue == 0o600)
        // Persisted, not in-memory: the bytes on disk decode back to the same holdings.
        #expect(!vault.projectKeyGenerations().isEmpty)
    }

    /// Reboot: a fresh vault over the same HOME sees what the previous process landed, without
    /// any Mac reconnecting. This is what lets a restarted runner materialize a project it
    /// already holds the key for.
    @Test func projectKeysReloadAcrossVaultInstances() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let uuid = UUID()

        let booted = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        #expect(booted.missingKinds().contains(.hydrangeaProjectKeyBundle))
        #expect(booted.projectKeyDescriptor(deviceID: "runner-1") == nil)
        _ = try booted.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(revisedAt: at, [uuid: [1: 0xA1]]), to: publicKey),
            from: "mac-a")

        let rebooted = RunnerCredentialVault(
            home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        #expect(!rebooted.missingKinds().contains(.hydrangeaProjectKeyBundle))
        #expect(rebooted.custodyRecoveryGeneration(uuid, 1) != nil)
        #expect(rebooted.projectKeyGenerations()
            == [HydrangeaDecryptableProjectKey(projectUUID: uuid, generation: 1)])
        #expect(rebooted.projectKeyDescriptor(deviceID: "runner-1")
            == booted.projectKeyDescriptor(deviceID: "runner-1"))
        #expect(rebooted.landedProjectKeyRevisions() == ["mac-a": 1])
    }

    /// A later producer revision landed by a *different* vault instance merges into the same
    /// persisted aggregate rather than replacing it — the file, not the instance, is the state.
    @Test func projectKeyRevisionsMergeIntoThePersistedAggregate() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let uuid = UUID()

        let first = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        _ = try first.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(revisedAt: t0, [uuid: [1: 0xA1]]), to: publicKey),
            from: "mac-a")
        let firstStamp = try #require(first.projectKeyDescriptor(deviceID: "runner-1")?.updatedAt)

        let second = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let outcome = try second.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(
                    revision: 2, revisedAt: t0.addingTimeInterval(60), [uuid: [1: 0xA1, 2: 0xA2]]),
                to: publicKey),
            from: "mac-a")
        #expect(outcome.changed)
        #expect(outcome.added
            == [HydrangeaDecryptableProjectKey(projectUUID: uuid, generation: 2)])
        // Both instances read the same file, so the first one sees the merge too.
        #expect(first.custodyRecoveryGeneration(uuid, 2) != nil)
        #expect(first.custodyRecoveryGeneration(uuid, 1) != nil)
        let merged = try #require(first.projectKeyDescriptor(deviceID: "runner-1")?.updatedAt)
        #expect(merged > firstStamp)
    }

    @Test func projectKeyLandingRepreflightsWhenTheAggregateChangesBeforeCommit() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let projectA = UUID()
        let projectB = UUID()
        let vault = RunnerCredentialVault(
            home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        _ = try vault.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(revisedAt: t0, [projectA: [1: 0xA1]]), to: publicKey),
            from: "mac-a")

        let concurrent = RunnerCredentialVault(
            home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        var preflightCallbacks = 0
        let outcome = try vault.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(
                    revision: 2, revisedAt: t0.addingTimeInterval(120),
                    [projectA: [1: 0xA1, 2: 0xA2]]),
                to: publicKey),
            from: "mac-a",
            beforeMerge: { _ in
                preflightCallbacks += 1
                guard preflightCallbacks == 1 else { return }
                _ = try concurrent.landProjectKeyBundle(
                    try sealedProjectKeys(
                        projectKeyBundle(
                            producer: "mac-b", revisedAt: t0.addingTimeInterval(60),
                            [projectB: [1: 0xB1]]),
                        to: publicKey),
                    from: "mac-b")
            })

        #expect(preflightCallbacks == 2)
        #expect(outcome.added.contains(
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 2)))
        #expect(Set(vault.projectKeyGenerations()) == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1),
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 2),
            HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1),
        ])
    }

    /// The generic removal API must never collapse a failed verified project-key purge into
    /// `false`: callers have to choose the explicit two-store lifecycle operation.
    @Test func genericRemovalRefusesTheProjectKeyKind() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let uuid = UUID()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        _ = try vault.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(revisedAt: at, [uuid: [1: 0xA1]]), to: publicKey),
            from: "mac-a")

        let file = home.appendingPathComponent(".nucleic/hydrangea-project-keys.json")
        #expect(throws: RunnerCredentialVault.UnsupportedKind.self) {
            try vault.remove(.hydrangeaProjectKeyBundle)
        }
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(vault.custodyRecoveryGeneration(uuid, 1) != nil)
        #expect(vault.projectKeyGenerations()
            == [HydrangeaDecryptableProjectKey(projectUUID: uuid, generation: 1)])
        #expect(!vault.missingKinds().contains(.hydrangeaProjectKeyBundle))

        #expect(try vault.purgeProjectKeys())
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func tombstoneReconstructionDistinguishesAbsentFromCorruptAggregate() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = RunnerCredentialVault(
            home: home,
            sealingKeyBytes: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)

        #expect(try vault.tombstonedProjectKeyGenerations().isEmpty)

        let directory = home.appendingPathComponent(".nucleic", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(
            to: directory.appendingPathComponent("hydrangea-project-keys.json"))
        #expect(throws: HydrangeaProjectKeyStoreError.corruptStore) {
            try vault.tombstonedProjectKeyGenerations()
        }
    }

    /// Project keys are a supported kind but never an exported one: they have no landing row, so
    /// no file path and no environment variable, and they are not mirrorable. A key that reached
    /// a CLI's environment would leave the custody boundary entirely.
    @Test func projectKeysAreSupportedButNeverExported() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try vault.landProjectKeyBundle(
            try sealedProjectKeys(
                projectKeyBundle(revisedAt: at, [UUID(): [1: 0xA1]]), to: publicKey),
            from: "mac-a")

        #expect(RunnerCredentialVault.supportedKinds.contains(.hydrangeaProjectKeyBundle))
        #expect(!RunnerCredentialVault.mirrorableKinds.contains(.hydrangeaProjectKeyBundle))
        #expect(!RunnerCredentialVault.landings.contains { $0.kind == .hydrangeaProjectKeyBundle })
        // Nothing in the export table names the kind, so the export pass cannot touch it; assert
        // on the whole environment rather than one variable so a future landing row is caught.
        let before = ProcessInfo.processInfo.environment
        vault.exportPersistedTokens()
        let after = ProcessInfo.processInfo.environment
        #expect(after == before)
        // The bundle is still held — it was excluded from export, not dropped.
        #expect(vault.currentPlaintext(for: .hydrangeaProjectKeyBundle) != nil)
        // The provider and vault still agree on the supported set with the new kind in it.
        #expect(Set(RunnerCredentialVault.supportedKinds) == Set(CredentialProvider.allKinds))
    }
}

// MARK: - Purge failure, and the lifecycle purges around it (slice-4 §4.3)

/// File scope rather than members of the suite below: the escrow recovery closure handed to
/// `HydrangeaDurabilityEscrowSeam.runner` is `@Sendable`, and a `static let` on a `@MainActor`
/// suite would be main-actor isolated and unreadable from it. The suite above is not `@MainActor`
/// and its `tempHome`/`projectKeyBundle`/`sealedProjectKeys` helpers are private *instance*
/// methods, so the equivalents used here are declared separately rather than shared.
private let purgeProducerDeviceID = "MAC-PURGE-PRODUCER"
private let purgeRunnerDeviceID = "CLOUD-PURGE-RUNNER"
private let purgeTick = Date(timeIntervalSince1970: 1_700_000_000)

/// Whether this filesystem actually refuses to unlink a `UF_IMMUTABLE` file.
///
/// That flag is how the purge-failure test injects its failure: it is the one lever that breaks
/// `removeKeyFile` (an `unlink` that returns EPERM) while leaving the *containing directory*
/// writable, so `suppress` — which writes `keys/suppressed.json` alongside the key files — still
/// succeeds and the two halves of §4.3 stay independently observable. Probed rather than assumed:
/// a filesystem that ignores the flag would turn the injection into a silent no-op and the test
/// into a second success control.
private let supportsImmutableFiles: Bool = {
    let manager = FileManager.default
    let probe = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("nucleic-immutable-probe-\(UUID().uuidString)")
    guard manager.createFile(atPath: probe.path, contents: Data([0])) else { return false }
    func clear() {
        try? manager.setAttributes([.immutable: false], ofItemAtPath: probe.path)
        try? manager.removeItem(at: probe)
    }
    do {
        try manager.setAttributes([.immutable: true], ofItemAtPath: probe.path)
    } catch {
        clear()
        return false
    }
    do {
        try manager.removeItem(at: probe)
        clear()  // The unlink went through, so the flag buys nothing here.
        return false
    } catch {
        clear()
        return true
    }
}()

private func purgeTestDirectory(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("nucleic-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// One project, explicit generations, and an optional revoke threshold — the shape the runner
/// store's merge actually keys off. The same generation must carry the same bytes across bundles
/// or `validateGenerationConflicts` rejects the second one, so callers reuse the seed byte.
private func purgeProjectKeysBundle(
    producer: String = purgeProducerDeviceID,
    revision: UInt64,
    revisedAt: Date,
    project: UUID,
    generations: [UInt64: UInt8],
    active: UInt64,
    revokedThrough: UInt64? = nil
) -> HydrangeaProjectKeyBundle {
    HydrangeaProjectKeyBundle(
        producerDeviceID: producer, producerRevision: revision, revisedAt: revisedAt,
        projects: [HydrangeaProjectKeyBundle.Project(
            projectUUID: project,
            generations: generations.sorted { $0.key < $1.key }.map {
                .init(generation: $0.key, keyBytes: Data(repeating: $0.value, count: 32))
            },
            activeGeneration: active,
            revisedAt: revisedAt,
            revokedThroughGeneration: revokedThrough,
            revokedAt: revokedThrough == nil ? nil : revisedAt)])
}

/// Seal exactly as `CredentialProvider.sealedEnvelope` does: the kind as AAD, and an outer
/// `updatedAt` equal to the bundle's own `revisedAt` (the merge rejects any other pairing).
private func purgeSealedProjectKeys(
    _ bundle: HydrangeaProjectKeyBundle, to publicKey: Data
) throws -> SealedCredentialRecord {
    let kind = CredentialKind.hydrangeaProjectKeyBundle
    let stub = SealedCredentialRecord(
        kind: kind, updatedAt: bundle.revisedAt,
        box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
    return SealedCredentialRecord(
        kind: kind, updatedAt: bundle.revisedAt,
        box: try SealedCredentialBox.seal(
            bundle.encoded(), to: publicKey, additionalData: stub.additionalData))
}

private func purgeSlot(_ project: UUID, _ generation: UInt64) -> HydrangeaDecryptableProjectKey {
    HydrangeaDecryptableProjectKey(projectUUID: project, generation: generation)
}

private struct PurgeInjectedFailure: Error {}

private actor ProjectKeyLifecycleTestBarrier {
    private var reached = false
    private var released = false
    private var reachedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        reached = true
        let waiters = reachedWaiters
        reachedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilReached() async {
        guard !reached else { return }
        await withCheckedContinuation { reachedWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

/// In-memory secret medium for the isolated persistence runtime below. The composition root hands
/// the runtime `SecretStores.default`, which on this host is the real login keychain; a unit test
/// must not reconcile or mint a host identity there.
private final class PurgeSecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data]

    init(values: [String: Data] = [:]) { self.values = values }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.lock()
        defer { lock.unlock() }
        return values[account].map(SecretStoreReadStatus.present) ?? .absent
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        lock.lock()
        values[account] = data
        lock.unlock()
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        lock.lock()
        values[account] = nil
        lock.unlock()
        return .success
    }

    func get(service: String?, account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }
}

/// The purge fixture resets the coordinator-owned secret media to empty. Production subsequently
/// remints through its platform identity store; this isolated test runtime has no such platform
/// store, so give node lifecycle an equivalent two-generation identity source.
private final class PurgeResetIdentityLoader: @unchecked Sendable {
    private let lock = NSLock()
    private let before = DeviceIdentity()
    private let after = DeviceIdentity()
    private var wasReset = false

    func load() -> DeviceIdentity {
        lock.lock()
        defer { lock.unlock() }
        return wasReset ? after : before
    }

    func reset() {
        lock.lock()
        wasReset = true
        lock.unlock()
    }

    func currentHostID() -> String { load().hostID }
}

/// The isolated runtime plus everything it owns on disk, so the fixture can take it all back down.
private struct PurgeIsolatedPersistence {
    let runtime: HydrangeaPersistenceRuntime
    let defaults: UserDefaults
    let suiteName: String
    let root: URL

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

/// A persistence runtime this node can actually *write* through.
///
/// `AppStore` composes its runtime against `UserDefaults.standard` under the bundle identifier,
/// which in a swiftpm test process is the `com.nucleic.tests.swiftpm` placeholder. Reads survive
/// that — a missing persistent domain simply reads nil — but the first *write* fails
/// `HydrangeaVerifyingUserDefaults` verification with `missingPersistentDomain`, and
/// `replaceLiveDocument` latches that source to `.failed` for the rest of the process. The
/// self-revocation case below needs a committed `.credentialTombstones` merge before it reaches
/// the purge at all (`applyCredentialRevocation` returns early when the merge yields nothing), so
/// without this it could only ever pass vacuously. A per-test suite domain materializes on its
/// first write, which is what makes the merge commit here exactly as it does on a device.
private func makePurgeIsolatedPersistence(
    database: GRDBMetadataStore, dispatchGate: (any HydrangeaPersistenceServingGate)?
) throws -> PurgeIsolatedPersistence {
    let root = try purgeTestDirectory("purge-persistence")
    let suiteName = "nucleic-purge-\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let verifyingDefaults = HydrangeaVerifyingUserDefaults(
        defaults: defaults, persistentDomainName: suiteName)
    let pairedDevicesURL = root.appendingPathComponent("paired-devices.json")
    let adapter = HydrangeaLegacyPersistenceAdapter(
        database: database, verifyingDefaults: verifyingDefaults,
        pairedDevicesURL: pairedDevicesURL)
    let paths = HydrangeaPersistencePaths(
        durabilityStoreRoot: root.appendingPathComponent("store", isDirectory: true))
    return PurgeIsolatedPersistence(
        runtime: HydrangeaPersistenceRuntime(
            verifyingDefaults: verifyingDefaults,
            legacyPortFactory: { _ in adapter },
            legacySecretStore: PurgeSecretStore(
                values: [HostIdentityStore.account: DeviceIdentity().exportRaw()]),
            nodeSecretStore: PurgeSecretStore(),
            persistencePaths: paths,
            legacyPairedDevicesURL: pairedDevicesURL,
            importMarkers: HydrangeaImportMarkerStore(url: paths.importMarkers),
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: { true }),
            // The store's own gate, not a stub: `hydrangeaProjectKeysDidLand` asks for a dispatch
            // drain, and that has to see the same queue the production wiring opens.
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: { await dispatchGate?.enablePersistenceServing() },
                disable: { await dispatchGate?.disablePersistenceServing() },
                isEnabled: { await dispatchGate?.isPersistenceServingEnabled() ?? true })),
        defaults: defaults, suiteName: suiteName, root: root)
}

/// Stops the AppStores the purge fixtures build, so their credential-sync retry ends with the
/// test. A store left running keeps rescheduling `recovered project-key custody purge failed …
/// errno: 2` against a custody directory the fixture has already deleted, for the whole run
/// (two such stores logged it 104 times in the 2026-10-21 full run). `cleanup()` is synchronous
/// and called from sixty `defer`s, so the stop is queued on the main actor instead of awaited:
/// it runs right after cleanup returns, long before the retry's first (>= 2 s) back-off elapses.
@MainActor
private enum PurgeStoreReaper {
    private static var restartedByOwner: [ObjectIdentifier: [AppStore]] = [:]

    /// A store built over the same database as `owner` (a simulated restart); it is stopped
    /// together with `owner`.
    static func track(_ restarted: AppStore, owner: AppStore) {
        restartedByOwner[ObjectIdentifier(owner), default: []].append(restarted)
    }

    static func stop(_ store: AppStore) {
        let all = [store] + (restartedByOwner.removeValue(forKey: ObjectIdentifier(store)) ?? [])
        Task { @MainActor in
            for store in all { await store.stopForTesting() }
        }
    }
}

/// The purge suite needs to inject a relocated Hydrangea root while retaining the lifecycle
/// helpers of `AppStoreHydrangeaFixture`. Keeping its small AppStore fixture local avoids changing
/// the shared node-lifecycle fixture used concurrently by other suites.
@MainActor
private struct ProjectKeyPurgeAppFixture {
    let repo: GitTestRepo
    let database: GRDBMetadataStore
    let store: AppStore

    init(storageLocations: ResolvedStorageLocations? = nil) async throws {
        let repo = try await GitTestRepo()
        let database = try GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: {
            Date(timeIntervalSince1970: 1_700_000_000)
        })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        self.repo = repo
        self.database = database
        self.store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            storageLocations: storageLocations,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { events, _ in
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    func seedRemoteArtifacts(deviceID: String) async throws -> SessionID {
        let sessionID = SessionID(rawValue: "leave-mesh-\(deviceID)")
        _ = try await store.mirrorStore.writeFull(
            sessionID,
            sourceDeviceID: deviceID,
            header: SessionHeader(
                sessionID: sessionID, backend: .claudeCode, worktree: repo.container,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            events: [])
        _ = try await database.ingestCasts([WireCast(
            originHostID: deviceID, channel: "leave-mesh-test", castSeq: 1,
            mode: .stream, typeID: "test.leave-mesh", payload: Data([1]),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000),
        )])
        return sessionID
    }

    func hasMirror(sessionID: SessionID) async -> Bool {
        await store.mirrorStore.has(sessionID)
    }

    func hasCasts(deviceID: String) async throws -> Bool {
        let casts = try await database.castsAfter(
            origin: deviceID, channel: "leave-mesh-test", afterSeq: 0)
        return !casts.isEmpty
    }

    func cleanup() {
        PurgeStoreReaper.stop(store)
        repo.cleanup()
    }
}

/// A relocated-root topology that behaves like an external mount for the probe: launch preflight
/// sees the configured parent, then the test renames that parent away before any runtime exists.
/// The containing temporary directory intentionally remains present on the same filesystem, so a
/// bare nearest-ancestor `st_dev` comparison would be vacuous; the configured parent must exist.
private final class ExternalProjectKeyRootFixture {
    let container: URL
    let support: URL
    let backingParent: URL
    let disconnectedParent: URL
    let root: URL
    let locations: ResolvedStorageLocations
    var disconnectedRoot: URL {
        disconnectedParent.appendingPathComponent("Nucleic Copies", isDirectory: true)
    }

    init(injectedIdentity: StorageVolumeIdentity? = nil) throws {
        let manager = FileManager.default
        container = try purgeTestDirectory("external-project-key-root")
        support = container.appendingPathComponent("support", isDirectory: true)
        backingParent = container.appendingPathComponent("mounted-volume", isDirectory: true)
        disconnectedParent = container.appendingPathComponent(
            "disconnected-volume", isDirectory: true)
        root = backingParent.appendingPathComponent("Nucleic Copies", isDirectory: true)
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        try manager.createDirectory(at: backingParent, withIntermediateDirectories: true)

        let locationStore = StorageLocationStore(
            fileURL: support.appendingPathComponent(StorageLocationStore.fileName))
        var document = StorageLocationsDocument()
        document[.hydrangeaStore] = root
        try locationStore.save(document)
        let outcome: StorageLocationPreflight.Outcome
        if let injectedIdentity {
            let resolvedURL = try #require(
                StorageVolumeIdentity.resolvingNearestExistingAncestor(
                    of: root, fileManager: manager)?.resolvedURL)
            outcome = StorageLocationPreflight.run(
                store: locationStore, dataRoot: support,
                volumeIdentityResolver: { _, _ in
                    StorageVolumeIdentity.Resolution(
                        resolvedURL: resolvedURL, identity: injectedIdentity)
                })
        } else {
            outcome = StorageLocationPreflight.run(store: locationStore, dataRoot: support)
        }
        guard !outcome.isBlocking else {
            throw NSError(
                domain: "ExternalProjectKeyRootFixture", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "external-style root failed preflight"])
        }
        locations = outcome.locations
    }

    func disconnect() throws {
        try FileManager.default.moveItem(at: backingParent, to: disconnectedParent)
    }

    func reconnect() throws {
        try FileManager.default.moveItem(at: disconnectedParent, to: backingParent)
    }

    func cleanup() { try? FileManager.default.removeItem(at: container) }
}

/// A parent below the trusted data-root boundary can redirect the nominal default
/// `hydrangea/store` path to removable storage. There is no settings-document entry in this
/// topology; launch preflight must preserve the default suffix lexically so it sees the redirect.
private final class DefaultParentSymlinkProjectKeyRootFixture {
    let container: URL
    let support: URL
    let target: URL
    let disconnectedTarget: URL
    let root: URL
    let locations: ResolvedStorageLocations

    private let targetParent: URL
    private let disconnectedParent: URL

    init() throws {
        let manager = FileManager.default
        container = try purgeTestDirectory("default-symlink-project-key-root")
        let supportURL = container.appendingPathComponent("support", isDirectory: true)
        support = supportURL
        targetParent = container.appendingPathComponent("external-target", isDirectory: true)
        disconnectedParent = container.appendingPathComponent(
            "disconnected-target", isDirectory: true)
        target = targetParent.appendingPathComponent("store", isDirectory: true)
        disconnectedTarget = disconnectedParent.appendingPathComponent("store", isDirectory: true)
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        let linkedParent = support.appendingPathComponent("hydrangea", isDirectory: true)
        root = linkedParent.appendingPathComponent("store", isDirectory: true)
        try manager.createSymbolicLink(at: linkedParent, withDestinationURL: targetParent)
        let identity = StorageVolumeIdentity(
            deviceNumber: 81, volumeUUID: "default-symlink-a",
            physicalDeviceID: "test-default-symlink-device")
        let resolution = StorageVolumeIdentity.Resolution(
            resolvedURL: target.resolvingSymlinksInPath().standardizedFileURL,
            identity: identity)
        guard let lexicalDefault = StorageVolumeIdentity.lexicalDefaultRoot(
            dataRoot: support, computedDefault: root),
              !StorageVolumeIdentity.canonicalPathsEqual(
            resolution.canonicalResolvedPath, lexicalDefault.path,
            volumeContaining: resolution.resolvedURL)
        else {
            throw NSError(
                domain: "DefaultParentSymlinkProjectKeyRootFixture", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "parent symlink matched lexical default"])
        }
        let authorityID = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: target)
        let roots = Dictionary(uniqueKeysWithValues: StorageDomain.allCases.map {
            ($0, $0.defaultRoot(dataRoot: supportURL))
        })
        var resolvedRoots = roots
        resolvedRoots[.hydrangeaStore] = resolution.resolvedURL
        locations = ResolvedStorageLocations(
            dataRoot: support, roots: resolvedRoots, overridden: [],
            hydrangeaStoreIsEffectivelyOverridden: true,
            hydrangeaVolumeResolution: resolution,
            hydrangeaStoreAuthorityCanonicalRoot: resolution.canonicalResolvedPath,
            hydrangeaStoreAuthorityID: authorityID)
    }

    func disconnectAndExposeReplacement() throws {
        try FileManager.default.moveItem(at: targetParent, to: disconnectedParent)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        _ = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: target)
    }

    func restoreOriginal() throws {
        try FileManager.default.removeItem(at: targetParent)
        try FileManager.default.moveItem(at: disconnectedParent, to: targetParent)
    }

    func cleanup() { try? FileManager.default.removeItem(at: container) }
}

/// A `.cloud` runner with a real vault, a real node, and the production recover-only durability
/// seam — the `#else` shape of `HydrangeaDurabilityEscrowSeam.makeLive`, so custody can mint
/// nothing and the only key source is the aggregate a Mac sealed here.
@MainActor
private struct ProjectKeyRunnerFixture {
    let app: ProjectKeyPurgeAppFixture
    let node: HydrangeaNode
    let box: HydrangeaDurabilityRuntimeBox
    let vault: RunnerCredentialVault
    let sealingKeyBytes: Data
    let home: URL
    let root: URL
    let persistence: PurgeIsolatedPersistence
    let resetIdentityLoader: PurgeResetIdentityLoader
    let durablePairingStore: InMemoryPairedDeviceStore
    /// Kept so a fixture built with `installRuntime: false` can install the durability runtime
    /// later — the "restart" oracle §18's no-runtime purges are judged against.
    let seam: HydrangeaDurabilityEscrowSeam

    var store: AppStore { app.store }

    /// `prepare: false` deliberately leaves the node's persistence unverified. That is what makes
    /// `resetIdentityAndPairings()` throw `notPrepared`, so the reset test can pin the *ordering*
    /// (purge strictly before the identity change) without a unit test minting a fresh identity
    /// and starting a live node.
    ///
    /// `installRuntime: false` leaves the durability runtime uninstalled, so
    /// `localHydrangeaKeyCustody()` is nil while the disk may still hold key material — the state
    /// §18's runtime-independent probe exists for.
    static func make(
        prepare: Bool = true, startLatched: Bool = false, producerCustody: Bool = false,
        startListener: Bool = false, installRuntime: Bool = true,
        storageLocations: ResolvedStorageLocations? = nil
    ) async throws -> ProjectKeyRunnerFixture {
        let app = try await ProjectKeyPurgeAppFixture(storageLocations: storageLocations)
        let home = try purgeTestDirectory("purge-home")
        let root = try purgeTestDirectory("purge-runner-store")
        // A throwaway sealing keypair rather than `loadOrCreate`: minting through the loader would
        // write into this machine's real secret store.
        let sealingKeyBytes = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: sealingKeyBytes)
        app.store.runnerCredentialVault = producerCustody ? nil : vault
        app.store.syncHostName = producerCustody ? "Mac" : "Cloud runner"
        app.store.syncHostID = purgeRunnerDeviceID
        app.store.meshSelfKind = producerCustody ? .mac : .cloud
        app.store.hydrangeaOwnerDeviceIDProvider.install(purgeRunnerDeviceID)
        let pairedDevice = PairedDevice(
            deviceID: purgeProducerDeviceID, label: "Producer", staticPublicKey: Data(),
            pairedAt: purgeTick, lastSeenAt: purgeTick, kind: .mac)
        app.store.pairedDevices = [pairedDevice]
        let durablePairingStore = InMemoryPairedDeviceStore(seed: [pairedDevice])

        // Swap only the persistence runtime; everything else the node is built from stays exactly
        // as `AppStore` composed it. `HydrangeaNode.init` builds its coordinator from this field,
        // so this is the whole seam. The suite trait clears the global override after each test.
        let persistence = try makePurgeIsolatedPersistence(
            database: app.database,
            dispatchGate: app.store.hydrangeaDispatchStore as? any HydrangeaPersistenceServingGate)
        let resetIdentityLoader = PurgeResetIdentityLoader()
        let runnerStore = app.store
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, dependencies in
            // This override is process-global while Swift Testing may run an unrelated suite in
            // parallel. Only this fixture may borrow its persistence runtime: applying it to a
            // foreign AppStore lets that store mutate this suite's verifying-defaults source and
            // can latch the foreign node's dispatch journal failed for the rest of its test.
            guard store === runnerStore else { return dependencies }
            var updated = dependencies
            updated.persistenceRuntime = persistence.runtime
            updated.identityLoader = HydrangeaNodeIdentityLoader(
                load: { resetIdentityLoader.load() },
                reset: { resetIdentityLoader.reset() })
            if storageLocations != nil {
                updated.pairedStoreFactory = HydrangeaPairedStoreFactory(
                    makeStore: { _ in durablePairingStore },
                    resetStore: { _, store in
                        for device in await store.all() { await store.remove(device.deviceID) }
                    })
                updated.pairedStoreURL = nil
            }
            return updated
        }
        let node = app.store.hydrangeaNodeForStart(
            additionalListeners: startListener ? [ManualListener()] : [])
        if prepare {
            #expect(
                await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        }
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install(purgeRunnerDeviceID)
        let seam: HydrangeaDurabilityEscrowSeam
        if producerCustody {
            seam = HydrangeaDurabilityEscrowSeam(
                prepareProjectKeyServiceMigration: nil,
                escrow: { _, _ in }, recover: nil,
                escrowGeneration: { _, _, _ in }, recoverGeneration: nil,
                startLatched: startLatched)
            #expect(seam.producesProjectKeys)
        } else {
            seam = HydrangeaDurabilityEscrowSeam.runner(
                recoverGeneration: vault.custodyRecoveryGeneration,
                startLatched: startLatched)
            #expect(!seam.producesProjectKeys)
        }
        let box = await node.durabilityRuntimeBox
        if installRuntime {
            try await box.installIfNeeded(
                factory: .live, root: root, escrow: seam, ownerDeviceID: owner)
        }
        app.store.hydrangeaDurabilityPort = node.durabilityPort
        app.store.syncRunning = true
        app.store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)
        if startLatched { app.store.closeProjectMaterializationGate() }
        return ProjectKeyRunnerFixture(
            app: app, node: node, box: box, vault: vault, sealingKeyBytes: sealingKeyBytes,
            home: home, root: root, persistence: persistence,
            resetIdentityLoader: resetIdentityLoader, durablePairingStore: durablePairingStore,
            seam: seam)
    }

    /// Install the durability runtime a `make(installRuntime: false)` fixture deliberately went
    /// without. `at` defaults to the fixture's own store root; §18's no-runtime purges pass the
    /// *configured* durability root, because that is the one a restarted process opens.
    func installDurabilityRuntime(at installRoot: URL? = nil) async throws {
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install(purgeRunnerDeviceID)
        try await box.installIfNeeded(
            factory: .live, root: installRoot ?? root, escrow: seam, ownerDeviceID: owner)
    }

    func custody() async -> HydrangeaKeyCustody? {
        await box.withRuntime { runtime in
            await runtime.hydrangeaService?.custody
        }.flatMap { $0 }
    }

    /// Deliver a bundle the way production does — through the credential delegate, on the
    /// authenticated producer — so the paired-exact-`.mac` authority guard is in the path.
    func land(_ bundle: HydrangeaProjectKeyBundle) async throws {
        await store.receiveCredentialProvision(
            SealedCredentialEnvelope(records: [
                try purgeSealedProjectKeys(bundle, to: vault.sealingPublicKey),
            ]),
            from: purgeProducerDeviceID)
    }

    /// Custody's on-disk name for a slot: generation 1 is unqualified, every other generation is
    /// `.g<N>.key` (`HydrangeaKeyCustody.keyURL`).
    func keyFile(_ project: UUID, generation: UInt64) -> URL {
        root.appendingPathComponent("keys", isDirectory: true)
            .appendingPathComponent(
                generation == 1
                    ? "\(project.uuidString).key"
                    : "\(project.uuidString).g\(generation).key")
    }

    /// Make the lifecycle marker path non-file-shaped after custody has pre-created and verified
    /// its independent control directory. The aggregate purge injection then reaches the exact
    /// `quarantineMarkerNotDurable` branch rather than failing during custody construction.
    func blockPurgePendingMarker() throws -> URL {
        let marker = root.appendingPathComponent("control/purge-pending")
        try FileManager.default.createDirectory(
            at: marker, withIntermediateDirectories: false)
        return marker
    }

    func restartedAppStore() -> AppStore {
        let restarted = AppStore(
            database: app.database,
            worktrees: GitWorktreeManager(now: { purgeTick }),
            transcriptsDir: root.appendingPathComponent(
                "restart-transcripts-\(UUID().uuidString)", isDirectory: true),
            storageLocations: store.storageLocations,
            now: { purgeTick }
        ) { _ in
            ScriptedBackend { events, _ in
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        restarted.runnerCredentialVault = RunnerCredentialVault(
            home: home, sealingKeyBytes: sealingKeyBytes)
        restarted.syncHostName = store.syncHostName
        restarted.syncHostID = store.syncHostID
        restarted.meshSelfKind = store.meshSelfKind
        restarted.pairedDevices = store.pairedDevices
        PurgeStoreReaper.track(restarted, owner: store)
        restarted.hydrangeaOwnerDeviceIDProvider.install(purgeRunnerDeviceID)
        restarted.hydrangeaNode = node
        restarted.hydrangeaDurabilityPort = node.durabilityPort
        restarted.syncRunning = true
        restarted.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)
        return restarted
    }

    func cleanup() {
        app.cleanup()
        persistence.cleanup()
        try? FileManager.default.removeItem(at: home)
        try? FileManager.default.removeItem(at: root)
    }
}

/// Slice-4 §4.3: what a runner owes the fleet when it is cut off from key material — on a revoke
/// whose unlink fails, and on the three lifecycle events that end this device's claim to every
/// key it ever received.
@MainActor
@Suite(
    "Hydrangea project-key purges", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaProjectKeyPurgeTests {
    /// Land generations 1 and 2 and read both through custody, so each has a persisted key file
    /// for a purge to succeed or fail on. Returns the project.
    ///
    /// `throughStore: false` hands the sealed record to the vault directly. The store's landing
    /// path reads the tombstone ledger *before* it lands anything and returns when it cannot —
    /// admitting a credential it is unable to check against a revocation is the one thing that
    /// path must never do — so on a `prepare: false` fixture, whose unverified persistence is
    /// precisely what makes a later ledger write fail, nothing would reach disk at all. Tests that
    /// need such a fixture pre-loaded with material seed it here instead, exactly as the sibling
    /// `prepare: false` cases do; the store-mediated landing has its own coverage.
    private func landTwoGenerations(
        _ runner: ProjectKeyRunnerFixture, custody: HydrangeaKeyCustody,
        throughStore: Bool = true
    ) async throws -> UUID {
        let project = UUID()
        let bundle = purgeProjectKeysBundle(
            revision: 1, revisedAt: purgeTick, project: project,
            generations: [1: 0xA1, 2: 0xB2], active: 2)
        if throughStore {
            try await runner.land(bundle)
        } else {
            _ = try runner.vault.landProjectKeyBundle(
                try purgeSealedProjectKeys(bundle, to: runner.vault.sealingPublicKey),
                from: purgeProducerDeviceID)
        }
        #expect(runner.vault.projectKeyGenerations()
            == [purgeSlot(project, 1), purgeSlot(project, 2)])
        // Reading is what persists: custody recovers through the seam and writes the
        // generation-qualified file, which is the copy a purge has to destroy.
        #expect(custody.key(for: project, generation: 1) != nil)
        #expect(custody.key(for: project, generation: 2) != nil)
        #expect(FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 1).path))
        #expect(FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 2).path))
        return project
    }

    private func setProjectKeyTombstoneRetryInsertBlocked(
        _ blocked: Bool, database: GRDBMetadataStore
    ) async throws {
        try await database.writer.write { db in
            if blocked {
                try db.execute(sql: """
                    CREATE TRIGGER refuse_project_key_tombstone_retry_insert
                    BEFORE INSERT ON hydrangea_project_key_tombstone_retry
                    BEGIN SELECT RAISE(ABORT, 'retry intent blocked'); END;
                    """)
            } else {
                try db.execute(
                    sql: "DROP TRIGGER IF EXISTS refuse_project_key_tombstone_retry_insert")
            }
        }
    }

    private func setProjectKeyTombstoneRetryDeleteBlocked(
        _ blocked: Bool, database: GRDBMetadataStore
    ) async throws {
        try await database.writer.write { db in
            if blocked {
                try db.execute(sql: """
                    CREATE TRIGGER refuse_project_key_tombstone_retry_delete
                    BEFORE DELETE ON hydrangea_project_key_tombstone_retry
                    BEGIN SELECT RAISE(IGNORE); END;
                    """)
            } else {
                try db.execute(
                    sql: "DROP TRIGGER IF EXISTS refuse_project_key_tombstone_retry_delete")
            }
        }
    }

    /// The B5 half: a revoked slot whose key file survives is still suppressed (so the read is cut
    /// off anyway), still dropped from presence, and — the part a swallowed error would hide — the
    /// transition is *not* reported as complete, so no drain hands this runner fresh work.
    @Test(
        "A revoked slot whose file cannot be unlinked is suppressed and withholds the drain",
        .enabled(if: supportsImmutableFiles))
    func aFailedRevokePurgeSuppressesAndWithholdsTheTransition() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)

        let revoked = runner.keyFile(project, generation: 1)
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: revoked.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: revoked.path) }

        // The merge is production's: `landProjectKeyBundle` is called directly only so the
        // *outcome* is in hand — the delegate discards it, and the completion flag is the whole
        // observable here. Everything the delegate would compute (removed set, availability,
        // aggregate stamp) comes from the real store.
        let outcome = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                    generations: [2: 0xB2], active: 2, revokedThrough: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(outcome.changed)
        #expect(outcome.removed == [purgeSlot(project, 1)])

        let completed = await runner.store.hydrangeaProjectKeysDidLand(outcome)
        #expect(completed == false)
        // The injection really bit — otherwise this is a second success control.
        #expect(manager.fileExists(atPath: revoked.path))
        // …and the fail-closed half held regardless: durably suppressed, so the read is cut off
        // even though the bytes are still on this disk. `localRunnerPresence` probes custody, so a
        // slot that answers nil here is also the slot that cannot reach the card.
        #expect(custody.suppressedSlots().contains(purgeSlot(project, 1)))
        #expect(custody.key(for: project, generation: 1) == nil)
        // Scoped to the revoked slot: the generation the producer left in place still reads.
        #expect(custody.key(for: project, generation: 2) != nil)
        #expect(manager.fileExists(atPath: runner.keyFile(project, generation: 2).path))
    }

    /// The control for the test above, on the same fixture with nothing injected: the transition
    /// completes and the file is gone. Suppression is asserted in *both* directions on purpose —
    /// it is recorded before the first unlink is attempted, so it is not the thing that
    /// distinguishes a failure; the completion flag and the surviving file are.
    @Test("An ordinary revoke purge completes, deletes the file, and still suppresses the slot")
    func aSucceedingRevokePurgeCompletesAndDeletesTheFile() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)

        let outcome = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                    generations: [2: 0xB2], active: 2, revokedThrough: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(outcome.removed == [purgeSlot(project, 1)])

        let completed = await runner.store.hydrangeaProjectKeysDidLand(outcome)
        #expect(completed == true)
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 1).path))
        #expect(custody.suppressedSlots().contains(purgeSlot(project, 1)))
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.key(for: project, generation: 2) != nil)
    }

    @Test("A suppression-write failure alone quarantines, survives restart, and retries")
    func suppressionWriteFailureAloneWithholdsLandingUntilRetry() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let suppression = runner.root.appendingPathComponent("keys/suppressed.json")
        try FileManager.default.createDirectory(
            at: suppression, withIntermediateDirectories: false)

        let outcome = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                    generations: [2: 0xB2], active: 2, revokedThrough: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(await runner.store.hydrangeaProjectKeysDidLand(outcome) == false)
        // K6 revalidates the complete custody authority before unlink as well as before reads.
        // The obstructed suppression path therefore refuses the unlink instead of deleting under
        // an unreadable authority; the marker and process quarantine still make the survivor
        // unreadable until explicit retry can persist suppression and remove it.
        #expect(FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        #expect(custody.quarantineState == .suppressionUnverified)
        #expect(!runner.store.canMaterializeProjectsHere)

        // A fresh custody over the same root sees the marker before any read and refuses the
        // surviving file.
        let restarted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restarted.quarantineState == .suppressionUnverified)
        #expect(restarted.key(for: project, generation: 1) == nil)
        #expect(try runner.vault.tombstonedProjectKeyGenerations() == [purgeSlot(project, 1)])

        try FileManager.default.removeItem(at: suppression)
        await runner.store.retryProjectKeyQuarantineAtStartup()
        #expect(custody.quarantineState == .none)
        #expect(custody.suppressedSlots().contains(purgeSlot(project, 1)))
        #expect(!FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        #expect(runner.store.canMaterializeProjectsHere)
    }

    @Test("A corrupt clean-marker runner aggregate keeps direct custody and admission latched")
    func corruptRunnerAggregateKeepsStartupLatched() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(startLatched: true)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        try SecretFile.createDirectory(at: aggregate.deletingLastPathComponent())
        try SecretFile.write(Data("{".utf8), to: aggregate)
        try SecretFile.write(
            Data(repeating: 0xA1, count: 32),
            to: runner.keyFile(project, generation: 1))

        #expect(custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) == nil)
        await runner.store.retryProjectKeyQuarantineAtStartup()

        #expect(custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(!runner.store.canMaterializeProjectsHere)
        let presence = try #require(await runner.store.localRunnerPresence())
        #expect(!presence.canMaterializeProjects)
        #expect(presence.decryptableProjectKeyGenerations.isEmpty)
        #expect(runner.store.lastError?.contains(
            "Project-key quarantine reconstruction failed") == true)
    }

    @Test("Successful runner reconstruction releases custody and advertises exact pairs")
    func successfulRunnerStartupReleasesLatchAndAdvertisesPairs() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(startLatched: true)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 1, revisedAt: purgeTick, project: project,
                    generations: [1: 0xA1], active: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)

        #expect(custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) == nil)
        await runner.store.retryProjectKeyQuarantineAtStartup()

        #expect(!custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) != nil)
        #expect(runner.store.canMaterializeProjectsHere)
        let presence = try #require(await runner.store.localRunnerPresence())
        #expect(presence.canMaterializeProjects)
        #expect(presence.decryptableProjectKeyGenerations == [purgeSlot(project, 1)])
    }

    @Test("A corrupt clean-marker Mac inventory keeps direct custody and admission latched")
    func corruptMacInventoryKeepsStartupLatchedUntilAValidRetry() async throws {
        let app = try await AppStoreHydrangeaFixture()
        defer { app.cleanup() }
        let root = try purgeTestDirectory("purge-mac-startup")
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = try makePurgeIsolatedPersistence(
            database: app.database,
            dispatchGate: app.store.hydrangeaDispatchStore as? any HydrangeaPersistenceServingGate)
        defer { persistence.cleanup() }
        let targetStore = app.store
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, dependencies in
            guard store === targetStore else { return dependencies }
            var updated = dependencies
            updated.persistenceRuntime = persistence.runtime
            return updated
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let node = app.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install("producer-mac")
        let seam = HydrangeaDurabilityEscrowSeam(
            prepareProjectKeyServiceMigration: nil,
            escrow: { _, _ in }, recover: nil,
            escrowGeneration: { _, _, _ in }, recoverGeneration: nil,
            startLatched: true)
        let box = await node.durabilityRuntimeBox
        try await box.installIfNeeded(
            factory: .live, root: root, escrow: seam, ownerDeviceID: owner)
        app.store.hydrangeaDurabilityPort = node.durabilityPort
        app.store.syncRunning = true
        app.store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)
        app.store.closeProjectMaterializationGate()
        let custody = try #require(await box.withRuntime { runtime in
            await runtime.hydrangeaService?.custody
        }.flatMap { $0 })
        let project = UUID()
        try SecretFile.write(
            Data(repeating: 0xA1, count: 32),
            to: root.appendingPathComponent("keys/\(project.uuidString).key"))
        let inventory = root.appendingPathComponent("project-key-bundle-inventory.json")
        try SecretFile.write(Data("{".utf8), to: inventory)

        await app.store.retryProjectKeyQuarantineAtStartup()
        #expect(custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(!app.store.canMaterializeProjectsHere)

        try FileManager.default.removeItem(at: inventory)
        await app.store.retryProjectKeyQuarantineAtStartup()
        #expect(!custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) != nil)
        #expect(app.store.canMaterializeProjectsHere)
    }

    @Test("Startup reconstructs a clean-marker aggregate tombstone before opening admission")
    func startupAlwaysReconstructsAggregateTombstones() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let staleFile = runner.keyFile(project, generation: 1)
        #expect(FileManager.default.fileExists(atPath: staleFile.path))

        // Crash window: the recipient aggregate has committed the per-generation tombstone, but
        // `hydrangeaProjectKeysDidLand` never ran. Therefore no unresolved marker exists and the
        // old generation-qualified custody file is still present.
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                    generations: [2: 0xB2], active: 2, revokedThrough: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(custody.quarantineState == .none)
        #expect(try custody.unresolvedSuppressionSlots().isEmpty)

        // Force the first boot reconstruction's suppression persistence to fail. The clean-marker
        // fast path must not reopen admission: the reconstructed slot is refused in memory while
        // the stale file remains for the verified retry.
        let suppression = runner.root.appendingPathComponent("keys/suppressed.json")
        try FileManager.default.createDirectory(
            at: suppression, withIntermediateDirectories: false)
        await runner.store.retryProjectKeyQuarantineAtStartup()
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(FileManager.default.fileExists(atPath: staleFile.path))

        try FileManager.default.removeItem(at: suppression)
        await runner.store.retryProjectKeyQuarantineAtStartup()
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(!FileManager.default.fileExists(atPath: staleFile.path))
        #expect(runner.store.canMaterializeProjectsHere)
    }

    @Test("A conflicting revision fails preflight without suppressing an accepted generation")
    func conflictingLandingSuppressesNothing() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)

        // Revision 2 asks to revoke generation 1 but conflicts with already-seen generation-2
        // bytes. Complete-candidate validation precedes the write-ahead callback, so the invalid
        // bundle cannot suppress an otherwise accepted generation before it is refused.
        var suppressionCallbacks = 0
        #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: project, generation: 2)) {
            try runner.vault.landProjectKeyBundle(
                try purgeSealedProjectKeys(
                    purgeProjectKeysBundle(
                        revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                        generations: [2: 0xCC], active: 2, revokedThrough: 1),
                    to: runner.vault.sealingPublicKey),
                from: purgeProducerDeviceID,
                beforeMerge: { slots in
                    suppressionCallbacks += 1
                    try custody.suppress(slots)
                })
        }
        #expect(suppressionCallbacks == 0)
        #expect(runner.vault.custodyRecoveryGeneration(project, 1) != nil)
        #expect(!custody.suppressedSlots().contains(purgeSlot(project, 1)))
        #expect(custody.key(for: project, generation: 1) != nil)
    }

    @Test("A valid tombstone is preflighted, suppressed, and only then merged")
    func validLandingSuppressesThePreflightPlanBeforeMerge() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        var planned: [HydrangeaDecryptableProjectKey] = []
        var aggregateWasStillReadableAtSuppression = false

        let outcome = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                    generations: [2: 0xB2], active: 2, revokedThrough: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID,
            beforeMerge: { slots in
                planned = slots
                aggregateWasStillReadableAtSuppression =
                    runner.vault.custodyRecoveryGeneration(project, 1) != nil
                try custody.suppress(slots)
            })

        #expect(planned == [purgeSlot(project, 1)])
        #expect(aggregateWasStillReadableAtSuppression)
        #expect(outcome.removed == planned)
        #expect(runner.vault.custodyRecoveryGeneration(project, 1) == nil)
        #expect(custody.key(for: project, generation: 1) == nil)
    }

    @Test("A tombstoning landing invalidates and drains a materialization lease before purge")
    func tombstoningLandingDrainsMaterializationLease() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let lease = try #require(runner.store.beginProjectMaterializationLease())

        let landing = Task { @MainActor in
            try await runner.land(purgeProjectKeysBundle(
                revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                generations: [2: 0xB2], active: 2, revokedThrough: 1))
        }
        #expect(await hydrangeaEventually(timeout: .seconds(5)) {
            do {
                try lease.token.checkpoint()
                return false
            } catch {
                return true
            }
        })
        let closedPresence = try #require(await runner.store.localRunnerPresence())
        #expect(!closedPresence.canMaterializeProjects)
        #expect(closedPresence.decryptableProjectKeyGenerations.isEmpty)
        #expect(FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))

        runner.store.finishProjectMaterializationLease(lease)
        try await landing.value
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(!FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        #expect(runner.store.canMaterializeProjectsHere)
    }

    @Test(
        "Suppression and unlink failures both remain unresolved until both retry",
        .enabled(if: supportsImmutableFiles))
    func suppressionAndUnlinkFailuresBothRetry() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let manager = FileManager.default
        let suppression = runner.root.appendingPathComponent("keys/suppressed.json")
        try manager.createDirectory(at: suppression, withIntermediateDirectories: false)
        let revoked = runner.keyFile(project, generation: 1)
        try manager.setAttributes([.immutable: true], ofItemAtPath: revoked.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: revoked.path) }

        let outcome = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60), project: project,
                    generations: [2: 0xB2], active: 2, revokedThrough: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(await runner.store.hydrangeaProjectKeysDidLand(outcome) == false)
        #expect(custody.quarantineState == .suppressionUnverified)
        #expect(manager.fileExists(atPath: revoked.path))
        #expect(custody.key(for: project, generation: 1) == nil)
        let restarted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restarted.quarantineState == .suppressionUnverified)
        #expect(restarted.key(for: project, generation: 1) == nil)

        try manager.setAttributes([.immutable: false], ofItemAtPath: revoked.path)
        try manager.removeItem(at: suppression)
        await runner.store.retryUnresolvedProjectKeySecurityWork()
        #expect(custody.quarantineState == .none)
        #expect(!manager.fileExists(atPath: revoked.path))
        #expect(runner.store.canMaterializeProjectsHere)
    }

    @Test("Startup reconstruction failure retains the slot marker and the clone-only gate")
    func startupReconstructionFailureDoesNotTreatTheAggregateAsEmpty() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let slotA = purgeSlot(project, 1)
        let slotB = purgeSlot(project, 2)

        // Review counterexample: A is already in the verified durable list. Suppressing B writes
        // its slot-bearing marker, then the injected post-marker failure prevents the durable-list
        // rewrite. Startup must run explicit retry first, moving B into the verified suppression
        // list before the corrupt aggregate fails reconstruction; the marker need not remain once
        // that write has been verified.
        try custody.suppress([slotA])
        custody.installTestingHooks(.init(
            suppressionMarkerDurable: { throw PurgeInjectedFailure() }))
        defer { custody.installTestingHooks(nil) }
        do {
            try custody.suppress([slotB])
            Issue.record("suppression unexpectedly succeeded")
        } catch is HydrangeaKeyCustodyError {
            // Expected: the public error carries the exact failed slot without key material.
        }
        #expect(try custody.unresolvedSuppressionSlots().contains(slotB))

        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        try Data("not-json".utf8).write(to: aggregate)
        await runner.store.retryProjectKeyQuarantineAtStartup()

        #expect(runner.store.lastError?.contains(
            "Project-key quarantine reconstruction failed") == true)
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.key(for: project, generation: 2) == nil)
        #expect(Set(custody.suppressedSlots()).isSuperset(of: [slotA, slotB]))
        #expect(!FileManager.default.fileExists(atPath:
            runner.root.appendingPathComponent("control/suppression-unverified").path))
    }

    @Test("An undecodable startup suppression marker keeps all capability gates closed")
    func startupMarkerDecodeFailureRemainsFailClosed() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        custody.installTestingHooks(.init(
            suppressionMarkerDurable: { throw PurgeInjectedFailure() }))
        defer { custody.installTestingHooks(nil) }
        do {
            try custody.suppress([purgeSlot(project, 1)])
            Issue.record("suppression unexpectedly succeeded")
        } catch is HydrangeaKeyCustodyError {}
        let marker = runner.root.appendingPathComponent("control/suppression-unverified")
        try Data("not-json".utf8).write(to: marker)

        await runner.store.retryProjectKeyQuarantineAtStartup()

        #expect(runner.store.lastError?.contains(
            "Project-key quarantine marker could not be decoded") == true)
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.key(for: project, generation: 2) == nil)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    /// B4, leave: every project key on this runner arrived from a Mac that is being forgotten, so
    /// it has to be destroyed while there is still something to destroy it against. The oracle is
    /// a *restart* — a fresh vault over the same HOME and a fresh custody over the same root, with
    /// no recover seam — because that is the process that would otherwise come back holding them.
    @Test("Leaving the mesh destroys the aggregate and every recovered key before a restart sees them")
    func leavingTheMeshPurgesEveryProjectKey() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)

        await runner.store.leaveMesh()

        let restartedVault = RunnerCredentialVault(
            home: runner.home, sealingKeyBytes: runner.sealingKeyBytes)
        #expect(restartedVault.projectKeyGenerations().isEmpty)
        #expect(restartedVault.custodyRecoveryGeneration(project, 1) == nil)
        #expect(restartedVault.custodyRecoveryGeneration(project, 2) == nil)
        #expect(restartedVault.projectKeyDescriptor(deviceID: purgeRunnerDeviceID) == nil)

        let restartedCustody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restartedCustody.key(for: project, generation: 1) == nil)
        #expect(restartedCustody.key(for: project, generation: 2) == nil)
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 1).path))
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 2).path))
        // Custody in the live process gave them up too, not just the disk.
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.key(for: project, generation: 2) == nil)
    }

    @Test(
        "Leave continues after a failed aggregate purge only with restart-safe quarantine",
        .enabled(if: supportsImmutableFiles))
    func leaveQuarantinesAFailedWholeStorePurge() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: aggregate.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path) }

        await runner.store.leaveMesh()
        #expect(runner.store.lastError?.contains(
            "Leaving the mesh could not verify project-key deletion") == true)
        #expect(custody.quarantineState == .purgePending)
        #expect(!runner.store.canMaterializeProjectsHere)
        // The lifecycle continued past the purge attempt and removed the paired Mac.
        #expect((await runner.node.pairedDevices()).isEmpty)

        try SecretFile.write(
            Data(repeating: 0xA1, count: 32),
            to: runner.keyFile(project, generation: 1))
        let restarted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restarted.quarantineState == .purgePending)
        #expect(restarted.key(for: project, generation: 1) == nil)

        try manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path)
        _ = try await runner.store.purgeAllProjectKeyMaterial()
        #expect(custody.quarantineState == .none)
        #expect(!manager.fileExists(atPath: aggregate.path))
        #expect(!manager.fileExists(atPath: runner.keyFile(project, generation: 1).path))
    }

    /// B4, reset: the same purge, and the ordering that makes it matter. This fixture's node is
    /// deliberately unprepared, so `resetIdentityAndPairings()` throws and
    /// `resetHydrangeaMeshConfig` returns early — which means a purge moved below that call would
    /// never run, and this test would find the keys still there.
    @Test("Resetting the Hydrangea config purges project keys before it can touch the identity")
    func resettingTheMeshConfigPurgesProjectKeysFirst() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(prepare: false)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        // The credential delegate needs the node's prepared tombstone table, which this fixture
        // deliberately does not have; the aggregate is written through the very call the delegate
        // makes, on the same authenticated producer.
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 1, revisedAt: purgeTick, project: project,
                    generations: [1: 0xA1, 2: 0xB2], active: 2),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(custody.key(for: project, generation: 1) != nil)
        #expect(custody.key(for: project, generation: 2) != nil)

        await runner.store.resetHydrangeaMeshConfig()

        // The reset itself failed closed, *after* the purge — the ordering pin.
        #expect(runner.store.lastError?.contains(
            "Hydrangea reset was rejected before changing identity or pairings") == true)
        let restartedVault = RunnerCredentialVault(
            home: runner.home, sealingKeyBytes: runner.sealingKeyBytes)
        #expect(restartedVault.projectKeyGenerations().isEmpty)
        let restartedCustody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restartedCustody.key(for: project, generation: 1) == nil)
        #expect(restartedCustody.key(for: project, generation: 2) == nil)
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 1).path))
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 2).path))
    }

    /// Put real project-key material under the *configured* durability root — the root a purge
    /// probes — with no runtime, no node and no live custody holding it. This is what a process
    /// killed before its durability runtime came up leaves on disk. The seeding custody is never
    /// constructed at all: the key file and the producer inventory are written directly, so the
    /// purge under test meets the disk rather than an in-process authority.
    @discardableResult
    private func seedRuntimeIndependentProjectKey(
        _ store: AppStore, project: UUID, root explicitRoot: URL? = nil
    ) throws -> URL {
        let root = explicitRoot ?? store.hydrangeaDurabilityStoreRoot
        let keys = root.appendingPathComponent("keys", isDirectory: true)
        try SecretFile.createDirectory(at: keys)
        let keyFile = keys.appendingPathComponent("\(project.uuidString).key")
        let bytes = Data(repeating: 0xC3, count: 32)
        try SecretFile.write(bytes, to: keyFile)
        try HydrangeaProjectKeyProducerInventory(root: root).recordAvailable(
            projectUUID: project, generation: 1,
            key: try HydrangeaCrypto.ProjectKey(bytes: bytes))
        return keyFile
    }

    /// B3/§18, leave: a missing durability runtime is a fact about this *process* and never about
    /// the filesystem. A leave that runs before the runtime is installed still has to census,
    /// suppress and destroy whatever a previous process left under the configured root, and only
    /// a verified purge may clear the durable v49 obligation. The vacuous branch used to fire
    /// here, reporting success over a key file that was still sitting on disk.
    @Test("Leaving with no durability runtime still destroys key material found on disk")
    func leavingWithoutARuntimePurgesMaterialFoundOnDisk() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, installRuntime: false)
        defer { runner.cleanup() }
        let absentCustody = await runner.custody()
        #expect(absentCustody == nil)
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(runner.store, project: project)
        #expect(FileManager.default.fileExists(atPath: keyFile.path))

        await runner.store.leaveMesh()

        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        let pending = try await runner.app.database.projectKeyMaterialCleanupPending()
        #expect(!pending)
        #expect(runner.store.pairedDevices.isEmpty)

        // The restart oracle: bring the runtime up over that same configured root and ask the
        // custody a resumed process would be served by.
        try await runner.installDurabilityRuntime(
            at: runner.store.hydrangeaDurabilityStoreRoot)
        let restarted = try #require(await runner.custody())
        #expect(restarted.key(for: project, generation: 1) == nil)
    }

    /// B3/§18, reset: the same proof on the other lifecycle transition, with this fixture's
    /// deliberately unprepared node pinning the ordering — the reset fails after the purge, so a
    /// purge that had not already destroyed the material would leave it behind for good.
    @Test("Resetting with no durability runtime still destroys key material found on disk")
    func resettingWithoutARuntimePurgesMaterialFoundOnDisk() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(
            prepare: false, producerCustody: true, installRuntime: false)
        defer { runner.cleanup() }
        let absentCustody = await runner.custody()
        #expect(absentCustody == nil)
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(runner.store, project: project)
        #expect(FileManager.default.fileExists(atPath: keyFile.path))

        await runner.store.resetHydrangeaMeshConfig()

        #expect(runner.store.lastError?.contains(
            "Hydrangea reset was rejected before changing identity or pairings") == true)
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        let pending = try await runner.app.database.projectKeyMaterialCleanupPending()
        #expect(!pending)

        try await runner.installDurabilityRuntime(
            at: runner.store.hydrangeaDurabilityStoreRoot)
        let restarted = try #require(await runner.custody())
        #expect(restarted.key(for: project, generation: 1) == nil)
    }

    @Test("The coalesced retry clears v49 after storage returns without a runtime")
    func cleanupRetryPurgesReturnedStorageWithoutARuntime() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, installRuntime: false)
        defer { runner.cleanup() }
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(runner.store, project: project)
        #expect(await runner.store.quarantineProjectKeysAfterPurgeFailure(
            NSError(domain: "test", code: 14), context: "test cleanup obligation"))
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(await runner.custody() == nil)

        await runner.store.retryUnresolvedProjectKeySecurityWork()

        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
        #expect(await runner.custody() == nil)
    }

    @Test("A runtime installed and released during the root probe is not relatched by purge")
    func purgeReacquiresCustodyAfterTheAwaitedRootProbe() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false)
        defer { runner.cleanup() }
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(runner.store, project: project)
        runner.store.projectKeyRootProbeDidFinishForTesting = {
            runner.store.projectKeyRootProbeDidFinishForTesting = nil
            try? await runner.installDurabilityRuntime(
                at: runner.store.hydrangeaDurabilityStoreRoot)
            if let custody = await runner.custody() {
                try? custody.releaseStartupLatch()
            }
        }
        defer { runner.store.projectKeyRootProbeDidFinishForTesting = nil }

        _ = try await runner.store.purgeAllProjectKeyMaterial()

        let liveCustody = try #require(await runner.custody())
        #expect(!liveCustody.startupLatched)
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    /// Round 12: a missing override cannot be purged, but a verified boot-volume obligation lets
    /// leave retire membership. Startup remains closed until the exact volume returns and a
    /// startup-latched custody performs the census, suppression and verified purge.
    @Test("Leave proceeds under a durable obligation when the overridden volume disappears")
    func leaveProceedsWhenPreflightedDurabilityVolumeDisappears() async throws {
        let external = try ExternalProjectKeyRootFixture()
        defer { external.cleanup() }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        let identityBefore = runner.resetIdentityLoader.currentHostID()
        try external.disconnect()
        let project = UUID()
        _ = try seedRuntimeIndependentProjectKey(
            runner.store, project: project, root: external.disconnectedRoot)
        let returnedKeyFile = external.root.appendingPathComponent(
            "keys/\(project.uuidString).key")

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "durability root could not be opened for verified purge") == true)
        #expect(runner.store.lastError?.contains("The transition continued") == true)
        #expect(runner.store.pairedDevices.isEmpty)
        #expect(runner.resetIdentityLoader.currentHostID() == identityBefore)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(FileManager.default.fileExists(
            atPath: external.disconnectedRoot.appendingPathComponent(
                "keys/\(project.uuidString).key").path))

        try external.reconnect()
        try await runner.installDurabilityRuntime(at: external.root)
        let restartedCustody = try #require(await runner.custody())
        #expect(restartedCustody.quarantineState == .startupLatched)
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())

        #expect(!FileManager.default.fileExists(atPath: returnedKeyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
        #expect(restartedCustody.quarantineState == .none)
    }

    /// Reset makes the same durable-obligation decision, then changes identity and clears pairing
    /// while admission stays closed. Returned material is destroyed before startup releases latch.
    @Test("Reset proceeds under a durable obligation when the overridden volume disappears")
    func resetProceedsWhenPreflightedDurabilityVolumeDisappears() async throws {
        let external = try ExternalProjectKeyRootFixture()
        defer { external.cleanup() }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        let identityBefore = runner.resetIdentityLoader.currentHostID()
        try external.disconnect()
        let project = UUID()
        _ = try seedRuntimeIndependentProjectKey(
            runner.store, project: project, root: external.disconnectedRoot)
        let returnedKeyFile = external.root.appendingPathComponent(
            "keys/\(project.uuidString).key")

        await runner.store.resetHydrangeaMeshConfig()

        #expect(runner.store.lastError?.contains(
            "store authority could not be verified") == true)
        #expect(await runner.durablePairingStore.all().isEmpty)
        #expect(runner.resetIdentityLoader.currentHostID() != identityBefore)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(!runner.store.canMaterializeProjectsHere)

        try external.reconnect()
        try await runner.installDurabilityRuntime(at: external.root)
        let restartedCustody = try #require(await runner.custody())
        #expect(restartedCustody.quarantineState == .startupLatched)
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())

        #expect(!FileManager.default.fileExists(atPath: returnedKeyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
        #expect(restartedCustody.quarantineState == .none)
    }

    @Test("Leave records an obligation for replacement media that reuses the device number")
    func leaveObligatesSameDeviceNumberWithDifferentVolumeUUID() async throws {
        let expected = StorageVolumeIdentity(
            deviceNumber: 73, volumeUUID: "volume-a",
            physicalDeviceID: "test-volume-device-a")
        let external = try ExternalProjectKeyRootFixture(injectedIdentity: expected)
        defer { external.cleanup() }
        let launchResolution = try #require(
            external.locations.hydrangeaVolumeResolution)
        AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = { _, _ in
            StorageVolumeIdentity.Resolution(
                resolvedURL: launchResolution.resolvedURL,
                identity: StorageVolumeIdentity(
                    deviceNumber: expected.deviceNumber, volumeUUID: "volume-b",
                    physicalDeviceID: expected.physicalDeviceID))
        }
        defer {
            AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = nil
        }
        let runner = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "backing volume or mount provenance changed since storage preflight") == true)
        #expect(runner.store.lastError?.contains("The transition continued") == true)
        #expect(runner.store.pairedDevices.isEmpty)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
    }

    @Test("Reset records an obligation for replacement media that reuses the device number")
    func resetObligatesSameDeviceNumberWithDifferentVolumeUUID() async throws {
        let expected = StorageVolumeIdentity(
            deviceNumber: 74, volumeUUID: "volume-a",
            physicalDeviceID: "test-volume-device-a")
        let external = try ExternalProjectKeyRootFixture(injectedIdentity: expected)
        defer { external.cleanup() }
        let launchResolution = try #require(
            external.locations.hydrangeaVolumeResolution)
        AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = { _, _ in
            StorageVolumeIdentity.Resolution(
                resolvedURL: launchResolution.resolvedURL,
                identity: StorageVolumeIdentity(
                    deviceNumber: expected.deviceNumber, volumeUUID: "volume-b",
                    physicalDeviceID: expected.physicalDeviceID))
        }
        defer {
            AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = nil
        }
        let runner = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        let identityBefore = runner.resetIdentityLoader.currentHostID()

        await runner.store.resetHydrangeaMeshConfig()

        #expect(runner.store.lastError?.contains(
            "backing volume or mount provenance changed since storage preflight") == true)
        #expect(await runner.durablePairingStore.all().isEmpty)
        #expect(runner.resetIdentityLoader.currentHostID() != identityBefore)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
    }

    @Test("A bit-identical filesystem clone cannot satisfy the physical-root proof")
    func bitIdenticalCloneKeepsCleanupPendingAndStartupLatched() async throws {
        let expected = StorageVolumeIdentity(
            deviceNumber: 75, volumeUUID: "volume-a",
            physicalDeviceID: "linux-by-id:wwn-original")
        let external = try ExternalProjectKeyRootFixture(injectedIdentity: expected)
        defer { external.cleanup() }
        let launchResolution = try #require(
            external.locations.hydrangeaVolumeResolution)
        AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = { _, _ in
            StorageVolumeIdentity.Resolution(
                resolvedURL: launchResolution.resolvedURL,
                identity: StorageVolumeIdentity(
                    deviceNumber: expected.deviceNumber,
                    volumeUUID: expected.volumeUUID,
                    physicalDeviceID: "linux-by-id:wwn-block-clone"))
        }
        defer {
            AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = nil
        }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(
            runner.store, project: project, root: external.root)

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "backing volume or mount provenance changed since storage preflight") == true)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(FileManager.default.fileExists(atPath: keyFile.path))
        try await runner.installDurabilityRuntime(at: external.root)
        let custody = try #require(await runner.custody())
        #expect(!(await runner.store.retryProjectKeyQuarantineAtStartup()))
        #expect(custody.startupLatched)
        #expect(!runner.store.canMaterializeProjectsHere)
    }

    @Test("A disappeared symlink target keeps its obligation until the target returns")
    func symlinkedRootWhoseTargetDisappearsIsUnprobeable() async throws {
        let manager = FileManager.default
        let container = try purgeTestDirectory("symlinked-project-key-root")
        defer { try? manager.removeItem(at: container) }
        let support = container.appendingPathComponent("support", isDirectory: true)
        let target = container.appendingPathComponent("mounted-target", isDirectory: true)
        let disconnected = container.appendingPathComponent(
            "disconnected-target", isDirectory: true)
        let link = container.appendingPathComponent("configured-volume", isDirectory: true)
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: link, withDestinationURL: target)
        let root = link.appendingPathComponent("Nucleic Copies", isDirectory: true)
        let locationStore = StorageLocationStore(
            fileURL: support.appendingPathComponent(StorageLocationStore.fileName))
        var document = StorageLocationsDocument()
        document[.hydrangeaStore] = root
        try locationStore.save(document)
        let outcome = StorageLocationPreflight.run(store: locationStore, dataRoot: support)
        #expect(outcome.locations.hydrangeaVolumeResolution?.resolvedURL
            == target.resolvingSymlinksInPath().appendingPathComponent(
                "Nucleic Copies", isDirectory: true).standardizedFileURL)
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: outcome.locations)
        defer { runner.cleanup() }
        try manager.moveItem(at: target, to: disconnected)
        let project = UUID()
        let disconnectedRoot = disconnected.appendingPathComponent(
            "Nucleic Copies", isDirectory: true)
        _ = try seedRuntimeIndependentProjectKey(
            runner.store, project: project, root: disconnectedRoot)

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "durability root could not be opened for verified purge") == true)
        #expect(runner.store.pairedDevices.isEmpty)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(manager.fileExists(atPath: disconnectedRoot.appendingPathComponent(
            "keys/\(project.uuidString).key").path))

        try manager.moveItem(at: disconnected, to: target)
        try await runner.installDurabilityRuntime(at: root)
        let restartedCustody = try #require(await runner.custody())
        #expect(restartedCustody.quarantineState == .startupLatched)
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
        #expect(restartedCustody.key(for: project, generation: 1) == nil)
        #expect(restartedCustody.quarantineState == .none)
    }

    @Test("A default-parent symlink replacement retains leave and startup obligations")
    func defaultParentSymlinkReplacementRetainsLeaveAndStartupObligations() async throws {
        let fixture = try DefaultParentSymlinkProjectKeyRootFixture()
        defer { fixture.cleanup() }
        let launchResolution = try #require(fixture.locations.hydrangeaVolumeResolution)
        AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = { url, _ in
            StorageVolumeIdentity.Resolution(
                resolvedURL: url.resolvingSymlinksInPath(),
                identity: launchResolution.identity)
        }
        defer { AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = nil }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: fixture.locations)
        defer { runner.cleanup() }
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(
            runner.store, project: project, root: fixture.target)
        try fixture.disconnectAndExposeReplacement()

        await runner.store.leaveMesh()

        #expect(runner.store.pairedDevices.isEmpty)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(FileManager.default.fileExists(atPath:
            fixture.disconnectedTarget.appendingPathComponent(
                "keys/\(project.uuidString).key").path))
        try fixture.restoreOriginal()
        try await runner.installDurabilityRuntime(at: fixture.target)
        let restartedCustody = try #require(await runner.custody())
        #expect(restartedCustody.quarantineState == .startupLatched)
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
        #expect(restartedCustody.quarantineState == .none)
    }

    @Test("A default-parent symlink replacement retains the reset obligation until A returns")
    func defaultParentSymlinkReplacementRetainsResetObligation() async throws {
        let fixture = try DefaultParentSymlinkProjectKeyRootFixture()
        defer { fixture.cleanup() }
        let launchResolution = try #require(fixture.locations.hydrangeaVolumeResolution)
        AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = { url, _ in
            StorageVolumeIdentity.Resolution(
                resolvedURL: url.resolvingSymlinksInPath(),
                identity: launchResolution.identity)
        }
        defer { AppStore.ProjectKeyMaterialRootProbe.volumeIdentityResolverForTesting = nil }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: fixture.locations)
        defer { runner.cleanup() }
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        let identityBefore = runner.resetIdentityLoader.currentHostID()
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(
            runner.store, project: project, root: fixture.target)
        try fixture.disconnectAndExposeReplacement()

        await runner.store.resetHydrangeaMeshConfig()

        #expect(runner.resetIdentityLoader.currentHostID() != identityBefore)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(FileManager.default.fileExists(atPath:
            fixture.disconnectedTarget.appendingPathComponent(
                "keys/\(project.uuidString).key").path))
        try fixture.restoreOriginal()
        await runner.store.retryUnresolvedProjectKeySecurityWork()
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    @Test("A same-volume root replacement cannot clear leave's mirrored authority")
    func sameVolumeRootReplacementRetainsLeaveObligation() async throws {
        let external = try ExternalProjectKeyRootFixture()
        defer { external.cleanup() }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        let initialBinding = try #require(
            try await runner.app.database.projectKeyStoreAuthorityBindings().first)
        #expect(initialBinding.authorityID == external.locations.hydrangeaStoreAuthorityID)
        #expect(initialBinding.state == .active)
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(runner.store, project: project)
        let aside = external.backingParent.appendingPathComponent(
            "Nucleic Copies original", isDirectory: true)
        try FileManager.default.moveItem(at: external.root, to: aside)
        try FileManager.default.createDirectory(at: external.root, withIntermediateDirectories: false)
        _ = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: external.root)

        await runner.store.leaveMesh()

        #expect(runner.store.pairedDevices.isEmpty)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(FileManager.default.fileExists(atPath:
            aside.appendingPathComponent("keys/\(project.uuidString).key").path))
        try FileManager.default.removeItem(at: external.root)
        try FileManager.default.moveItem(at: aside, to: external.root)
        await runner.store.retryUnresolvedProjectKeySecurityWork()
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    @Test("A same-volume root replacement cannot clear reset's mirrored authority")
    func sameVolumeRootReplacementRetainsResetObligation() async throws {
        let external = try ExternalProjectKeyRootFixture()
        defer { external.cleanup() }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        let identityBefore = runner.resetIdentityLoader.currentHostID()
        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(runner.store, project: project)
        let aside = external.backingParent.appendingPathComponent(
            "Nucleic Copies original", isDirectory: true)
        try FileManager.default.moveItem(at: external.root, to: aside)
        try FileManager.default.createDirectory(at: external.root, withIntermediateDirectories: false)
        _ = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: external.root)

        await runner.store.resetHydrangeaMeshConfig()

        #expect(runner.resetIdentityLoader.currentHostID() != identityBefore)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(FileManager.default.fileExists(atPath:
            aside.appendingPathComponent("keys/\(project.uuidString).key").path))
        try FileManager.default.removeItem(at: external.root)
        try FileManager.default.moveItem(at: aside, to: external.root)
        await runner.store.retryUnresolvedProjectKeySecurityWork()
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    @Test("A retired source reselected after relocation stays latched until purge reactivates it")
    func retiredRelocationSourceIsPurgedBeforeStartupReactivation() async throws {
        let external = try ExternalProjectKeyRootFixture()
        defer { external.cleanup() }
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        let sourceID = try #require(external.locations.hydrangeaStoreAuthorityID)
        let sourceRoot = try #require(
            external.locations.hydrangeaStoreAuthorityCanonicalRoot)
        _ = try await runner.app.database.initializeProjectKeyStoreAuthority(
            canonicalRoot: sourceRoot, authorityID: sourceID)

        // Model a completed A → B relocation whose best-effort deletion of A failed. B has a
        // fresh authority and is active in the mirror; recovery UI has now selected surviving A.
        let destination = external.container.appendingPathComponent(
            "relocated-active", isDirectory: true)
        try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: true)
        let destinationID = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(
            at: destination)
        _ = try await runner.app.database.relocateProjectKeyStoreAuthority(
            sourceCanonicalRoot: sourceRoot, sourceAuthorityID: sourceID,
            destinationCanonicalRoot: StorageVolumeIdentity.canonicalComparisonPath(
                for: destination),
            destinationAuthorityID: destinationID)

        let project = UUID()
        let keyFile = try seedRuntimeIndependentProjectKey(
            runner.store, project: project, root: external.root)
        try await runner.installDurabilityRuntime(at: external.root)
        let custody = try #require(await runner.custody())
        #expect(custody.startupLatched)
        let barrier = ProjectKeyLifecycleTestBarrier()
        runner.store.projectKeyPurgeDidPurgePhysicallyForTesting = {
            await barrier.pause()
        }
        defer { runner.store.projectKeyPurgeDidPurgePhysicallyForTesting = nil }

        let retry = Task { @MainActor in
            await runner.store.retryProjectKeyQuarantineAtStartup()
        }
        await barrier.waitUntilReached()

        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(custody.startupLatched)
        let beforeActivation = try await runner.app.database.projectKeyStoreAuthorityBindings()
        #expect(beforeActivation.first { $0.canonicalRoot == sourceRoot }?.state == .retired)
        await barrier.release()
        #expect(await retry.value)

        let reactivated = try #require(
            try await runner.app.database.projectKeyStoreAuthorityBindings().first {
                $0.canonicalRoot == sourceRoot
            })
        #expect(reactivated.state == .active)
        #expect(reactivated.epoch == 1)
        #expect(!custody.startupLatched)
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    /// Default roots do not depend on filesystem UUID discovery. Even an empty first-run root gets
    /// a real disk-backed custody/inventory census and verified `purgeAllKeys()` before v49 clears.
    @Test("A fresh default durability root receives a verified purge without volume proof")
    func freshDefaultDurabilityRootReceivesVerifiedPurge() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, installRuntime: false)
        defer { runner.cleanup() }
        let root = runner.store.hydrangeaDurabilityStoreRoot
        let manager = FileManager.default
        for candidate in [
            root.appendingPathComponent("keys", isDirectory: true),
            root.appendingPathComponent("control", isDirectory: true),
            root.appendingPathComponent("project-key-bundle-inventory.json"),
            root.appendingPathComponent(
                "project-key-bundle-inventory-revocation-pending.json"),
        ] {
            #expect(!manager.fileExists(atPath: candidate.path))
        }

        await runner.store.leaveMesh()

        #expect(runner.store.pairedDevices.isEmpty)
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    @Test(
        "An unwritable default root is unprobeable",
        .enabled(
            if: projectKeyPermissionChecksAreEffective,
            "The root user bypasses POSIX directory write permission checks"))
    func unwritableDefaultRootIsUnprobeable() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, installRuntime: false)
        defer { runner.cleanup() }
        let root = runner.store.hydrangeaDurabilityStoreRoot
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: root.path)
        }

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "default durability root is not a writable directory") == true)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(runner.store.pairedDevices.isEmpty)
    }

    /// An unprobeable root no longer traps membership forever. The independently verified v49 row
    /// lets leave proceed, while startup admission and custody remain latched until the path is
    /// repaired and the retry performs a verified purge.
    @Test("An unprobeable durability root proceeds under obligation and retries after repair")
    func unprobeableDurabilityRootProceedsWithDurableObligation() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(
            startLatched: true, producerCustody: true, installRuntime: false)
        defer { runner.cleanup() }
        let manager = FileManager.default
        let root = runner.store.hydrangeaDurabilityStoreRoot
        try manager.createDirectory(
            at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? manager.removeItem(at: root)
        // A self-referential symlink *at the root*: opening the disk-backed custody/inventory
        // authority fails rather than turning this unreadable default root into empty state.
        try manager.createSymbolicLink(atPath: root.path, withDestinationPath: root.path)
        defer { try? manager.removeItem(at: root) }

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "Leaving the mesh could not verify project-key deletion") == true)
        #expect(runner.store.lastError?.contains(
            "The transition continued with admission closed") == true)
        #expect(runner.store.pairedDevices.isEmpty)
        #expect(!runner.store.canMaterializeProjectsHere)
        let pending = try await runner.app.database.projectKeyMaterialCleanupPending()
        #expect(pending)

        try manager.removeItem(at: root)
        try await runner.installDurabilityRuntime(at: root)
        let restartedCustody = try #require(await runner.custody())
        #expect(restartedCustody.quarantineState == .startupLatched)
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
        #expect(restartedCustody.quarantineState == .none)
    }

    @Test("A failed durable cleanup-obligation write still aborts leave")
    func failedDurableObligationWriteStillAbortsLeave() async throws {
        let external = try ExternalProjectKeyRootFixture()
        defer { external.cleanup() }
        let runner = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, installRuntime: false,
            storageLocations: external.locations)
        defer { runner.cleanup() }
        let pairedBefore = runner.store.pairedDevices.map(\.deviceID)
        try external.disconnect()
        try await runner.app.database.writer.write { db in
            try db.execute(sql: "DROP TABLE hydrangea_project_key_security_state")
        }

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "independent cleanup obligation could not be written and read back") == true)
        #expect(runner.store.lastError?.contains("transition was aborted") == true)
        #expect(runner.store.pairedDevices.map(\.deviceID) == pairedBefore)
        #expect(!runner.store.canMaterializeProjectsHere)
    }

    /// N1: the lease-drain timeout's durable cleanup-obligation write used to be a bare `try?`. A
    /// device that lost that write would come back believing it owed no purge while key material
    /// was still on disk, so the write is verified and its failure travels out with the error
    /// rather than being swallowed.
    @Test("A lease-drain timeout carries an unpersistable cleanup obligation out with its error")
    func leaseDrainTimeoutReportsUnpersistedCleanupObligation() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let lease = try #require(runner.store.beginProjectMaterializationLease())
        defer { runner.store.finishProjectMaterializationLease(lease) }
        // Remove the one table the v49 obligation lives in, so its write genuinely fails.
        try await runner.app.database.writer.write { db in
            try db.execute(sql: "DROP TABLE hydrangea_project_key_security_state")
        }

        var caught: (any Error)?
        do {
            _ = try await runner.store.purgeAllProjectKeyMaterial()
        } catch {
            caught = error
        }
        let purgeError = try #require(caught as? AppStore.ProjectKeyMaterialPurgeError)
        guard case .materializationLeaseDrainTimedOut(let obligationFailure) = purgeError else {
            Issue.record("expected a lease-drain timeout, got \(purgeError)")
            return
        }
        #expect(obligationFailure != nil)
        #expect("\(purgeError)".contains(
            "the project-key cleanup obligation could not be persisted"))
    }

    @Test("Reset keeps the node stopped and custody latched when inventory reconstruction fails")
    func resetFailureDoesNotRestartTheNodeOrReleaseCustody() async throws {
        let mac = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, startListener: true)
        defer { mac.cleanup() }
        let custody = try #require(await mac.custody())
        let project = UUID()
        _ = try custody.ensureKey(for: project)
        let inventory = mac.root.appendingPathComponent("project-key-bundle-inventory.json")
        _ = try SecretFile.write(Data("not-json".utf8), to: inventory)

        await mac.store.resetHydrangeaMeshConfig()

        #expect(custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect((await mac.node.diagnostics.serverSnapshot()).state == .off)
        #expect(mac.store.lastError?.contains(
            "Project-key quarantine reconstruction failed") == true)
        #expect(!mac.store.canMaterializeProjectsHere)
    }

    @Test("Reset releases custody and starts the node only after clean reconstruction")
    func successfulResetReleasesCustodyBeforeStartingTheNode() async throws {
        let mac = try await ProjectKeyRunnerFixture.make(
            producerCustody: true, startListener: true)
        defer { mac.cleanup() }
        let custody = try #require(await mac.custody())
        let project = UUID()
        _ = try custody.ensureKey(for: project)

        await mac.store.resetHydrangeaMeshConfig()

        #expect(!custody.startupLatched)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect((await mac.node.diagnostics.serverSnapshot()).state == .running)
    }

    @Test("Reset refuses an authenticated project-key push after purge under the old identity")
    func resetRefusesPushAfterPurgeBeforeFreshIdentityStarts() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(startListener: true)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 1, revisedAt: purgeTick, project: project,
                    generations: [1: 0xA1], active: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(custody.key(for: project, generation: 1) != nil)

        let barrier = ProjectKeyLifecycleTestBarrier()
        runner.store.projectKeyLifecycleDidPurgeForTesting = { await barrier.pause() }
        let resetting = Task { @MainActor in
            await runner.store.resetHydrangeaMeshConfig()
        }
        await barrier.waitUntilReached()
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        let pushed = SealedCredentialEnvelope(records: [
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60),
                    project: project, generations: [2: 0xB2], active: 2),
                to: runner.vault.sealingPublicKey),
        ])
        _ = await runner.store.landCredentialUpdate(
            pushed, from: purgeProducerDeviceID, kind: .mac, tombstones: [])
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        await barrier.release()
        await resetting.value
        #expect(runner.vault.projectKeyGenerations().isEmpty)
        #expect(custody.key(for: project, generation: 2) == nil)
        #expect(runner.store.pairedDevices.isEmpty)
    }

    @Test("Leave refuses an authenticated project-key push after purge until membership retires")
    func leaveRefusesPushAfterPurgeBeforeMembershipRetirement() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let project = UUID()
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 1, revisedAt: purgeTick, project: project,
                    generations: [1: 0xA1], active: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)

        let barrier = ProjectKeyLifecycleTestBarrier()
        runner.store.projectKeyLifecycleDidPurgeForTesting = { await barrier.pause() }
        let leaving = Task { @MainActor in await runner.store.leaveMesh() }
        await barrier.waitUntilReached()
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        let pushed = SealedCredentialEnvelope(records: [
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60),
                    project: project, generations: [2: 0xB2], active: 2),
                to: runner.vault.sealingPublicKey),
        ])
        _ = await runner.store.landCredentialUpdate(
            pushed, from: purgeProducerDeviceID, kind: .mac, tombstones: [])
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        await barrier.release()
        await leaving.value
        #expect(runner.vault.projectKeyGenerations().isEmpty)
        #expect(runner.store.pairedDevices.isEmpty)
    }

    @Test(
        "Reset reaches its identity operation after a failed purge only with durable quarantine",
        .enabled(if: supportsImmutableFiles))
    func resetQuarantinesAFailedWholeStorePurge() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(prepare: false)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 1, revisedAt: purgeTick, project: project,
                    generations: [1: 0xA1], active: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(custody.key(for: project, generation: 1) != nil)
        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: aggregate.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path) }

        await runner.store.resetHydrangeaMeshConfig()
        #expect(runner.store.lastError?.contains(
            "Resetting Hydrangea could not verify project-key deletion") == true)
        // This second error proves reset proceeded to the identity/pairing operation instead of
        // trapping the user at the purge failure.
        #expect(runner.store.lastError?.contains(
            "Hydrangea reset was rejected before changing identity or pairings") == true)
        #expect(custody.startupLatched)
        #expect(manager.fileExists(atPath:
            runner.root.appendingPathComponent("control/purge-pending").path))
        #expect(!runner.store.canMaterializeProjectsHere)

        try SecretFile.write(
            Data(repeating: 0xA1, count: 32),
            to: runner.keyFile(project, generation: 1))
        let restarted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restarted.startupLatched)
        #expect(restarted.key(for: project, generation: 1) == nil)

        try manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path)
        _ = try await runner.store.purgeAllProjectKeyMaterial()
        #expect(custody.startupLatched)
        #expect(await runner.node.persistenceCoordinator
            .prepareAndRequireVerified(.serverPrerequisites))
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())
        #expect(custody.quarantineState == .none)
        #expect(!manager.fileExists(atPath: aggregate.path))
    }

    @Test(
        "Leave proceeds on verified v49 when purge-pending cannot be made durable",
        .enabled(if: supportsImmutableFiles))
    func leaveUsesVerifiedV49WhenQuarantineMarkerWriteFails() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        _ = try await landTwoGenerations(runner, custody: custody)
        let mirrored = try await runner.app.seedRemoteArtifacts(
            deviceID: purgeProducerDeviceID)
        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: aggregate.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path) }
        _ = try runner.blockPurgePendingMarker()

        await runner.store.leaveMesh()

        #expect(runner.store.lastError?.contains(
            "independent cleanup obligation was written and read back") == true)
        #expect(runner.store.lastError?.contains("Marker error:") == true)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(await !runner.app.hasMirror(sessionID: mirrored))
        #expect(!(try await runner.app.hasCasts(deviceID: purgeProducerDeviceID)))
    }

    @Test(
        "Reset proceeds on verified v49 when purge-pending cannot be made durable",
        .enabled(if: supportsImmutableFiles))
    func resetUsesVerifiedV49WhenQuarantineMarkerWriteFails() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(prepare: false)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 1, revisedAt: purgeTick, project: project,
                    generations: [1: 0xA1], active: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(custody.key(for: project, generation: 1) != nil)
        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: aggregate.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path) }
        _ = try runner.blockPurgePendingMarker()

        await runner.store.resetHydrangeaMeshConfig()

        #expect(runner.store.lastError?.contains(
            "independent cleanup obligation was written and read back") == true)
        #expect(runner.store.lastError?.contains(
            "Hydrangea reset was rejected before changing identity or pairings") == true)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(!runner.store.canMaterializeProjectsHere)
    }

    @Test("A whole-kind retry intent survives a crash before materialization drain")
    func wholeKindTombstoneIntentSurvivesCrashBeforeDrain() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let lease = try #require(runner.store.beginProjectMaterializationLease())
        let stone = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: purgeTick.addingTimeInterval(120),
            originDeviceID: purgeProducerDeviceID)

        await runner.store.receiveCredentialRevocation(
            [stone], from: purgeProducerDeviceID)

        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() != nil)
        #expect(runner.vault.projectKeyGenerations()
            == [purgeSlot(project, 1), purgeSlot(project, 2)])
        #expect(FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        runner.store.finishProjectMaterializationLease(lease)

        let restarted = runner.restartedAppStore()
        #expect(await restarted.retryProjectKeyQuarantineAtStartup())
        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() == nil)
        #expect(runner.vault.projectKeyGenerations().isEmpty)
        #expect(try await runner.node.persistedCredentialTombstones().contains {
            $0.kind == .hydrangeaProjectKeyBundle
        })
    }

    /// The crash window itself: `prepare: false` leaves the node's persistence unverified, so the
    /// authenticated ledger write at the end of the revocation fails after the material half has
    /// already succeeded. That is the state a process killed between the two commit points wakes
    /// up in, and it is the reason this fixture seeds its material through the vault — the store's
    /// landing path refuses outright while the ledger is unreadable.
    @Test("A whole-kind retry intent survives a crash after purge but before the ledger")
    func wholeKindTombstoneIntentSurvivesCrashAfterPurgeBeforeLedger() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(prepare: false)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(
            runner, custody: custody, throughStore: false)
        let stone = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: purgeTick.addingTimeInterval(120),
            originDeviceID: purgeProducerDeviceID)

        await runner.store.receiveCredentialRevocation(
            [stone], from: purgeProducerDeviceID)

        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() != nil)
        #expect(runner.vault.projectKeyGenerations().isEmpty)
        #expect(!FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        #expect(await runner.node.persistenceCoordinator
            .prepareAndRequireVerified(.serverPrerequisites))
        // Verified persistence is back, so what is still closed here is closed by the outstanding
        // intent and not by the unprepared node: the window between the two commit points refuses
        // materialization, and a producer re-offering the same bundle is turned away rather than
        // re-arming material whose whole-kind tombstone has not been recorded yet.
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(runner.store.currentProjectKeyLandingRefusalReason() == "quarantine-active")
        try await runner.land(purgeProjectKeysBundle(
            revision: 2, revisedAt: purgeTick, project: project,
            generations: [1: 0xA1, 2: 0xB2], active: 2))
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        let restarted = runner.restartedAppStore()
        #expect(await restarted.retryProjectKeyQuarantineAtStartup())
        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() == nil)
        #expect(try await runner.node.persistedCredentialTombstones().contains {
            $0.kind == .hydrangeaProjectKeyBundle
        })
    }

    @Test("A whole-kind retry intent survives a crash after the ledger but before clear")
    func wholeKindTombstoneIntentSurvivesCrashAfterLedgerBeforeIntentClear() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        _ = try await landTwoGenerations(runner, custody: custody)
        try await setProjectKeyTombstoneRetryDeleteBlocked(
            true, database: runner.app.database)
        let stone = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: purgeTick.addingTimeInterval(120),
            originDeviceID: purgeProducerDeviceID)

        await runner.store.receiveCredentialRevocation(
            [stone], from: purgeProducerDeviceID)

        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() != nil)
        #expect(try await runner.node.persistedCredentialTombstones().contains {
            $0.kind == .hydrangeaProjectKeyBundle
        })
        #expect(!runner.store.canMaterializeProjectsHere)
        try await setProjectKeyTombstoneRetryDeleteBlocked(
            false, database: runner.app.database)

        let restarted = runner.restartedAppStore()
        #expect(await restarted.retryProjectKeyQuarantineAtStartup())
        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() == nil)
    }

    @Test("Startup retry intent refuses landing and materialization until replay completes")
    func startupIntentRefusesLandingAndMaterializationUntilRetryCompletes() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        custody.rearmStartupLatch()
        let intent = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: purgeTick.addingTimeInterval(120),
            originDeviceID: purgeProducerDeviceID)
        try await runner.app.database.setPendingProjectKeyCredentialTombstone(intent)
        let restarted = runner.restartedAppStore()
        let lease = try #require(restarted.beginProjectMaterializationLease())

        #expect(!(await restarted.retryProjectKeyQuarantineAtStartup()))
        #expect(!restarted.canMaterializeProjectsHere)
        #expect(custody.startupLatched)
        let replay = try purgeSealedProjectKeys(
            purgeProjectKeysBundle(
                revision: 2, revisedAt: intent.deletedAt.addingTimeInterval(60),
                project: project, generations: [2: 0xB2], active: 2),
            to: try #require(restarted.runnerCredentialVault?.sealingPublicKey))
        await restarted.receiveCredentialProvision(
            SealedCredentialEnvelope(records: [replay]), from: purgeProducerDeviceID)
        #expect(Set(restarted.runnerCredentialVault?.projectKeyGenerations() ?? [])
            == [purgeSlot(project, 1), purgeSlot(project, 2)])

        restarted.finishProjectMaterializationLease(lease)
        #expect(await restarted.retryProjectKeyQuarantineAtStartup())
        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() == nil)
        #expect(restarted.runnerCredentialVault?.projectKeyGenerations().isEmpty == true)
    }

    @Test("A failed v52 write aborts before aggregate or custody purge")
    func failedIntentPersistenceAbortsBeforePurge() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        try await setProjectKeyTombstoneRetryInsertBlocked(
            true, database: runner.app.database)

        await runner.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)

        #expect(try await runner.app.database.pendingProjectKeyCredentialTombstone() == nil)
        #expect(runner.vault.projectKeyGenerations()
            == [purgeSlot(project, 1), purgeSlot(project, 2)])
        #expect(custody.key(for: project, generation: 1) != nil)
        #expect(FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        #expect(!runner.store.canMaterializeProjectsHere)
        try await setProjectKeyTombstoneRetryInsertBlocked(
            false, database: runner.app.database)
    }

    /// B4, self-revocation: a whole-kind tombstone for the project-key kind can only reach a runner
    /// from an older or hostile peer, and nothing in this build mints one — so it fails safe by
    /// erasing both stores and suppressing what it held, rather than erasing the sealed aggregate
    /// and leaving custody free to keep re-serving every generation it had already recovered.
    @Test("A whole-kind project-key tombstone erases the aggregate, custody, and the read")
    func aWholeKindTombstoneErasesBothStores() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)

        await runner.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)

        // The stone was genuinely absorbed. `applyCredentialRevocation` returns before the purge
        // when the merge yields nothing, so without this the whole case could pass vacuously on a
        // revocation that never happened.
        let recorded = await runner.store.credentialTombstones()
        #expect(recorded?.contains { $0.kind == .hydrangeaProjectKeyBundle } == true)

        let restartedVault = RunnerCredentialVault(
            home: runner.home, sealingKeyBytes: runner.sealingKeyBytes)
        #expect(restartedVault.projectKeyGenerations().isEmpty)
        let restartedCustody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restartedCustody.key(for: project, generation: 1) == nil)
        #expect(restartedCustody.key(for: project, generation: 2) == nil)
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 1).path))
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 2).path))
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.key(for: project, generation: 2) == nil)
        // Durably, not just by deletion: the slots this runner was cut off from are on the
        // suppression list, so a restore of the whole root cannot re-arm them.
        let suppressed = Set(custody.suppressedSlots())
        #expect(suppressed.contains(purgeSlot(project, 1)))
        #expect(suppressed.contains(purgeSlot(project, 2)))
    }

    @Test("A Mac whole-kind revocation purges custody without a runner vault")
    func macWholeKindRevocationPurgesCustodyWithoutRunnerVault() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        #expect(runner.store.canMaterializeProjectsHere)

        // Keep the already-bound recovery closure but remove the AppStore's runner aggregate. This
        // is the security-relevant Mac shape: custody can recover again unless the active identities
        // are enumerated and suppressed before the generation files are purged.
        runner.store.runnerCredentialVault = nil
        await runner.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)

        #expect(!FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        #expect(!FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 2).path))
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.key(for: project, generation: 2) == nil)
        #expect(Set(custody.suppressedSlots()).isSuperset(of: [
            purgeSlot(project, 1), purgeSlot(project, 2),
        ]))
        #expect(runner.store.canMaterializeProjectsHere)
    }

    @Test("A Mac whole-kind revocation suppresses an inventory-only recoverable generation")
    func macWholeKindRevocationSuppressesKeychainOnlyInventoryGeneration() async throws {
        let mac = try await ProjectKeyRunnerFixture.make(producerCustody: true)
        defer { mac.cleanup() }
        let custody = try #require(await mac.custody())
        let project = UUID()
        let key = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0xC7, count: 32))
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == project && generation == 1 ? key : nil
            })
        let inventory = HydrangeaProjectKeyProducerInventory(root: mac.root)
        #expect(try inventory.recordAvailable(
            projectUUID: project, generation: 1, key: key))
        let keyFile = mac.keyFile(project, generation: 1)
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))

        await mac.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)

        #expect(custody.suppressedSlots().contains(purgeSlot(project, 1)))
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        #expect(mac.store.canMaterializeProjectsHere)

        // A fresh custody instance can still reach the simulated Keychain recovery closure, but
        // the durable identity-only suppression reconstructed for the whole-kind stone wins first.
        let restarted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: mac.root,
            recover: { uuid in uuid == project ? key : nil })
        #expect(restarted.suppressedSlots().contains(purgeSlot(project, 1)))
        #expect(restarted.key(for: project, generation: 1) == nil)
    }

    @Test("A Mac node-owned deletion purges custody without a runner vault")
    func macNodeOwnedDeletionPurgesCustodyWithoutRunnerVault() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        runner.store.runnerCredentialVault = nil

        await runner.store.deleteCredentialMaterial(HydrangeaCredentialDeletionBatch(
            tombstones: [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)]))

        #expect(!FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 1).path))
        #expect(!FileManager.default.fileExists(
            atPath: runner.keyFile(project, generation: 2).path))
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.key(for: project, generation: 2) == nil)
        #expect(runner.store.canMaterializeProjectsHere)
    }

    @Test(
        "A whole-kind tombstone quarantines a failed purge until verified retry",
        .enabled(if: supportsImmutableFiles))
    func wholeKindRevocationQuarantinesAFailedPurge() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: aggregate.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path) }

        await runner.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)
        #expect(custody.quarantineState == .purgePending)
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(runner.store.lastError?.contains(
            "Credential revocation purge could not be verified") == true)
        let recorded = await runner.store.credentialTombstones()
        #expect(recorded?.contains {
            $0.kind == .hydrangeaProjectKeyBundle
        } == true)

        try SecretFile.write(
            Data(repeating: 0xA1, count: 32),
            to: runner.keyFile(project, generation: 1))
        let restarted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: runner.root)
        #expect(restarted.quarantineState == .purgePending)
        #expect(restarted.key(for: project, generation: 1) == nil)

        try manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path)
        _ = try await runner.store.purgeAllProjectKeyMaterial()
        #expect(custody.quarantineState == .none)
        #expect(!manager.fileExists(atPath: aggregate.path))
    }

    @Test(
        "Whole-kind revocation durably records intent when purge-pending is not durable",
        .enabled(if: supportsImmutableFiles))
    func wholeKindRevocationPersistsIndependentCleanupIntent() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        _ = try await landTwoGenerations(runner, custody: custody)
        let aggregate = runner.home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: aggregate.path)
        defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path) }
        let blockedMarker = try runner.blockPurgePendingMarker()

        await runner.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)

        #expect(runner.store.lastError?.contains(
            "independent cleanup obligation was written and read back") == true)
        #expect(runner.store.lastError?.contains("Marker error:") == true)
        #expect(!runner.store.canMaterializeProjectsHere)
        let recorded = try await runner.node.persistedCredentialTombstones()
        #expect(recorded.contains { $0.kind == .hydrangeaProjectKeyBundle })
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())

        // Reconstruct a fresh AppStore over the same database, vault HOME, node runtime, and
        // custody root. Its process-local cleanup flag starts false, so the only way this restart
        // can remain closed is by reading the independent metadata obligation.
        let restartedStore = AppStore(
            database: runner.app.database,
            worktrees: GitWorktreeManager(now: { purgeTick }),
            transcriptsDir: runner.root.appendingPathComponent(
                "restart-transcripts", isDirectory: true),
            storageLocations: runner.store.storageLocations,
            now: { purgeTick }
        ) { _ in
            ScriptedBackend { events, _ in
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        PurgeStoreReaper.track(restartedStore, owner: runner.store)
        restartedStore.runnerCredentialVault = RunnerCredentialVault(
            home: runner.home, sealingKeyBytes: runner.sealingKeyBytes)
        restartedStore.hydrangeaNode = runner.node
        restartedStore.hydrangeaDurabilityPort = runner.node.durabilityPort
        restartedStore.syncRunning = true
        restartedStore.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)

        await restartedStore.retryProjectKeyQuarantineAtStartup()
        #expect(!restartedStore.canMaterializeProjectsHere)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())

        try manager.setAttributes([.immutable: false], ofItemAtPath: aggregate.path)
        try manager.removeItem(at: blockedMarker)
        await restartedStore.retryProjectKeyQuarantineAtStartup()
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    @Test("A tombstone persistence failure still suppresses and purges before retry")
    func tombstonePersistenceFailureFailsClosedAndRetries() async throws {
        let runner = try await ProjectKeyRunnerFixture.make(prepare: false)
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        _ = try runner.vault.landProjectKeyBundle(
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 1, revisedAt: purgeTick, project: project,
                    generations: [1: 0xA1], active: 1),
                to: runner.vault.sealingPublicKey),
            from: purgeProducerDeviceID)
        #expect(custody.key(for: project, generation: 1) != nil)

        await runner.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(120),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)

        #expect(runner.store.lastError?.contains(
            "Credential revocation could not be recorded; retrying") == true)
        #expect(!runner.store.canMaterializeProjectsHere)
        #expect(runner.vault.projectKeyGenerations().isEmpty)
        #expect(custody.key(for: project, generation: 1) == nil)
        #expect(custody.suppressedSlots().contains(purgeSlot(project, 1)))

        // Repair the injected not-prepared state. The coalesced credential retry records the same
        // tombstone and only then re-opens the capability gate.
        #expect(await runner.node.persistenceCoordinator
            .prepareAndRequireVerified(.serverPrerequisites))
        runner.store.scheduleManagedCredentialSync()
        #expect(await hydrangeaEventually(timeout: .seconds(5)) {
            let recorded = await runner.store.credentialTombstones()
            return recorded?.contains {
                $0.kind == .hydrangeaProjectKeyBundle
            } == true
        })
        // Recording the tombstone is the first durable commit in the retry; the same actor turn
        // still has to recompute quarantine and republish before admission is live again. Wait for
        // that complete result rather than sampling the intermediate committed-row state.
        #expect(await hydrangeaEventually(timeout: .seconds(5)) {
            await runner.store.canMaterializeProjectsHere
        })
    }

    /// §17 (B-1): a whole-kind deletion must bind the project-key kind exactly the way it binds
    /// every other one. `landProjectKeyBundle` was the single landing path that never consulted
    /// tombstones, so a producer authenticated *before* the deletion could replay a covered bundle —
    /// including a generation this runner had never censused, and therefore never suppressed —
    /// straight back into an aggregate the revocation had just emptied. The replay runs after a
    /// simulated restart because that is the shape the bypass survives: process memory is gone and
    /// the durable stone is the only thing left that can refuse it.
    ///
    /// The stone is minted *behind* the landed aggregate revision on purpose. Absorption has to push
    /// it past what this device actually holds, and for project keys that means reading the vault
    /// aggregate: `CredentialProvider` has no store for this kind and reports nothing held.
    @Test("A whole-kind tombstone refuses a covered replay through both landing verbs after restart")
    func wholeKindTombstoneRefusesCoveredReplaysAfterRestart() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = UUID()
        try await runner.land(purgeProjectKeysBundle(
            revision: 1, revisedAt: purgeTick, project: project,
            generations: [1: 0xA1], active: 1))
        #expect(runner.vault.projectKeyGenerations() == [purgeSlot(project, 1)])
        #expect(custody.key(for: project, generation: 1) != nil)
        let landedRevision = try #require(
            runner.vault.projectKeyDescriptor(deviceID: purgeRunnerDeviceID)?.updatedAt)

        await runner.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: purgeTick.addingTimeInterval(-600),
                originDeviceID: purgeProducerDeviceID)],
            from: purgeProducerDeviceID)

        let recorded = try #require(await runner.store.credentialTombstones())
        let stone = try #require(recorded.first { $0.kind == .hydrangeaProjectKeyBundle })
        // Absorbed past the aggregate, not merely recorded at the instant it was minted.
        #expect(stone.deletedAt > landedRevision)
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        // Restart: a fresh vault over the same HOME, and the stone read back off durable storage.
        let restartedVault = RunnerCredentialVault(
            home: runner.home, sealingKeyBytes: runner.sealingKeyBytes)
        #expect(restartedVault.projectKeyGenerations().isEmpty)
        runner.store.runnerCredentialVault = restartedVault
        let persisted = try await runner.node.persistedCredentialTombstones()
        #expect(persisted.contains { $0.kind == .hydrangeaProjectKeyBundle })

        // Generation 2 was never censused by the purge and is not on any suppression list; producer
        // authority is intact, because this is still the paired Mac. The stone is the only thing in
        // the path that can refuse this bundle.
        let replay = try purgeSealedProjectKeys(
            purgeProjectKeysBundle(
                revision: 2, revisedAt: purgeTick.addingTimeInterval(60),
                project: project, generations: [2: 0xB2], active: 2),
            to: restartedVault.sealingPublicKey)
        #expect(stone.suppresses(recordUpdatedAt: replay.updatedAt))

        _ = await runner.store.landCredentialUpdate(
            SealedCredentialEnvelope(records: [replay]),
            from: purgeProducerDeviceID, kind: .mac, tombstones: persisted)
        #expect(restartedVault.projectKeyGenerations().isEmpty)

        await runner.store.receiveCredentialProvision(
            SealedCredentialEnvelope(records: [replay]), from: purgeProducerDeviceID)
        #expect(restartedVault.projectKeyGenerations().isEmpty)

        // The vault is the durable backstop for any caller that reaches it another way: the same
        // record offered straight to the aggregate under the same stones is refused there too.
        #expect(throws: RunnerCredentialVault.SuppressedByTombstone.self) {
            _ = try restartedVault.landProjectKeyBundle(
                replay, from: purgeProducerDeviceID, tombstones: persisted)
        }
        #expect(custody.key(for: project, generation: 2) == nil)
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 2).path))

        // Non-vacuity, and the freshness rule stated exactly: the *same* generation from the *same*
        // producer lands once its revision post-dates the deletion. A blanket kind-level refusal, or
        // a landing path left closed by the revocation, would fail here.
        let reissued = try purgeSealedProjectKeys(
            purgeProjectKeysBundle(
                revision: 3, revisedAt: stone.deletedAt.addingTimeInterval(60),
                project: project, generations: [2: 0xB2], active: 2),
            to: restartedVault.sealingPublicKey)
        await runner.store.receiveCredentialProvision(
            SealedCredentialEnvelope(records: [reissued]), from: purgeProducerDeviceID)
        #expect(restartedVault.projectKeyGenerations() == [purgeSlot(project, 2)])
    }

    /// §17 (B-2): the window between the physical purge and the v49 obligation clear. A whole-store
    /// purge now runs inside its own lifecycle transaction, so while it is parked here the landing
    /// epoch has already advanced and the owner set is non-empty — an authenticated push and a
    /// queued provision both meet the admission gate instead of writing a fresh slot into an
    /// aggregate that is about to be declared clean. Before this, the standalone retry caller closed
    /// only the materialization gate, and a slot landed in this window stayed in the aggregate and
    /// was recoverable from it.
    @Test("A purge in flight refuses both a push and a provision before the obligation clears")
    func purgeInFlightRefusesPushAndProvisionBeforeObligationClears() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)

        let barrier = ProjectKeyLifecycleTestBarrier()
        runner.store.projectKeyPurgeDidPurgePhysicallyForTesting = { await barrier.pause() }
        let purging = Task { @MainActor in
            _ = try await runner.store.purgeAllProjectKeyMaterial()
        }
        await barrier.waitUntilReached()
        // Parked after the physical purge and before the clear: the aggregate is already empty and
        // the durable cleanup obligation is still outstanding.
        #expect(runner.vault.projectKeyGenerations().isEmpty)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())

        let landing = SealedCredentialEnvelope(records: [
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60),
                    project: project, generations: [3: 0xC3], active: 3),
                to: runner.vault.sealingPublicKey),
        ])

        runner.store.lastError = nil
        _ = await runner.store.landCredentialUpdate(
            landing, from: purgeProducerDeviceID, kind: .mac, tombstones: [])
        // TRANSIENT, not a failure: the producer is authorised and should retry once the lifecycle
        // transaction closes, which is what distinguishes this from a rejected bundle.
        #expect(runner.store.lastError?.hasPrefix(
            HydrangeaDispatchRefusalClass.transientPrefix) == true)
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        runner.store.lastError = nil
        await runner.store.receiveCredentialProvision(landing, from: purgeProducerDeviceID)
        #expect(runner.store.lastError?.hasPrefix(
            HydrangeaDispatchRefusalClass.transientPrefix) == true)
        #expect(runner.vault.projectKeyGenerations().isEmpty)

        await barrier.release()
        _ = try await purging.value
        #expect(runner.vault.projectKeyGenerations().isEmpty)
        #expect(custody.key(for: project, generation: 3) == nil)
        #expect(!FileManager.default.fileExists(atPath: runner.keyFile(project, generation: 3).path))
        #expect(!(try await runner.app.database.projectKeyMaterialCleanupPending()))
    }

    @Test("A released lifecycle owner still refuses push and provision while v49 stands")
    func cleanupObligationAloneRefusesPushAndProvision() async throws {
        let runner = try await ProjectKeyRunnerFixture.make()
        defer { runner.cleanup() }
        let custody = try #require(await runner.custody())
        let project = try await landTwoGenerations(runner, custody: custody)
        let originalSlots = runner.vault.projectKeyGenerations()

        let owner = runner.store.beginProjectKeyLifecycleTransaction("landing-v49-test")
        #expect(await runner.store.quarantineProjectKeysAfterPurgeFailure(
            NSError(domain: "test", code: 13), context: "test quarantine"))
        await runner.store.finishProjectKeyLifecycleTransactionAndRecompute(owner)
        #expect(try await runner.app.database.projectKeyMaterialCleanupPending())
        #expect(runner.store.currentProjectKeyLandingRefusalReason() == "quarantine-active")

        let landing = SealedCredentialEnvelope(records: [
            try purgeSealedProjectKeys(
                purgeProjectKeysBundle(
                    revision: 2, revisedAt: purgeTick.addingTimeInterval(60),
                    project: project, generations: [3: 0xC3], active: 3),
                to: runner.vault.sealingPublicKey),
        ])

        runner.store.lastError = nil
        _ = await runner.store.landCredentialUpdate(
            landing, from: purgeProducerDeviceID, kind: .mac, tombstones: [])
        #expect(runner.store.lastError?.hasPrefix(
            HydrangeaDispatchRefusalClass.transientPrefix) == true)
        #expect(runner.vault.projectKeyGenerations() == originalSlots)

        runner.store.lastError = nil
        await runner.store.receiveCredentialProvision(landing, from: purgeProducerDeviceID)
        #expect(runner.store.lastError?.hasPrefix(
            HydrangeaDispatchRefusalClass.transientPrefix) == true)
        #expect(runner.vault.projectKeyGenerations() == originalSlots)
    }
}
