import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTestSupport

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaCore
@testable import HydrangeaNode
@testable import NucleicCore

/// Gate for the cases below that write the process-wide credential store — the developer's own
/// Keychain on a Mac. See the suite comment for why they are opt-in.
private let writesCredentialStore =
    ProcessInfo.processInfo.environment["NUCLEIC_TEST_CREDENTIAL_STORE"] == "1"

/// Managed Git (Settings ▸ Git, including the Nucleic-managed key) converging across the user's own
/// devices: the revision clock every landing merges on, and the two landing paths that use it
/// (`CredentialProvider.landUpdate` device-side, `RunnerCredentialVault.land` runner-side).
///
/// Serialized: the revision clock lives in the shared defaults domain and the landings write the
/// process-wide credential store, so parallel cases would race each other's assertions.
///
/// The cases that *apply* a bundle are opt-in: applying writes the real `GitHubCredentialStore`,
/// which on a Mac is the developer's own Keychain, and clearing up afterwards deletes those items —
/// so they only run with `NUCLEIC_TEST_CREDENTIAL_STORE=1` set:
/// `NUCLEIC_TEST_CREDENTIAL_STORE=1 swift test --filter ManagedGitSyncTests`
/// (`SecretStores.default` has no injection seam, so there is no in-memory store to point them at.)
/// They are compiled unconditionally rather than `#if`-ed out, so a change that breaks them breaks
/// the build. The clock arithmetic below runs everywhere and only touches — and restores — the two
/// revision defaults.
@Suite("Managed Git sync", .serialized)
struct ManagedGitSyncTests {
    /// A bundle in the shape a `.managed` device forwards: the Nucleic-managed key plus the
    /// preferences that ride with it.
    private func managedBundle(stampedAt: Date?, commitName: String = "Nucleic") -> GitCredentialBundle {
        GitCredentialBundle(
            authMode: GitHubAuthMode.managed.rawValue, token: "ghp_api",
            managedPrivateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nk\n-----END OPENSSH PRIVATE KEY-----",
            managedPublicKey: "ssh-ed25519 AAAA nucleic-managed", signCommits: true,
            ghForceSSH: true, gitForceSSH: true, availableInSandbox: true,
            sshConfig: "Host github.com\n  Port 443", commitName: commitName,
            commitEmail: "n@x.dev", updatedAt: stampedAt)
    }

    /// Run `body` with the revision clock restored afterwards, so a test can pin a local revision
    /// without leaving one behind in the shared defaults domain.
    private func withRestoredRevisionClock(_ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let stamp = defaults.object(forKey: GitHubCredentialSettings.managedGitUpdatedAtKey)
        let fingerprint = defaults.string(forKey: GitHubCredentialSettings.managedGitFingerprintKey)
        defer {
            defaults.set(stamp, forKey: GitHubCredentialSettings.managedGitUpdatedAtKey)
            defaults.set(fingerprint, forKey: GitHubCredentialSettings.managedGitFingerprintKey)
        }
        try body()
    }

