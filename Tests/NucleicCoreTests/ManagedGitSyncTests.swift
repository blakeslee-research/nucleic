import Foundation
import Testing
import NucleicProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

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
}
