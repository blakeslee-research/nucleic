import Foundation
import Testing

@testable import NucleicCore

/// Gate for the cases that apply a bundle: applying writes the process-wide credential store (the
/// developer's own Keychain on a Mac) and clearing up deletes those items, so they run only with
/// `NUCLEIC_TEST_CREDENTIAL_STORE=1 swift test --filter GitCredentialBundleAdoptionTests` (same
/// opt-in as `ManagedGitSyncTests`). The rule table and the fingerprint run everywhere.
private let adoptionWritesCredentialStore =
    ProcessInfo.processInfo.environment["NUCLEIC_TEST_CREDENTIAL_STORE"] == "1"

/// S5 (hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §8): an inactive Mac adopts an active Managed
/// Git bundle whatever the stamps say, unless "Keep Managed Git off on this Mac" is set; a bundle
/// without a managed key never deletes one held here; two active Macs still converge newest-wins.
///
/// Serialized: the revision clock, auth mode and override live in the shared defaults domain.
@Suite("Git credential bundle adoption", .serialized)
struct GitCredentialBundleAdoptionTests {
    private static let privateKey =
        "-----BEGIN OPENSSH PRIVATE KEY-----\nk\n-----END OPENSSH PRIVATE KEY-----"
    private static let publicKey = "ssh-ed25519 AAAA nucleic-managed"
    private let older = Date(timeIntervalSince1970: 1_700_000_000)
    private let newer = Date(timeIntervalSince1970: 1_800_000_000)

    private func managedBundle(at stamp: Date?) -> GitCredentialBundle {
        GitCredentialBundle(
            authMode: GitHubAuthMode.managed.rawValue, token: "ghp_api",
            managedPrivateKey: Self.privateKey, managedPublicKey: Self.publicKey,
            signCommits: true, commitName: "Nucleic", updatedAt: stamp)
    }

    /// What a `.token` Mac's `capture()` builds: no managed private key (it only forwards one in
    /// `.managed` mode), possibly a different public key.
    private func tokenBundle(at stamp: Date?, publicKey: String? = nil) -> GitCredentialBundle {
        GitCredentialBundle(
            authMode: GitHubAuthMode.token.rawValue, token: "ghp_token",
            managedPublicKey: publicKey, updatedAt: stamp)
    }

    private func resetDevice() {
        GitCredentialBundle.clearLocal()
        UserDefaults.standard.removeObject(forKey: GitHubCredentialSettings.keepManagedGitOffKey)
    }

    // MARK: - The rule (runs everywhere)