    /// The revision survives the wire and is what the mesh sorts on: `intrinsicStamp` reports the
    /// bundle's own clock rather than the "now" a wire stamp would carry, and a bundle from before
    /// the field existed reports nothing (falling back to the wire stamp, like any stampless kind).
    @Test func gitBundleStampRoundTripsAndDrivesTheMergeClock() throws {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let bundle = managedBundle(stampedAt: stamp)
        let decoded = try GitCredentialBundle.decode(bundle.encoded())
        #expect(decoded == bundle)
        #expect(decoded.updatedAt == stamp)
        #expect(CredentialProvider.intrinsicStamp(of: .gitCredentialBundle, try bundle.encoded())
            == stamp)
        // Pre-field bundles decode fine and carry no clock.
        let unstamped = managedBundle(stampedAt: nil)
        #expect(CredentialProvider.intrinsicStamp(of: .gitCredentialBundle, try unstamped.encoded())
            == nil)
    }

    /// Strictly-newest-wins: a peer's older, identical or unstamped bundle is declined, and the
    /// local revision is left exactly where it was. This is what keeps a Mac the user just
    /// reconfigured from being reverted by a sibling that reconnects with a stale copy.
    @Test func applyIfNewerDeclinesOlderEqualAndUnstampedRevisions() {
        withRestoredRevisionClock {
            // Pin an active local mode: an inactive (`.none`) Mac adopts an active bundle whatever
            // the stamps say (`GitCredentialBundle.adoptionDecision`), which would write the real
            // store from this ungated case.
            let defaults = UserDefaults.standard
            let previousMode = defaults.object(forKey: GitHubCredentialSettings.authModeKey)
            defaults.set(GitHubAuthMode.managed.rawValue, forKey: GitHubCredentialSettings.authModeKey)
            defer { defaults.set(previousMode, forKey: GitHubCredentialSettings.authModeKey) }
            let local = Date(timeIntervalSince1970: 1_700_000_000)
            GitHubCredentialSettings.setManagedGitRevision(local, fingerprint: "test-fingerprint")

            #expect(!managedBundle(stampedAt: local.addingTimeInterval(-60)).applyIfNewer())
            #expect(!managedBundle(stampedAt: local).applyIfNewer())  // a re-delivery, not an edit
            #expect(!managedBundle(stampedAt: nil).applyIfNewer())  // pre-field: never out-ranks
            #expect(GitHubCredentialSettings.managedGitUpdatedAt == local)
            #expect(UserDefaults.standard
                .string(forKey: GitHubCredentialSettings.managedGitFingerprintKey)
                == "test-fingerprint")
        }
    }

    /// The anti-ping-pong gate, without applying anything: once a revision describes the current
    /// content, re-running the change hook mints nothing, and only a fingerprint that no longer
    /// matches advances the clock. Settings fires `onChange` for the writes a *landing* peer bundle
    /// makes to the very same defaults, so if this gate were provenance-based instead of
    /// content-based two Macs would trade ever-newer revisions forever.
    ///
    /// Runs everywhere: it reads the credential store (never writes it) and restores both revision
    /// defaults, so it holds whatever this machine's own Managed Git configuration happens to be.
    @Test func contentGateMintsARevisionOnlyWhenTheConfigurationActuallyChanged() {
        withRestoredRevisionClock {
            let minted = GitHubCredentialSettings.ensureManagedGitStamp()
            // Already stamped: the stamp is stable, and the hook finds nothing to publish...
            #expect(GitHubCredentialSettings.ensureManagedGitStamp() == minted)
            #expect(!GitHubCredentialSettings.markManagedGitChangedIfContentDiffers())
            #expect(GitHubCredentialSettings.managedGitUpdatedAt == minted)

            // ...until the content behind it differs, which is the only thing that advances it.
            GitHubCredentialSettings.setManagedGitRevision(minted, fingerprint: "stale")
            #expect(GitHubCredentialSettings.markManagedGitChangedIfContentDiffers())
            #expect((GitHubCredentialSettings.managedGitUpdatedAt ?? .distantPast) > minted)
            #expect(!GitHubCredentialSettings.markManagedGitChangedIfContentDiffers())
        }
    }

    /// A newer peer revision lands whole — mode, secrets and preferences — and the device adopts
    /// the *sender's* stamp. Adopting the sender's clock (rather than minting "now") is the
    /// anti-ping-pong invariant: the landing rewrites the same defaults Settings observes, and if
    /// that looked like a local edit the two Macs would trade ever-newer revisions forever. So the
    /// content fingerprint must already be current afterwards.
    @Test(.enabled(if: writesCredentialStore))
    func applyIfNewerAdoptsANewerRevisionWithoutBouncingItBack() {
        defer { GitCredentialBundle.clearLocal() }
        GitCredentialBundle.clearLocal()
        let incoming = Date(timeIntervalSince1970: 1_700_000_000)

        #expect(managedBundle(stampedAt: incoming).applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .managed)
        #expect(GitHubCredentialStore.loadManagedPrivateKey()?.contains("PRIVATE KEY") == true)
        #expect(GitHubCredentialSettings.managedCommitEmail == "n@x.dev")
        #expect(GitHubCredentialSettings.sshConfig == "Host github.com\n  Port 443")
        // The device is now ON the sender's revision, not a fresher one of its own...
        #expect(GitHubCredentialSettings.managedGitUpdatedAt == incoming)
        // ...and the `onChange` the landing triggers in Settings finds nothing to publish.
        #expect(!GitHubCredentialSettings.markManagedGitChangedIfContentDiffers())

        // A genuine local edit still mints a revision (the gate is content, not provenance).
        GitHubCredentialSettings.setManagedGitRevision(incoming, fingerprint: "stale")
        #expect(GitHubCredentialSettings.markManagedGitChangedIfContentDiffers())
        #expect((GitHubCredentialSettings.managedGitUpdatedAt ?? .distantPast) > incoming)
    }

    /// The device-side landing path end to end: a peer Mac seals its Managed Git identity to this
    /// device's sealing key and `landUpdate` opens, merges and reports it — the leg that makes the
    /// settings converge Mac↔Mac rather than only flowing device → runner.
    @Test(.enabled(if: writesCredentialStore))
    func landUpdateLandsASealedGitBundleFromAPeer() throws {
        defer { GitCredentialBundle.clearLocal() }
        GitCredentialBundle.clearLocal()
        let provider = CredentialProvider(deviceID: "dev-local")
        let bundle = managedBundle(stampedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let stub = SealedCredentialRecord(
            kind: .gitCredentialBundle, updatedAt: Date(),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            bundle.encoded(), to: provider.sealingPublicKey, additionalData: stub.additionalData)
        let envelope = SealedCredentialEnvelope(records: [
            SealedCredentialRecord(kind: .gitCredentialBundle, updatedAt: Date(), box: box)
        ])

        #expect(provider.landUpdate(envelope) == [.gitCredentialBundle])
        #expect(GitHubCredentialSettings.authMode == .managed)
        #expect(GitHubCredentialStore.loadManagedPrivateKey()?.contains("PRIVATE KEY") == true)
        // A replay of the same revision changes nothing and reports nothing landed.
        #expect(provider.landUpdate(envelope).isEmpty)
    }

    /// The runner side of the same clock. Two Macs with different Managed Git configurations both
    /// provision a runner on every connect; without the revision the last to speak would win, so a
    /// bundle older than what the runner already holds must be declined.
    @Test(.enabled(if: writesCredentialStore))
    func runnerVaultKeepsTheNewerGitRevision() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("nucleic-managedgit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: home)
            GitCredentialBundle.clearLocal()
        }
        GitCredentialBundle.clearLocal()
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)

        func record(_ bundle: GitCredentialBundle) throws -> SealedCredentialRecord {
            let stub = SealedCredentialRecord(
                kind: .gitCredentialBundle, updatedAt: Date(),
                box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
            let box = try SealedCredentialBox.seal(
                bundle.encoded(), to: runnerKey.publicKey.rawRepresentation,
                additionalData: stub.additionalData)
            return SealedCredentialRecord(kind: .gitCredentialBundle, updatedAt: Date(), box: box)
        }

        let newer = Date(timeIntervalSince1970: 1_700_000_000)
        let landed = try vault.land(record(managedBundle(stampedAt: newer, commitName: "Newer")))
        #expect(landed.contains("mode managed"))
        #expect(GitHubCredentialSettings.managedCommitName == "Newer")

        // The other Mac connects with its older configuration: declined, and nothing is clobbered.
        let declined = try vault.land(
            record(managedBundle(stampedAt: newer.addingTimeInterval(-3_600), commitName: "Older")))
        #expect(declined.contains("no newer revision"))
        #expect(GitHubCredentialSettings.managedCommitName == "Newer")
        #expect(GitHubCredentialSettings.managedGitUpdatedAt == newer)
    }

    // MARK: - Hydrangea project keys (slice-4 §8.1)
    //
    // The second secret bundle that rides the same sealed channel. None of these cases touch the
    // Managed Git store, so unlike the Git landings above they run everywhere: the producer
    // bundle is injected into the provider, and the runner side is driven against a temp HOME
    // with known keypairs.

    private func projectKey(_ seed: UInt8) -> Data { Data(repeating: seed, count: 32) }

    private func projectSlot(
        _ projectUUID: UUID, _ generation: UInt64
    ) -> HydrangeaDecryptableProjectKey {
        HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: generation)
    }

    /// One project entry: generations `seeds.keys`, keyed by the seed byte, active = the highest.
    private func project(
        _ projectUUID: UUID,
        _ seeds: [UInt64: UInt8],
        active: UInt64? = nil,
        revisedAt: Date,
        revokedThrough: UInt64? = nil,
        revokedAt: Date? = nil
    ) -> HydrangeaProjectKeyBundle.Project {
        HydrangeaProjectKeyBundle.Project(
            projectUUID: projectUUID,
            generations: seeds.map {
                HydrangeaProjectKeyBundle.Generation(
                    generation: $0.key, keyBytes: projectKey($0.value))
            },
            activeGeneration: active ?? (seeds.keys.max() ?? 1),
            revisedAt: revisedAt,
            revokedThroughGeneration: revokedThrough,
            revokedAt: revokedAt)
    }

    private func keyBundle(
        producer: String = "mac-a",
        revision: UInt64 = 1,
        revisedAt: Date,
        projects: [HydrangeaProjectKeyBundle.Project]
    ) -> HydrangeaProjectKeyBundle {
        HydrangeaProjectKeyBundle(
            producerDeviceID: producer, producerRevision: revision,
            revisedAt: revisedAt, projects: projects)
    }

    /// Seal a bundle exactly the way `CredentialProvider.sealedEnvelope` does: the raw kind is the
    /// AAD and the outer `updatedAt` is the bundle's own `revisedAt` (the store rejects any other).
    private func sealed(
        _ bundle: HydrangeaProjectKeyBundle, to publicKey: Data
    ) throws -> SealedCredentialRecord {
        let kind = CredentialKind.hydrangeaProjectKeyBundle
        let stub = SealedCredentialRecord(
            kind: kind, updatedAt: bundle.revisedAt,
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            bundle.encoded(), to: publicKey, additionalData: stub.additionalData)
        return SealedCredentialRecord(kind: kind, updatedAt: bundle.revisedAt, box: box)
    }

    private func tempHome() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("nucleic-projectkeys-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The AAD is the exact raw kind, so a box sealed as a project bundle cannot be replayed as
    /// any other kind — the same binding the Git bundle relies on, restated for the new kind
    /// because it is the only thing standing between "a runner asked for an API key" and "a
    /// runner was handed project keys".
    @Test func projectKeyBundleSealsAndOpensOnlyUnderItsExactKind() throws {
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let bundle = keyBundle(
            revisedAt: Date(timeIntervalSince1970: 1_700_000_000),
            projects: [project(UUID(), [1: 0xA1], revisedAt: Date(timeIntervalSince1970: 1_700_000_000))])
        let record = try sealed(bundle, to: recipient.publicKey.rawRepresentation)

        #expect(record.additionalData == Data("hydrangea-project-key-bundle".utf8))
        let opened = try record.box.open(with: recipient, additionalData: record.additionalData)
        #expect(try HydrangeaProjectKeyBundle.decode(opened) == bundle)
        // Any other kind's AAD — including the other secret bundle's — fails to open.
        for other in [CredentialKind.gitCredentialBundle, .claudeOAuth, .githubToken] {
            #expect(throws: (any Error).self) {
                try record.box.open(
                    with: recipient, additionalData: Data(other.rawValue.utf8))
            }
        }
    }

    /// The canonical encoding: byte-stable, sorted by project then generation, and validating on
    /// the way in *and* out. A malformed bundle must never reach the runner's merge, so the codec
    /// itself refuses one.
    @Test func projectKeyBundleEncodesCanonicallyAndRejectsMalformedInput() throws {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        // Deliberately reversed on the way in — the encoding is sorted, not insertion-ordered.
        let high = UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000001")!
        let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let bundle = keyBundle(revisedAt: at, projects: [
            project(high, [2: 0xB2, 1: 0xB1], revisedAt: at),
            project(low, [1: 0xA1], revisedAt: at),
        ])
        let encoded = try bundle.encoded()
        #expect(try bundle.encoded() == encoded)  // byte-stable across repeated encodes
        let decoded = try HydrangeaProjectKeyBundle.decode(encoded)
        #expect(decoded == bundle)
        #expect(try decoded.encoded() == encoded)
        #expect(decoded.projects.map(\.projectUUID) == [low, high])
        #expect(decoded.projects[1].generations.map(\.generation) == [1, 2])

        // Malformed input is refused by the codec, one rule at a time.
        let uuid = UUID()
        let duplicateProject = keyBundle(revisedAt: at, projects: [
            project(uuid, [1: 0xA1], revisedAt: at), project(uuid, [1: 0xA1], revisedAt: at),
        ])
        #expect(throws: HydrangeaProjectKeyBundleValidationError.duplicateProject(uuid)) {
            try duplicateProject.encoded()
        }
        let zeroGeneration = keyBundle(revisedAt: at, projects: [
            HydrangeaProjectKeyBundle.Project(
                projectUUID: uuid,
                generations: [.init(generation: 0, keyBytes: projectKey(0xA1))],
                activeGeneration: 1, revisedAt: at),
        ])
        #expect(throws: HydrangeaProjectKeyBundleValidationError.invalidGeneration(
            projectUUID: uuid, generation: 0)) { try zeroGeneration.encoded() }
        let shortKey = keyBundle(revisedAt: at, projects: [
            HydrangeaProjectKeyBundle.Project(
                projectUUID: uuid,
                generations: [.init(generation: 1, keyBytes: Data(repeating: 0xA1, count: 16))],
                activeGeneration: 1, revisedAt: at),
        ])
        #expect(throws: HydrangeaProjectKeyBundleValidationError.invalidKeyLength(
            projectUUID: uuid, generation: 1, actual: 16)) { try shortKey.encoded() }
        let duplicateGeneration = keyBundle(revisedAt: at, projects: [
            HydrangeaProjectKeyBundle.Project(
                projectUUID: uuid,
                generations: [
                    .init(generation: 1, keyBytes: projectKey(0xA1)),
                    .init(generation: 1, keyBytes: projectKey(0xA2)),
                ],
                activeGeneration: 1, revisedAt: at),
        ])
        #expect(throws: HydrangeaProjectKeyBundleValidationError.duplicateGeneration(
            projectUUID: uuid, generation: 1)) { try duplicateGeneration.encoded() }
        let unavailableActive = keyBundle(revisedAt: at, projects: [
            project(uuid, [1: 0xA1], active: 7, revisedAt: at),
        ])
        #expect(throws: HydrangeaProjectKeyBundleValidationError.unavailableActiveGeneration(
            projectUUID: uuid, generation: 7)) { try unavailableActive.encoded() }
        #expect(throws: (any Error).self) {
            try HydrangeaProjectKeyBundle.decode(Data("{\"v\":2}".utf8))
        }
    }

    /// The producer side: a Mac advertises and seals the bundle it was injected with, always on
    /// the bundle's own clock, only when a need names the kind — and a device with no bundle
    /// (every phone, runner, and test) advertises and seals nothing.
    @Test func providerAdvertisesAndSealsOnlyAnInjectedProducerBundle() throws {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let bundle = keyBundle(revisedAt: at, projects: [project(UUID(), [1: 0xA1], revisedAt: at)])
        let provider = CredentialProvider(
            deviceID: "mac-a", tombstones: [], projectKeyBundle: bundle)

        let descriptor = try #require(
            provider.manifest().records.first { $0.kind == .hydrangeaProjectKeyBundle })
        #expect(descriptor.updatedAt == at)
        #expect(descriptor.provenanceDeviceID == "mac-a")
        // Stable across repeated reads: the stamp is persisted, never "now", so a reconnecting
        // runner sees the same descriptor and nothing resends.
        #expect(provider.manifest().records
            .first { $0.kind == .hydrangeaProjectKeyBundle }?.updatedAt == at)
        #expect(provider.heldFreshness(of: .hydrangeaProjectKeyBundle) == at)

        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let envelope = try #require(provider.sealedEnvelope(for: WireCredentialNeed(
            kinds: [.hydrangeaProjectKeyBundle],
            sealingPublicKey: recipient.publicKey.rawRepresentation)))
        let record = try #require(envelope.records.first)
        #expect(envelope.records.count == 1)
        #expect(record.updatedAt == at)  // the outer stamp the store requires to match
        #expect(try HydrangeaProjectKeyBundle.decode(
            record.box.open(with: recipient, additionalData: record.additionalData)) == bundle)
        #expect(CredentialProvider.intrinsicStamp(
            of: .hydrangeaProjectKeyBundle, try bundle.encoded()) == at)

        // A need that doesn't name the kind never gets it appended.
        let gitOnly = provider.sealedEnvelope(for: WireCredentialNeed(
            kinds: [.gitCredentialBundle],
            sealingPublicKey: recipient.publicKey.rawRepresentation))
        #expect(gitOnly?.records.contains { $0.kind == .hydrangeaProjectKeyBundle } != true)

        // No injected bundle: not advertised, not sealed, whatever is asked for.
        let bare = CredentialProvider(deviceID: "mac-a", tombstones: [])
        #expect(!bare.manifest().records.contains { $0.kind == .hydrangeaProjectKeyBundle })
        #expect(bare.heldFreshness(of: .hydrangeaProjectKeyBundle) == nil)
        #expect(bare.sealedEnvelope(for: WireCredentialNeed(
            kinds: [.hydrangeaProjectKeyBundle],
            sealingPublicKey: recipient.publicKey.rawRepresentation)) == nil)
    }

    /// Recipient selection (§3.3): project keys go to `.cloud` runners only. `canOwnSessions`
    /// groups `.mac` with `.cloud`, so this is an exact-kind switch — a regression that reused
    /// the broad predicate would hand every peer Mac a competing producer's keys.
    @MainActor
    @Test func projectKeysAreOfferedToCloudRunnersOnly() {
        #expect(AppStore.managedCredentialKinds(for: .cloud, offeringProjectKeys: true)
            == [.gitCredentialBundle, .hydrangeaProjectKeyBundle])
        // Nothing to offer (no inventory, or this runner is already on that revision): Git only.
        #expect(AppStore.managedCredentialKinds(for: .cloud, offeringProjectKeys: false)
            == [.gitCredentialBundle])
        // A peer Mac gets the provider logins alongside Managed Git, but never project keys.
        #expect(AppStore.managedCredentialKinds(for: .mac, offeringProjectKeys: true)
            == [.gitCredentialBundle] + CredentialLineageStore.macSyncedKinds)
        #expect(!AppStore.managedCredentialKinds(for: .mac, offeringProjectKeys: true)
            .contains(.hydrangeaProjectKeyBundle))
        #expect(AppStore.managedCredentialKinds(for: .iphone, offeringProjectKeys: true).isEmpty)
        #expect(AppStore.managedCredentialKinds(
            for: PeerKind(rawValue: "watch"), offeringProjectKeys: true).isEmpty)
    }

    /// The runner's merge algebra through the vault: replay is a no-op, a second producer's
    /// entries union rather than replace, omission never deletes, a higher generation adds, and
    /// two runners that receive the same bundles in opposite orders end up holding the same set.
    @Test func vaultMergesEntryWiseAndIsArrivalOrderIndependent() throws {
        let homeA = tempHome(), homeB = tempHome()
        defer {
            try? FileManager.default.removeItem(at: homeA)
            try? FileManager.default.removeItem(at: homeB)
        }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: homeA, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = UUID(), second = UUID()

        let a1 = keyBundle(revisedAt: t0, projects: [project(first, [1: 0xA1], revisedAt: t0)])
        let landed = try vault.landProjectKeyBundle(try sealed(a1, to: publicKey), from: "mac-a")
        #expect(landed.changed)
        #expect(landed.added == [projectSlot(first, 1)])
        #expect(vault.custodyRecoveryGeneration(first, 1) != nil)
        // Generation 0 is normalized to 1 at this boundary only — never invented elsewhere.
        #expect(vault.custodyRecoveryGeneration(first, 0) != nil)
        #expect(vault.custodyRecoveryGeneration(first, 2) == nil)

        // Replay of the very same revision: nothing changes, so nothing downstream fires.
        let replay = try vault.landProjectKeyBundle(try sealed(a1, to: publicKey), from: "mac-a")
        #expect(!replay.changed)
        #expect(replay.added.isEmpty && replay.removed.isEmpty)

        // A second producer contributes a different project: union, not replacement.
        let t1 = t0.addingTimeInterval(60)
        let b1 = keyBundle(
            producer: "mac-b", revisedAt: t1,
            projects: [project(second, [1: 0xB1], revisedAt: t1)])
        let union = try vault.landProjectKeyBundle(try sealed(b1, to: publicKey), from: "mac-b")
        #expect(union.added == [projectSlot(second, 1)])
        #expect(Set(union.available) == [projectSlot(first, 1), projectSlot(second, 1)])

        // A rotation from the first producer adds the new generation and keeps the old one; the
        // other producer's project is absent from this bundle and survives untouched.
        let t2 = t0.addingTimeInterval(120)
        let a2 = keyBundle(
            revision: 2, revisedAt: t2,
            projects: [project(first, [1: 0xA1, 2: 0xA2], revisedAt: t2)])
        let rotated = try vault.landProjectKeyBundle(try sealed(a2, to: publicKey), from: "mac-a")
        #expect(rotated.added == [projectSlot(first, 2)])
        #expect(Set(rotated.available)
            == [projectSlot(first, 1), projectSlot(first, 2), projectSlot(second, 1)])

        // Omission never deletes: a later revision that mentions only generation 2 leaves 1 held.
        let t3 = t0.addingTimeInterval(180)
        let a3 = keyBundle(
            revision: 3, revisedAt: t3, projects: [project(first, [2: 0xA2], revisedAt: t3)])
        let omitted = try vault.landProjectKeyBundle(try sealed(a3, to: publicKey), from: "mac-a")
        #expect(omitted.removed.isEmpty)
        #expect(Set(omitted.available)
            == [projectSlot(first, 1), projectSlot(first, 2), projectSlot(second, 1)])

        // Same revision, different content — a forked producer is refused rather than merged. The
        // fork carries an entirely new project so no (project, generation) slot collides: this is
        // the producer-identity guard, not the slot-conflict guard exercised below.
        let forked = keyBundle(
            revision: 3, revisedAt: t3, projects: [project(UUID(), [1: 0xEE], revisedAt: t3)])
        #expect(throws: HydrangeaProjectKeyStoreError.producerRevisionFork) {
            try vault.landProjectKeyBundle(try sealed(forked, to: publicKey), from: "mac-a")
        }
        // A higher revision must also carry a strictly later clock.
        let backdated = keyBundle(
            revision: 4, revisedAt: t3, projects: [project(first, [2: 0xA2], revisedAt: t3)])
        #expect(throws: HydrangeaProjectKeyStoreError.producerTimestampDidNotAdvance) {
            try vault.landProjectKeyBundle(try sealed(backdated, to: publicKey), from: "mac-a")
        }
        // The producer id is authenticated by the connection, not claimed by the payload.
        #expect(throws: HydrangeaProjectKeyStoreError.authenticatedProducerMismatch) {
            try vault.landProjectKeyBundle(try sealed(a3, to: publicKey), from: "mac-b")
        }

        // The same three bundles in the opposite order converge on the same holdings.
        let other = RunnerCredentialVault(home: homeB, sealingKeyBytes: runnerKey.rawRepresentation)
        _ = try other.landProjectKeyBundle(try sealed(b1, to: publicKey), from: "mac-b")
        _ = try other.landProjectKeyBundle(try sealed(a1, to: publicKey), from: "mac-a")
        let converged = try other.landProjectKeyBundle(try sealed(a2, to: publicKey), from: "mac-a")
        #expect(Set(converged.available) == Set(rotated.available))
    }

    /// Fail-closed conflict: the same (project, generation) with different bytes can only mean one
    /// of the two producers is wrong, so the whole record is rejected and the runner keeps exactly
    /// what it had. A partial merge here would leave undecryptable shards behind.
    @Test func vaultRejectsAConflictingGenerationWithoutPartialMerge() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let contested = UUID(), innocent = UUID()

        let original = keyBundle(revisedAt: t0, projects: [project(contested, [1: 0xA1], revisedAt: t0)])
        _ = try vault.landProjectKeyBundle(try sealed(original, to: publicKey), from: "mac-a")

        let t1 = t0.addingTimeInterval(60)
        let conflicting = keyBundle(
            producer: "mac-b", revisedAt: t1,
            projects: [
                project(contested, [1: 0xFF], revisedAt: t1),
                project(innocent, [1: 0xB1], revisedAt: t1),
            ])
        #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: contested, generation: 1)) {
            try vault.landProjectKeyBundle(try sealed(conflicting, to: publicKey), from: "mac-b")
        }
        // Atomic: the innocent project in the same record did not land either.
        #expect(vault.projectKeyGenerations() == [projectSlot(contested, 1)])
        #expect(vault.custodyRecoveryGeneration(innocent, 1) == nil)
    }

    /// Revoke and re-enroll: a revoked-through threshold removes the suppressed generations from
    /// what the runner can decrypt (and reports them, so custody and presence can be purged), and
    /// a later generation for the same project still enrolls normally afterwards.
    @Test func vaultSuppressesRevokedGenerationsAndAcceptsReenrollment() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let uuid = UUID()

        _ = try vault.landProjectKeyBundle(
            try sealed(keyBundle(
                revisedAt: t0,
                projects: [project(uuid, [1: 0xA1, 2: 0xA2], revisedAt: t0)]), to: publicKey),
            from: "mac-a")
        #expect(vault.projectKeyGenerations() == [projectSlot(uuid, 1), projectSlot(uuid, 2)])

        let t1 = t0.addingTimeInterval(60)
        let revoked = keyBundle(revision: 2, revisedAt: t1, projects: [
            project(uuid, [2: 0xA2], active: 2, revisedAt: t1, revokedThrough: 1, revokedAt: t1),
        ])
        let outcome = try vault.landProjectKeyBundle(try sealed(revoked, to: publicKey), from: "mac-a")
        #expect(outcome.changed)
        #expect(outcome.removed == [projectSlot(uuid, 1)])
        #expect(vault.projectKeyGenerations() == [projectSlot(uuid, 2)])
        #expect(vault.custodyRecoveryGeneration(uuid, 1) == nil)
        // A re-delivery of the pre-revoke bundle cannot resurrect the suppressed generation.
        #expect(vault.custodyRecoveryGeneration(uuid, 1) == nil)

        let t2 = t0.addingTimeInterval(120)
        let reenrolled = keyBundle(revision: 3, revisedAt: t2, projects: [
            project(uuid, [2: 0xA2, 3: 0xA3], active: 3, revisedAt: t2,
                    revokedThrough: 1, revokedAt: t1),
        ])
        let after = try vault.landProjectKeyBundle(try sealed(reenrolled, to: publicKey), from: "mac-a")
        #expect(after.added == [projectSlot(uuid, 3)])
        #expect(vault.projectKeyGenerations() == [projectSlot(uuid, 2), projectSlot(uuid, 3)])
    }

    /// One-way by construction: the runner never mirrors the aggregate back, and a Mac that is
    /// handed one anyway ignores it before opening the box. Together these are what stop a
    /// runner's copy from ever becoming a Mac's authority.
    @Test func projectKeysAreNeverMirroredBackToADevice() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let bundle = keyBundle(revisedAt: t0, projects: [project(UUID(), [1: 0xA1], revisedAt: t0)])
        _ = try vault.landProjectKeyBundle(try sealed(bundle, to: publicKey), from: "mac-a")
        #expect(vault.currentPlaintext(for: .hydrangeaProjectKeyBundle) != nil)

        #expect(!RunnerCredentialVault.mirrorableKinds.contains(.hydrangeaProjectKeyBundle))
        let deviceKey = Curve25519.KeyAgreement.PrivateKey()
        #expect(vault.mirrorBackEnvelope(
            for: [.hydrangeaProjectKeyBundle],
            toSealingKey: deviceKey.publicKey.rawRepresentation) == nil)

        // Even a well-formed record sealed to the Mac's own key is dropped before it is opened.
        let provider = CredentialProvider(deviceID: "mac-a", tombstones: [])
        let record = try sealed(bundle, to: provider.sealingPublicKey)
        #expect(provider.landUpdate(SealedCredentialEnvelope(records: [record])).isEmpty)
    }

    /// The runner's outgoing descriptor is a stamp and nothing else: stable while the file is,
    /// moving only when a merge actually changed something. That is the whole anti-ping-pong
    /// argument for trigger 2 — a reconnect re-reads the same stamp and resends nothing.
    @Test func runnerDescriptorMovesOnlyWhenTheAggregateActuallyChanges() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let uuid = UUID()

        #expect(vault.projectKeyDescriptor(deviceID: "runner-1") == nil)
        let first = keyBundle(revisedAt: t0, projects: [project(uuid, [1: 0xA1], revisedAt: t0)])
        let landed = try vault.landProjectKeyBundle(try sealed(first, to: publicKey), from: "mac-a")
        let descriptor = try #require(vault.projectKeyDescriptor(deviceID: "runner-1"))
        #expect(descriptor.kind == .hydrangeaProjectKeyBundle)
        #expect(descriptor.provenanceDeviceID == "runner-1")
        #expect(descriptor.updatedAt == landed.aggregateRevisedAt)
        // Re-reading an unchanged file yields the identical descriptor...
        #expect(vault.projectKeyDescriptor(deviceID: "runner-1") == descriptor)
        // ...and so does a replay, because the merge reports no change.
        let replay = try vault.landProjectKeyBundle(try sealed(first, to: publicKey), from: "mac-a")
        #expect(!replay.changed)
        #expect(vault.projectKeyDescriptor(deviceID: "runner-1") == descriptor)

        let t1 = t0.addingTimeInterval(60)
        let next = keyBundle(
            revision: 2, revisedAt: t1, projects: [project(uuid, [1: 0xA1, 2: 0xA2], revisedAt: t1)])
        let advance = try vault.landProjectKeyBundle(try sealed(next, to: publicKey), from: "mac-a")
        #expect(advance.changed)
        let advanced = try #require(vault.projectKeyDescriptor(deviceID: "runner-1"))
        // The descriptor is exactly the stamp the merge reported, so what the producing Mac sees
        // and what the runner recorded can never disagree — that equality is what trigger 2 reads.
        #expect(advanced.updatedAt == advance.aggregateRevisedAt)
        #expect(advanced.updatedAt >= descriptor.updatedAt)
        #expect(vault.projectKeyGenerations() == [projectSlot(uuid, 1), projectSlot(uuid, 2)])
    }
}