    @Test func inactiveAdoptsAnActiveBundleRegardlessOfTimestamps() {
        for local in [nil, older, newer] as [Date?] {
            for incoming in [nil, older, newer] as [Date?] {
                #expect(
                    GitCredentialBundle.adoptionDecision(
                        localMode: .none, localUpdatedAt: local, keepOff: false,
                        incoming: managedBundle(at: incoming)) == .adoptInactive)
            }
        }
        // A locally-newer inactive Mac is exactly the stuck case: stamp-wise the bundle is stale.
        #expect(
            GitCredentialBundle.adoptionDecision(
                localMode: .none, localUpdatedAt: newer, keepOff: false,
                incoming: tokenBundle(at: older)) == .adoptInactive)
    }

    @Test func theOverrideBlocksAdoptionEvenForANewerBundle() {
        #expect(
            GitCredentialBundle.adoptionDecision(
                localMode: .none, localUpdatedAt: older, keepOff: true,
                incoming: managedBundle(at: newer)) == .declineKeepOff)
        // The override is only about an inactive Mac; an active one still follows newest-wins.
        #expect(
            GitCredentialBundle.adoptionDecision(
                localMode: .managed, localUpdatedAt: older, keepOff: true,
                incoming: managedBundle(at: newer)) == .adoptNewer)
    }

    @Test func activeMacsStillConvergeNewestWins() {
        for mode in [GitHubAuthMode.token, .ssh, .managed] {
            #expect(
                GitCredentialBundle.adoptionDecision(
                    localMode: mode, localUpdatedAt: older, keepOff: false,
                    incoming: managedBundle(at: newer)) == .adoptNewer)
            #expect(
                GitCredentialBundle.adoptionDecision(
                    localMode: mode, localUpdatedAt: newer, keepOff: false,
                    incoming: managedBundle(at: older)) == .declineStale)
            #expect(
                GitCredentialBundle.adoptionDecision(
                    localMode: mode, localUpdatedAt: older, keepOff: false,
                    incoming: managedBundle(at: older)) == .declineStale)  // a re-delivery
            #expect(
                GitCredentialBundle.adoptionDecision(
                    localMode: mode, localUpdatedAt: older, keepOff: false,
                    incoming: managedBundle(at: nil)) == .declineStale)  // pre-field bundle
        }
    }

    @Test func anUnusableIncomingBundleIsDeclinedOnEveryMac() {
        let noSecret = GitCredentialBundle(
            authMode: GitHubAuthMode.managed.rawValue, managedPublicKey: Self.publicKey,
            updatedAt: newer)
        let blankSecret = GitCredentialBundle(
            authMode: GitHubAuthMode.managed.rawValue, managedPrivateKey: " \n\t",
            managedPublicKey: Self.publicKey, updatedAt: newer)
        let unknownMode = GitCredentialBundle(authMode: "kerberos", token: "t", updatedAt: newer)
        let none = GitCredentialBundle(authMode: GitHubAuthMode.none.rawValue, token: "t", updatedAt: newer)
        for bundle in [noSecret, blankSecret, unknownMode, none] {
            // Neither the inactive rule nor newest-wins applies it, whatever the stamps or override.
            for mode in [GitHubAuthMode.none, .token, .ssh, .managed] {
                for keepOff in [false, true] {
                    for local in [nil, older, newer] as [Date?] {
                        #expect(
                            GitCredentialBundle.adoptionDecision(
                                localMode: mode, localUpdatedAt: local, keepOff: keepOff,
                                incoming: bundle) == .declineStale)
                    }
                }
            }
        }
    }

    @Test func aWhitespaceOnlySecretIsNotActive() {
        let blank = GitHubCredentialConfig(
            mode: .token, token: "  \n", sshPrivateKey: nil, sshPassphrase: nil, signCommits: false,
            ghForceSSH: false, gitForceSSH: false, sshConfig: nil, commitName: nil, commitEmail: nil)
        #expect(!blank.isActive)
    }

    @Test func aBundleWithoutAManagedKeyKeepsTheOneHeldHere() {
        let held = Self.privateKey
        #expect(GitCredentialBundle.keepsLocalManagedKey(
            incomingMode: .token, incomingPrivateKey: nil, localPrivateKey: held))
        #expect(GitCredentialBundle.keepsLocalManagedKey(
            incomingMode: .ssh, incomingPrivateKey: "", localPrivateKey: held))
        // Nothing to keep, or the bundle brings its own managed key (the mesh converges on it).
        #expect(!GitCredentialBundle.keepsLocalManagedKey(
            incomingMode: .token, incomingPrivateKey: nil, localPrivateKey: nil))
        #expect(!GitCredentialBundle.keepsLocalManagedKey(
            incomingMode: .managed, incomingPrivateKey: held, localPrivateKey: held))
        #expect(!GitCredentialBundle.keepsLocalManagedKey(
            incomingMode: .managed, incomingPrivateKey: nil, localPrivateKey: held))
    }

    // MARK: - Fingerprint (runs everywhere)

    /// Generated with `ssh-keygen -t ed25519 -N "" -C nucleic-managed`; `ssh-keygen -lf` printed
    /// `256 SHA256:yBbOX6sRIf4SKERbRGx9crAr25JgDbXAQMZbuTIdrY0 nucleic-managed (ED25519)`.
    @Test func fingerprintMatchesSSHKeygenForAnEd25519PublicKey() {
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE/OpJxewc3qPbUUY8oE31b6WHngwmXSsx23WEUxB/wk nucleic-managed"
        #expect(GitHubCredentialSettings.sshKeyFingerprint(ofPublicKey: line)
            == "SHA256:yBbOX6sRIf4SKERbRGx9crAr25JgDbXAQMZbuTIdrY0")
        // The comment is not part of the key.
        #expect(GitHubCredentialSettings.sshKeyFingerprint(
            ofPublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE/OpJxewc3qPbUUY8oE31b6WHngwmXSsx23WEUxB/wk")
            == "SHA256:yBbOX6sRIf4SKERbRGx9crAr25JgDbXAQMZbuTIdrY0")
        #expect(GitHubCredentialSettings.sshKeyFingerprint(ofPublicKey: "") == nil)
        #expect(GitHubCredentialSettings.sshKeyFingerprint(ofPublicKey: "ssh-ed25519") == nil)
        #expect(GitHubCredentialSettings.sshKeyFingerprint(ofPublicKey: "ssh-ed25519 !!!notbase64") == nil)
    }

    // MARK: - Landing on a real store (opt-in)

    @Test(.enabled(if: adoptionWritesCredentialStore))
    func anInactiveMacWithANewerStampAdoptsTheActiveBundle() {
        resetDevice()
        defer { resetDevice() }
        GitHubCredentialSettings.setManagedGitRevision(newer, fingerprint: "inactive")

        #expect(GitHubCredentialSettings.authMode == .none)
        #expect(managedBundle(at: older).applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .managed)
        #expect(GitHubCredentialStore.loadManagedPrivateKey()?.contains("PRIVATE KEY") == true)
        // The sender's stamp is recorded, so the Macs agree and nothing bounces back...
        #expect(GitHubCredentialSettings.managedGitUpdatedAt == older)
        #expect(!GitHubCredentialSettings.markManagedGitChangedIfContentDiffers())
        // ...and a re-delivery of the same revision is now a plain newest-wins decline.
        #expect(!managedBundle(at: older).applyIfNewer())
    }

    @Test(.enabled(if: adoptionWritesCredentialStore))
    func theOverrideKeepsAnInactiveMacOff() {
        resetDevice()
        defer { resetDevice() }
        UserDefaults.standard.set(true, forKey: GitHubCredentialSettings.keepManagedGitOffKey)

        #expect(!managedBundle(at: newer).applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .none)
        #expect(GitHubCredentialStore.loadManagedPrivateKey() == nil)
        #expect(GitHubCredentialSettings.keepManagedGitOff)  // landing never touches the override

        // Clearing the override lets the very next delivery land.
        UserDefaults.standard.removeObject(forKey: GitHubCredentialSettings.keepManagedGitOffKey)
        #expect(managedBundle(at: newer).applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .managed)
    }

    @Test(.enabled(if: adoptionWritesCredentialStore))
    func aTokenBundleSwitchesModeButKeepsTheManagedKey() {
        resetDevice()
        defer { resetDevice() }
        #expect(managedBundle(at: older).applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .managed)

        // Another Mac switched to token mode (and has a different managed public key of its own).
        #expect(tokenBundle(at: newer, publicKey: "ssh-ed25519 BBBB other").applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .token)
        #expect(GitHubCredentialStore.loadToken() == "ghp_token")
        #expect(GitHubCredentialStore.loadManagedPrivateKey() == Self.privateKey)
        // The public half stays the one that matches the private half held here.
        #expect(GitHubCredentialSettings.managedPublicKey == Self.publicKey)
        // Nothing outside managed mode forwards or uses the preserved private key.
        #expect(GitCredentialBundle.capture(stamped: false)?.managedPrivateKey == nil)
        #expect(GitHubCredentialConfig.current().sshPrivateKey == nil)

        // Returning to managed mode needs no new key.
        let returned = GitCredentialBundle(
            authMode: GitHubAuthMode.managed.rawValue, token: "ghp_api",
            managedPrivateKey: Self.privateKey, managedPublicKey: Self.publicKey,
            updatedAt: newer.addingTimeInterval(60))
        #expect(returned.applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .managed)
        #expect(GitHubCredentialStore.loadManagedPrivateKey() == Self.privateKey)
    }

    @Test(.enabled(if: adoptionWritesCredentialStore))
    func twoActiveMacsKeepNewestWins() {
        resetDevice()
        defer { resetDevice() }
        #expect(managedBundle(at: newer).applyIfNewer())

        // An older or identical revision from the other active Mac is declined and changes nothing.
        let olderToken = tokenBundle(at: older)
        #expect(!olderToken.applyIfNewer())
        #expect(!tokenBundle(at: newer).applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .managed)
        #expect(GitHubCredentialSettings.managedGitUpdatedAt == newer)
        // A strictly newer one lands.
        #expect(tokenBundle(at: newer.addingTimeInterval(1)).applyIfNewer())
        #expect(GitHubCredentialSettings.authMode == .token)
    }
}