// MARK: - Project-key seal authorization, push triggers, and the runner landing (slice-4 §3.3)
//
// File scope rather than static members on the suites below: the durability factory and the escrow
// closures are `@Sendable`, and a `static let` on a `@MainActor` suite is main-actor isolated and
// so unreadable from them.

private actor ProjectKeyExportTestBarrier {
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

private let keyProducerDeviceID = "MAC-KEY-PRODUCER"
private let keyRunnerDeviceID = "CLOUD-KEY-RUNNER"
private let keySiblingMacDeviceID = "MAC-SIBLING"
private let keyPhoneDeviceID = "IPHONE-SIBLING"
private let keyStrangerDeviceID = "UNPAIRED-STRANGER"
private let keyTick = Date(timeIntervalSince1970: 1_700_000_000)

private func projectKeyTestDirectory(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A recipient's own sealing key, minted the way a runner's vault mints one.
private func projectKeyRecipientKeypair() -> (private: Curve25519.KeyAgreement.PrivateKey, public: Data) {
    let key = Curve25519.KeyAgreement.PrivateKey()
    return (key, key.publicKey.rawRepresentation)
}

/// Somewhere for `bindGenerationAware` to recover from — this test's stand-in for the
/// synchronizable iCloud Keychain. Lock-protected rather than an actor because custody's recover
/// closure is synchronous and runs on whatever thread reached the escrow.
private final class ProjectKeyEscrowDouble: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [UInt64: HydrangeaCrypto.ProjectKey] = [:]

    func put(_ generation: UInt64, _ key: HydrangeaCrypto.ProjectKey) {
        lock.lock()
        defer { lock.unlock() }
        keys[generation] = key
    }

    func key(_ generation: UInt64) -> HydrangeaCrypto.ProjectKey? {
        lock.lock()
        defer { lock.unlock() }
        return keys[generation]
    }
}

/// A genuinely producing Mac: an enrolled project, a real durability runtime, and a real producer
/// inventory holding generation 1 of that project's key.
///
/// Built the way `HydrangeaProvisionRedrainTests` builds its dispatcher leg, and for the same
/// reason the assertions below need it: the authorization under test decides *whether the producer
/// bundle is read at all*, so a fixture with no bundle would let every negative pass without
/// deciding anything. `enrollNow` therefore asserts the bundle exists.
@MainActor
private struct ProjectKeyProducerFixture {
    let app: AppStoreHydrangeaFixture
    let node: HydrangeaNode
    let service: HydrangeaService
    let root: URL
    let projectUUID: UUID
    let deviceID: String
    private let projectInput: HydrangeaService.ProjectInput

    var store: AppStore { app.store }

    /// `enroll: false` leaves the project registered but its key unenrolled, so the first bundle
    /// this Mac ever holds can be created later — on a live connection — which is the only way to
    /// observe the enrollment trigger rather than the connect-time manifest leg.
    static func make(
        deviceID: String = keyProducerDeviceID, label: String = "Key producer", enroll: Bool = true
    ) async throws -> ProjectKeyProducerFixture {
        let app = try await AppStoreHydrangeaFixture()
        app.store.syncHostName = label
        // The bundle stamps itself `syncHostID ?? syncHostName`, and the runner merge requires that
        // to equal the authenticated sender — so on a wired mesh this must be the Mac's real
        // `DeviceIdentity.hostID`, which is why it is a parameter rather than a constant.
        app.store.syncHostID = deviceID
        app.store.hydrangeaOwnerDeviceIDProvider.install(deviceID)
        let project = try #require(await app.store.addProject(
            name: "Key producer", rootPath: app.repo.root, defaultBranch: "main"))
        let node = app.store.hydrangeaNodeForStart(additionalListeners: [])
        // `credentialTombstones()` — and with it every proactive push — is nil until the node's
        // credential-tombstone table is prepared and verified.
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))

        let root = try projectKeyTestDirectory("projectkey-producer-store")
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { deviceID })
        // The fixture repo has a bare `origin`, and the ship default admits only remote-less
        // projects — so widen the policy rather than strand the capture.
        service.projectContentPolicy = .allEnrolledProjects
        // Installed *before* the first capture: enrolment is recorded by `custodyKeyEnsured`, and
        // an inventory bound afterwards would miss the only event this project ever emits.
        service.installProjectKeyInventory(HydrangeaProjectKeyProducerInventory(root: root))

        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install(deviceID)
        var factory = HydrangeaDurabilityRuntimeFactory { _, _, _ in service }
        factory.projectMutationFence = await node.projectMutationFence
        let box = await node.durabilityRuntimeBox
        try await box.installIfNeeded(
            factory: factory, root: root, escrow: .none, ownerDeviceID: owner)
        await box.startProducing()
        app.store.hydrangeaDurabilityPort = node.durabilityPort

        let fixture = ProjectKeyProducerFixture(
            app: app, node: node, service: service, root: root,
            projectUUID: UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
            deviceID: deviceID,
            projectInput: HydrangeaService.ProjectInput(
                uuid: UUID(uuidString: project.id.rawValue)
                    ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
                displayName: project.name, rootPath: project.rootPath,
                defaultBranch: project.defaultBranch.value))
        if enroll { try await fixture.enrollNow() }
        return fixture
    }

    /// Capture the project, which is what enrols generation 1 of its key.
    func enrollNow() async throws {
        await service.tick(sessions: [], projects: [projectInput], now: keyTick)
        // Loud on a fixture regression: with no bundle the authorization cases below would all
        // pass vacuously, and the trigger cases would have nothing to push.
        _ = try #require(await service.projectKeyBundle(producerDeviceID: deviceID))
    }

    /// Teach this Mac a peer's sealing key the only way production ever teaches it: from that
    /// peer's own `credentialManifest`.
    func learn(_ sealingPublicKey: Data, from peerDeviceID: String) async {
        await store.receiveCredentialManifest(
            CredentialManifest(sealingPublicKey: sealingPublicKey), from: peerDeviceID)
    }

    /// One authenticated `credentialNeeded`, answered through the real delegate.
    ///
    /// The need names only the project-key kind on purpose: `missingKinds()` would put this
    /// machine's real Claude login, GitHub token and API-key environment on the list, and
    /// `CredentialProvider.plaintext` would then read them.
    func seal(
        to sealingPublicKey: Data, requestedBy peerDeviceID: String, kind: PeerKind
    ) async -> SealedCredentialEnvelope? {
        await store.sealCredentials(
            for: WireCredentialNeed(
                kinds: [.hydrangeaProjectKeyBundle], sealingPublicKey: sealingPublicKey),
            requestedBy: peerDeviceID, kind: kind, tombstones: [])
    }

    func cleanup() {
        app.cleanup()
        try? FileManager.default.removeItem(at: root)
    }
}

/// Who may be sealed a Hydrangea project-key bundle, decided from what this Mac knows rather than
/// from what the need claims (slice-4 §3.3 — security finding B1).
///
/// Before this, the reactive `credentialNeeded` path sealed every kind a need named to whatever
/// public key that need carried. Any peer that could reach an authenticated connection — a sibling
/// Mac, a phone, a device unpaired a moment ago — could therefore ask for the project-key bundle
/// sealed to a key it chose, and be handed every project key this Mac produces. Each case below
/// makes exactly that request through the real `AppStore` delegate, against a Mac that genuinely
/// holds a bundle, so a refusal here is a refusal of something real.
@MainActor
@Suite(
    "Hydrangea project-key seal authorization", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaProjectKeySealAuthorizationTests {
    /// The recipient class matrix. Only an exact `.cloud` peer may be sealed to; `.mac` is a
    /// *producer* in this protocol and never a recipient, a phone has no use for project content
    /// at all, and a device this Mac has no pairing for cannot be judged and so cannot be served.
    @Test("Only a paired, exact-.cloud requester draws the project-key bundle")
    func onlyAPairedCloudRunnerIsSealedTheProjectKeyBundle() async throws {
        let producer = try await ProjectKeyProducerFixture.make()
        defer { producer.cleanup() }

        let runner = projectKeyRecipientKeypair()
        let sibling = projectKeyRecipientKeypair()
        let phone = projectKeyRecipientKeypair()
        let stranger = projectKeyRecipientKeypair()
        // Every one of them gets as far as a real manifest exchange: the refusals below are about
        // *who* is asking, not about a key this Mac never learned.
        await producer.learn(runner.public, from: keyRunnerDeviceID)
        await producer.learn(sibling.public, from: keySiblingMacDeviceID)
        await producer.learn(phone.public, from: keyPhoneDeviceID)
        await producer.learn(stranger.public, from: keyStrangerDeviceID)
        producer.store.pairedDevices = [
            PairedDevice(
                deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
                pairedAt: keyTick, lastSeenAt: keyTick, kind: .cloud),
            PairedDevice(
                deviceID: keySiblingMacDeviceID, label: "Other Mac", staticPublicKey: Data(),
                pairedAt: keyTick, lastSeenAt: keyTick, kind: .mac),
            PairedDevice(
                deviceID: keyPhoneDeviceID, label: "Phone", staticPublicKey: Data(),
                pairedAt: keyTick, lastSeenAt: keyTick, kind: .iphone),
        ]

        // Positive control, and the only one: a paired runner asking to be sealed to the key it
        // advertised gets a bundle it can actually open.
        let envelope = try #require(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud))
        let record = try #require(
            envelope.records.first { $0.kind == .hydrangeaProjectKeyBundle })
        let opened = try record.box.open(
            with: runner.private, additionalData: record.additionalData)
        let bundle = try HydrangeaProjectKeyBundle.decode(opened)
        #expect(bundle.producerDeviceID == producer.deviceID)
        #expect(bundle.projects.contains { $0.projectUUID == producer.projectUUID })

        // A sibling Mac recovers project keys from synchronizable iCloud Keychain; handing it a
        // second copy over the mesh is both unnecessary and a second place to steal them from.
        #expect(await producer.seal(
            to: sibling.public, requestedBy: keySiblingMacDeviceID, kind: .mac) == nil)
        // A phone is not a `canOwnSessions` peer at all.
        #expect(await producer.seal(
            to: phone.public, requestedBy: keyPhoneDeviceID, kind: .iphone) == nil)
        // Unpaired: the connection authenticated, but this Mac holds no pin for it, so it has no
        // fact of its own to authorize against and must not substitute the peer's self-declaration.
        #expect(await producer.seal(
            to: stranger.public, requestedBy: keyStrangerDeviceID, kind: .cloud) == nil)
        // And the identity-free overload — the arm a transport that cannot attribute the need
        // falls back to — never seals the restricted kind for anyone.
        #expect(await producer.store.sealCredentials(
            for: WireCredentialNeed(
                kinds: [.hydrangeaProjectKeyBundle], sealingPublicKey: runner.public),
            tombstones: []) == nil)
    }

    /// The key-binding matrix. Being the right *class* of peer is only half of it: the key the
    /// material is sealed to must be the one this Mac learned from that peer's own manifest, so a
    /// request that names a key of its own choosing buys nothing even from a paired runner. That
    /// mismatch is precisely the "seal it to me instead" exfiltration.
    @Test("The sealing key must be the one this Mac learned for that authenticated peer")
    func theSealingKeyMustMatchTheKeyLearnedForThatPeer() async throws {
        let producer = try await ProjectKeyProducerFixture.make()
        defer { producer.cleanup() }

        let runner = projectKeyRecipientKeypair()
        let attacker = projectKeyRecipientKeypair()
        producer.store.pairedDevices = [PairedDevice(
            deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .cloud)]

        // Nothing learned yet: fail closed. A first-use-wins fallback here would let whoever spoke
        // first define the recipient key for every bundle after it.
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)

        await producer.learn(runner.public, from: keyRunnerDeviceID)
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) != nil)

        // The paired runner's own connection, asking for the bundle under a key it chose.
        #expect(await producer.seal(
            to: attacker.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
        // A key of the right length but the wrong bytes, and a key of the wrong length: both are
        // "not the learned key", and neither is allowed to be close enough.
        #expect(await producer.seal(
            to: Data(repeating: 0xA5, count: 32),
            requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
        #expect(await producer.seal(
            to: Data(), requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)

        // Stale pairing, both directions. The kind comes from the transport's pin, and the pin is
        // re-read here; a device whose pinned kind and authenticated kind disagree is a pairing
        // that moved under a live session, which authorizes nothing either way.
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .mac) == nil)
        producer.store.pairedDevices = [PairedDevice(
            deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .mac)]
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)

        // Unpaired mid-session: the learned key survives in the manifest table, the authorization
        // does not.
        producer.store.pairedDevices = []
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
    }

    @Test("A revoke crossing producer export discards the reactive seal and schedules retry")
    func revokeInvalidatesAnInFlightReactiveProjectKeySeal() async throws {
        let producer = try await ProjectKeyProducerFixture.make()
        defer { producer.cleanup() }
        let runner = projectKeyRecipientKeypair()
        producer.store.pairedDevices = [PairedDevice(
            deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .cloud)]
        await producer.learn(runner.public, from: keyRunnerDeviceID)

        let barrier = ProjectKeyExportTestBarrier()
        producer.store.projectKeyExportDidFinishForTesting = { await barrier.pause() }
        let sealing = Task { @MainActor in
            await producer.seal(
                to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud)
        }
        await barrier.waitUntilReached()

        await producer.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: keyTick.addingTimeInterval(120),
                originDeviceID: "legacy-revoker")],
            from: "legacy-revoker")
        await barrier.release()

        #expect(await sealing.value == nil)
        #expect(producer.store.projectKeyDistributionRetryRequiredForTesting)
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
    }
}

/// The proactive push, over a real socket, on a live connection (slice-4 §3.3 — security finding
/// B3, plus the Proposal A consequence the reviewer asked to see proven).
///
/// Two facts are under test here and neither can be seen without a wired mesh, because
/// `syncManagedCredentialsToPeers` is reached only through a connected `SyncHost`:
///
/// 1. The push is *openable*. A runner advertises its **vault's** sealing key, so a Mac that sealed
///    to anything else produced ciphertext no runner could ever open. Before this slice that is
///    exactly what happened, and the restart end-to-end test missed it by calling `sealCredentials`
///    with a caller-chosen key rather than letting the mesh choose one.
/// 2. The push actually *fires*. `scheduleManagedCredentialSync` had no callers at all, so every
///    inventory advance after the first connect — enrolment, an escrow recovery, a rotation, a
///    revoke — sat on the producing Mac until somebody reconnected the runner by hand.
@MainActor
@Suite(
    "Hydrangea project-key push triggers", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaProjectKeyPushTriggerTests {
    @Test("A cold manifest can acknowledge only this Mac's produced revision range")
    func coldProjectKeyAcknowledgementsCannotJumpTheProducerClock() async throws {
        let producer = try await ProjectKeyProducerFixture.make()
        defer { producer.cleanup() }
        let bundle = try #require(await producer.service.projectKeyBundle(
            producerDeviceID: producer.deviceID))
        let runner = "cold-cloud-runner"

        await producer.store.receiveCredentialManifest(
            CredentialManifest(landedProjectKeyRevisions: [
                producer.deviceID: UInt64.max,
            ]),
            from: runner)
        #expect(producer.store.projectKeyDeliveryState(for: runner)
            == AppStore.ProjectKeyDeliveryMemo(pending: nil, acked: nil))
        #expect(producer.store.projectKeyBundleNeedsPush(
            to: runner, revision: bundle.producerRevision))

        await producer.store.receiveCredentialManifest(
            CredentialManifest(landedProjectKeyRevisions: [
                producer.deviceID: bundle.producerRevision,
            ]),
            from: runner)
        #expect(producer.store.projectKeyDeliveryState(for: runner)
            == AppStore.ProjectKeyDeliveryMemo(
                pending: nil, acked: bundle.producerRevision))
        #expect(!producer.store.projectKeyBundleNeedsPush(
            to: runner, revision: bundle.producerRevision))

        let newer = bundle.producerRevision + 1
        producer.store.markProjectKeyBundlePending(to: runner, revision: newer)
        await producer.store.receiveCredentialManifest(
            CredentialManifest(landedProjectKeyRevisions: [
                producer.deviceID: bundle.producerRevision,
            ]),
            from: runner)
        #expect(producer.store.projectKeyDeliveryState(for: runner)
            == AppStore.ProjectKeyDeliveryMemo(
                pending: nil, acked: bundle.producerRevision))
        #expect(producer.store.projectKeyBundleNeedsPush(to: runner, revision: newer))
    }

    @Test("Only an authenticated per-producer manifest revision acknowledges a push")
    func projectKeyPushWatermarkRequiresTheExactProducerRevision() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let producer = "mac-producer"
        let runner = "cloud-runner"
        fixture.store.syncHostID = producer

        fixture.store.markProjectKeyBundlePending(to: runner, revision: 7)
        await fixture.store.receiveCredentialManifest(
            CredentialManifest(landedProjectKeyRevisions: [producer: 7]), from: runner)
        #expect(fixture.store.projectKeyDeliveryState(for: runner)
            == AppStore.ProjectKeyDeliveryMemo(pending: nil, acked: 7))
        #expect(!fixture.store.projectKeyBundleNeedsPush(to: runner, revision: 7))

        // A newer push is pending. Reconnecting with only the older durable revision clears the
        // pending delivery but cannot satisfy it, so the next sync must push revision 8 again.
        fixture.store.markProjectKeyBundlePending(to: runner, revision: 8)
        await fixture.store.receiveCredentialManifest(
            CredentialManifest(landedProjectKeyRevisions: [producer: 7]), from: runner)
        #expect(fixture.store.projectKeyDeliveryState(for: runner)
            == AppStore.ProjectKeyDeliveryMemo(pending: nil, acked: 7))
        #expect(fixture.store.projectKeyBundleNeedsPush(to: runner, revision: 8))

        // Neither the aggregate descriptor nor a different producer's much newer clock can ack
        // this producer. Omitting our entry also reports that the runner lost our landed state.
        fixture.store.markProjectKeyBundlePending(to: runner, revision: 8)
        await fixture.store.receiveCredentialManifest(
            CredentialManifest(
                records: [CredentialRecordDescriptor(
                    kind: .hydrangeaProjectKeyBundle,
                    updatedAt: Date.distantFuture,
                    provenanceDeviceID: runner)],
                landedProjectKeyRevisions: ["some-other-mac": 999]),
            from: runner)
        #expect(fixture.store.projectKeyDeliveryState(for: runner)
            == AppStore.ProjectKeyDeliveryMemo(pending: nil, acked: nil))
        #expect(fixture.store.projectKeyBundleNeedsPush(to: runner, revision: 8))
    }

    @Test("Every durable inventory advance reaches a connected runner by itself")
    func everyInventoryAdvancePushesToAConnectedRunner() async throws {
        // Managed Git is not configured in a test process, so the push below carries the
        // project-key record and nothing else — asserted rather than assumed, because a machine
        // that *did* hold one would quietly widen what these cases seal.
        #expect(GitCredentialBundle.capture() == nil)

        let macIdentity = DeviceIdentity()
        let runnerIdentity = DeviceIdentity()

        // MARK: The producing Mac — real project, real durability, no key enrolled yet.

        let producer = try await ProjectKeyProducerFixture.make(
            deviceID: macIdentity.hostID, label: "Producer", enroll: false)
        defer { producer.cleanup() }
        producer.store.pairedDevices = [PairedDevice(
            deviceID: runnerIdentity.hostID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .cloud)]

        // MARK: The runner — a real vault and a recover-only durability seam over it.

        let runner = try await AppStoreHydrangeaFixture()
        defer { runner.cleanup() }
        let runnerHome = try projectKeyTestDirectory("projectkey-runner-home")
        defer { try? FileManager.default.removeItem(at: runnerHome) }
        // A throwaway keypair rather than `loadOrCreate`: minting through the loader would write
        // into this machine's real secret store.
        let vault = RunnerCredentialVault(
            home: runnerHome,
            sealingKeyBytes: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        runner.store.runnerCredentialVault = vault
        runner.store.syncHostName = "Cloud runner"
        runner.store.syncHostID = runnerIdentity.hostID
        runner.store.meshSelfKind = .cloud
        runner.store.hydrangeaOwnerDeviceIDProvider.install(runnerIdentity.hostID)
        // Producer authority is re-read off this roster on every landing, so the Mac has to be
        // pinned here as an exact `.mac` for anything it pushes to merge at all.
        runner.store.pairedDevices = [PairedDevice(
            deviceID: macIdentity.hostID, label: "Producer", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .mac)]

        let runnerNode = runner.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await runnerNode.persistenceCoordinator
            .prepareAndRequireVerified(.serverPrerequisites))
        let runnerRoot = try projectKeyTestDirectory("projectkey-runner-store")
        defer { try? FileManager.default.removeItem(at: runnerRoot) }
        let runnerOwner = HydrangeaOwnerDeviceIDProvider()
        runnerOwner.install(runnerIdentity.hostID)
        let runnerBox = await runnerNode.durabilityRuntimeBox
        try await runnerBox.installIfNeeded(
            factory: .live, root: runnerRoot,
            escrow: .runner(recoverGeneration: vault.custodyRecoveryGeneration),
            ownerDeviceID: runnerOwner)
        // `.runner` is a production seam and therefore starts latched. This socket fixture
        // installs the runtime directly instead of going through `startSyncServer`, so exercise
        // the same AppStore reconstruction/release point before a push can use custody.
        #expect(await runner.store.retryProjectKeyQuarantineAtStartup())

        // MARK: The socket. The Mac hosts (a push is a `HostMsg`); the runner dials.

        let macPairings = InMemoryPairedDeviceStore()
        // Control scope on both ends: `deliverCredentialUpdate` and the `credentialManifest` client
        // arm both require at least `.approve`, so a lesser pin would make this pass for the wrong
        // reason — or rather, fail for one.
        await macPairings.upsert(PairedDevice(
            deviceID: runnerIdentity.hostID, label: "Cloud runner",
            staticPublicKey: runnerIdentity.staticPublicKey, scope: .control,
            pairedAt: keyTick, kind: .cloud, capabilities: .hostAndAgents))
        let host = SyncHost(
            identity: macIdentity, bridge: producer.store, store: macPairings)
        let listener = ManualListener()
        try await host.start(listener: listener)
        producer.store.syncHost = host

        let runnerPairings = InMemoryPairedDeviceStore()
        await runnerPairings.upsert(PairedDevice(
            deviceID: macIdentity.hostID, label: "Producer",
            staticPublicKey: macIdentity.staticPublicKey, scope: .control,
            pairedAt: keyTick, kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "producer.local:41000")))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "producer.local", to: listener)
        let client = PeerClient(
            identity: runnerIdentity, store: runnerPairings, dialer: dialer,
            config: PeerClient.Config(
                deviceID: runnerIdentity.hostID, deviceLabel: "Cloud runner", selfKind: .cloud,
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        // Exactly what `HydrangeaClientLifecycle.installClientHandlers` installs, minus the
        // generation plumbing: the manifest a runner advertises is its vault's key, and a pushed
        // update is landed by the *authenticated* arm, which is the only one that can merge a
        // producer-restricted record.
        await client.setCredentialHandlers(
            manifest: { await runner.store.credentialManifest(tombstones: []) },
            seal: { need in await runner.store.sealCredentials(for: need, tombstones: []) },
            landUpdate: { envelope in
                _ = await runner.store.landCredentialUpdate(envelope, tombstones: []) })
        await client.setAuthenticatedCredentialUpdateHandler { envelope, deviceID, kind in
            _ = await runner.store.landCredentialUpdate(
                envelope, from: deviceID, kind: kind, tombstones: [])
        }
        _ = await client.start()
        _ = await poll { (await client.presences()).filter(\.connected) }

        // MARK: Trigger 1 — enrolment, on a connection that has been up the whole time.
        //
        // Nothing has been pushed yet: the connect leg ran with no bundle to offer. So the only
        // thing that can put a key on this runner now is the inventory observer the manifest leg
        // armed — which also makes this the proof that the manifest leg ran at all.
        #expect(vault.projectKeyGenerations().isEmpty)
        try await producer.enrollNow()
        let projectUUID = producer.projectUUID
        let generation1 = HydrangeaDecryptableProjectKey(
            projectUUID: projectUUID, generation: 1)
        #expect(await hydrangeaEventually(timeout: .seconds(10)) {
            vault.projectKeyGenerations() == [generation1]
        })
        let firstBundle = try #require(await producer.service.projectKeyBundle(
            producerDeviceID: macIdentity.hostID))
        #expect(await hydrangeaEventually(timeout: .seconds(10)) {
            let delivery = await producer.store.projectKeyDeliveryState(for: runnerIdentity.hostID)
            return delivery?.pending == nil
                && delivery?.acked == firstBundle.producerRevision
        })

        // The ciphertext the mesh chose the recipient key for is ciphertext the vault can open, and
        // the key reaches the runtime through custody — not merely the aggregate file.
        let recovered = await runnerBox.withRuntime { runtime in
            await runtime.hydrangeaService?.custody.key(for: projectUUID, generation: 1)
        }.flatMap { $0 }
        #expect(recovered != nil)

        // MARK: Trigger 2 — an *actual* escrow recovery.

        let escrow = ProjectKeyEscrowDouble()
        producer.service.custody.bindGenerationAware(
            escrow: nil, recover: { _, generation in escrow.key(generation) })
        escrow.put(2, HydrangeaCrypto.ProjectKey.random())
        #expect(producer.service.custody.key(for: projectUUID, generation: 2) != nil)
        let generation2 = HydrangeaDecryptableProjectKey(
            projectUUID: projectUUID, generation: 2)
        #expect(await hydrangeaEventually(timeout: .seconds(10)) {
            vault.projectKeyGenerations() == [generation1, generation2]
        })

        // MARK: Trigger 3 — rotation provisioning (§5.2's "provision, then activate, then revoke").

        let generation3Key = HydrangeaCrypto.ProjectKey.random()
        escrow.put(3, generation3Key)
        #expect(await producer.service.provisionRotatedProjectKey(
            projectUUID: projectUUID, generation: 3, key: generation3Key))
        let generation3 = HydrangeaDecryptableProjectKey(
            projectUUID: projectUUID, generation: 3)
        #expect(await hydrangeaEventually(timeout: .seconds(10)) {
            vault.projectKeyGenerations() == [generation1, generation2, generation3]
        })

        // MARK: Trigger 4 — activation. The generations do not change, so the stamp is the oracle.

        let runnerID = runnerIdentity.hostID
        let beforeActivation = vault.projectKeyDescriptor(deviceID: runnerID)?.updatedAt
            ?? .distantPast
        #expect(await producer.service.activateProjectKeyGeneration(
            projectUUID: projectUUID, generation: 3))
        #expect(await hydrangeaEventually(timeout: .seconds(10)) {
            guard let now = vault.projectKeyDescriptor(deviceID: runnerID)?.updatedAt
            else { return false }
            return now > beforeActivation
        })

        // MARK: Trigger 5 — revoke. The runner loses the cut generations without being touched.

        #expect(await producer.store.revokeHydrangeaProjectKeys(
            projectUUID: projectUUID, throughGeneration: 2))
        #expect(await hydrangeaEventually(timeout: .seconds(10)) {
            vault.projectKeyGenerations() == [generation3]
        })
        let finalBundle = try #require(await producer.service.projectKeyBundle(
            producerDeviceID: macIdentity.hostID))
        #expect(await hydrangeaEventually(timeout: .seconds(10)) {
            let delivery = await producer.store.projectKeyDeliveryState(for: runnerIdentity.hostID)
            return delivery?.pending == nil
                && delivery?.acked == finalBundle.producerRevision
        })
        // The revoke went all the way through the landing half: the cut generations are gone from
        // custody too, not merely from the aggregate the vault keeps.
        let purged = await runnerBox.withRuntime { runtime in
            await runtime.hydrangeaService?.custody.key(for: projectUUID, generation: 1)
        }.flatMap { $0 }
        #expect(purged == nil)

        await client.stop()
        await host.stop()

        await runnerNode.cancelDispatchScheduling()
        await producer.node.cancelDispatchScheduling()
    }
}

/// The other half of making the runner's `credentialUpdate` landing vault-aware: the kinds that
/// were already arriving that way must keep arriving.
///
/// A runner advertises its *vault's* sealing key, so everything pushed to it is sealed to the
/// vault — which `CredentialProvider.landUpdate` cannot open. Routing the push through the vault is
/// what makes the project-key record land at all; these cases are the regression guard that it did
/// not cost the ordinary rotations their delivery.
@MainActor
@Suite(
    "Runner credential update landing", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct RunnerCredentialUpdateLandingTests {
    /// Seal `plaintext` to a vault the way a producing Mac's push seals it.
    private func pushed(
        _ kind: CredentialKind, _ plaintext: Data, to vault: RunnerCredentialVault,
        at updatedAt: Date
    ) throws -> SealedCredentialEnvelope {
        let stub = SealedCredentialRecord(
            kind: kind, updatedAt: updatedAt,
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            plaintext, to: vault.sealingPublicKey, additionalData: stub.additionalData)
        return SealedCredentialEnvelope(records: [
            SealedCredentialRecord(kind: kind, updatedAt: updatedAt, box: box)
        ])
    }

    private func runnerStore(
        _ fixture: AppStoreHydrangeaFixture, vault: RunnerCredentialVault
    ) {
        fixture.store.runnerCredentialVault = vault
        fixture.store.syncHostName = "Cloud runner"
        fixture.store.syncHostID = keyRunnerDeviceID
        fixture.store.meshSelfKind = .cloud
        fixture.store.pairedDevices = [PairedDevice(
            deviceID: keyProducerDeviceID, label: "Producer", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .mac)]
    }

    /// A file-backed kind, ungated: it lands under the vault's own HOME and touches nothing
    /// process-wide, so it runs everywhere the suite does.
    @Test("A pushed file-backed credential still lands on a runner")
    func pushedFileCredentialLandsThroughTheAuthenticatedArm() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let home = try projectKeyTestDirectory("runner-landing-home")
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = RunnerCredentialVault(
            home: home,
            sealingKeyBytes: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        runnerStore(fixture, vault: vault)

        let payload = Data(#"{"tokens":{"access_token":"rotated"}}"#.utf8)
        let envelope = try pushed(.codexAuth, payload, to: vault, at: keyTick)
        let result = await fixture.store.landCredentialUpdate(
            envelope, from: keyProducerDeviceID, kind: .mac, tombstones: [])
        #expect(result.landedKinds == [.codexAuth])
        let landed = try Data(contentsOf: home.appendingPathComponent(".codex/auth.json"))
        #expect(landed == payload)

        // The identity-free overload cannot open a box sealed to the vault, which is exactly why
        // the authenticated one had to become vault-aware.
        #expect(await fixture.store.landCredentialUpdate(
            envelope, tombstones: []).landedKinds.isEmpty)
    }

    /// Managed Git rotation, the delivery this change had to not break. Opt-in for the same reason
    /// as the landings at the top of this file: applying writes the real `GitHubCredentialStore`,
    /// which on a Mac is the developer's own Keychain.
    @Test(.enabled(if: writesCredentialStore))
    func pushedGitCredentialRotationStillReachesARunner() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let home = try projectKeyTestDirectory("runner-git-landing-home")
        defer {
            try? FileManager.default.removeItem(at: home)
            GitCredentialBundle.clearLocal()
        }
        GitCredentialBundle.clearLocal()
        let vault = RunnerCredentialVault(
            home: home,
            sealingKeyBytes: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        runnerStore(fixture, vault: vault)

        let rotated = GitCredentialBundle(
            authMode: GitHubAuthMode.managed.rawValue, token: "ghp_rotated",
            managedPrivateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nr\n-----END OPENSSH PRIVATE KEY-----",
            managedPublicKey: "ssh-ed25519 AAAA nucleic-rotated", signCommits: true,
            ghForceSSH: true, gitForceSSH: true, availableInSandbox: true,
            sshConfig: "Host github.com\n  Port 443", commitName: "Rotated",
            commitEmail: "n@x.dev", updatedAt: Date())
        let envelope = try pushed(
            .gitCredentialBundle, rotated.encoded(), to: vault, at: Date())
        let result = await fixture.store.landCredentialUpdate(
            envelope, from: keyProducerDeviceID, kind: .mac, tombstones: [])
        #expect(result.landedKinds == [.gitCredentialBundle])
        #expect(GitHubCredentialSettings.managedCommitName == "Rotated")
    }
}
