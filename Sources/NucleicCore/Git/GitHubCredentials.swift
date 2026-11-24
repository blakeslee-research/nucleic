import Foundation
import HydrangeaCore
import HydrangeaMesh

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// os.Logger on Darwin; the stderr shim in LinuxSupport.swift elsewhere.
#if canImport(os)
import os
#endif

/// Managed Git credential tracing (category "gitcred"). Notably logs when a Nucleic-managed key is
/// configured but can't sign a host commit, so the commit is left deliberately UNSIGNED rather than
/// signed with the host's own key — the case that otherwise looks like "autoship used the host key".
let gitCredentialLog = Logger(subsystem: "com.nucleic", category: "gitcred")

// MARK: - Managed Git credentials
//
// An app-level choice of how Nucleic's `git` / `gh` reach GitHub: nothing, an HTTPS personal
// access token, a user-supplied SSH key (optionally passphrase-protected, and optionally used to
// sign commits too), or a Nucleic-owned SSH key Nucleic generates and never reveals. This one
// credential serves two consumers: Nucleic's own *host-side* git (cloning a project, pushing a
// branch, opening a PR — see `provisionHost`), pinned so the host never falls back to the user's
// personal `~/.ssh` keys; and, when "Make available in sandbox" is on (always for Nucleic Control,
// whose shared container has no other way out), a sandboxed session's git/gh. The *mode* and the
// flags live in `UserDefaults`; the actual secrets (token, private key, passphrase) live in the
// Nucleic-owned secret store, never in defaults and never on a command line.
//
// Sandbox provisioning is host-side, like the session home's other seeding (no Claude login is
// exported any more; the container's proxy holds it): the
// secret files are written into the session's bind-mounted claude-home (0600), and the
// container's git/ssh are pointed at them via environment variables. Nothing is `container
// exec`'d in; the files refresh each turn, so changing the secret takes effect on the next
// turn without recreating the container.

/// How Nucleic authenticates to GitHub. App-level — one credential for host git and sandboxes.
public enum GitHubAuthMode: String, Sendable, Codable, CaseIterable, Identifiable {
    /// No credentials injected — git/gh reach only public repos (today's behavior).
    case none
    /// An HTTPS personal access token, injected as a git credential for github.com and as
    /// `GITHUB_TOKEN`/`GH_TOKEN` for the `gh` CLI.
    case token
    /// A user-supplied SSH private key, injected at a known path with `GIT_SSH_COMMAND` pointed at
    /// it. May be passphrase-protected (the passphrase is unlocked non-interactively via askpass).
    case ssh
    /// An SSH key Nucleic generates and owns: the private half lives only in Nucleic’s secret store and
    /// is never shown to the user (only the public key can be exported). Provisioned exactly like
    /// `.ssh` — same `GIT_SSH_COMMAND` / signing — but with no passphrase, since Nucleic mints it.
    case managed

    public var id: String { rawValue }
}

/// App-wide GitHub-credential preferences persisted in `UserDefaults`. Keys (and the
/// Keychain accounts) live here so `NucleicCore` and the SwiftUI settings layer agree on
/// them. The secrets themselves are in `GitHubCredentialStore` (Keychain).
public enum GitHubCredentialSettings {
    /// Selected `GitHubAuthMode` (raw value). Absent/invalid → `.none`.
    public static let authModeKey = "nucleic.github.authMode"
    /// Whether to SSH-sign commits with the configured SSH key. Only meaningful in `.ssh` mode — a
    /// `.managed` key is Nucleic's own identity and always signs (see `GitHubCredentialConfig.signsCommits`).
    public static let signCommitsKey = "nucleic.github.signCommitsSSH"
    /// Force the `gh` CLI to use SSH for git operations (`gh config set git_protocol ssh`). Only
    /// meaningful in `.ssh` mode (it needs the injected key). Off by default.
    public static let ghForceSSHKey = "nucleic.github.ghForceSSH"
    /// Restrict `git` to SSH for github.com — rewrite `https://github.com/` remotes to SSH so even
    /// an HTTPS remote pushes/fetches over the injected key. Only meaningful in `.ssh`/`.managed`
    /// mode. Off by default.
    public static let gitForceSSHKey = "nucleic.github.gitForceSSH"
    /// The OpenSSH public key for the Nucleic-managed SSH key (`.managed` mode). Public, so it lives
    /// in `UserDefaults` for the UI to display/export; the matching private key is in the Keychain
    /// (`GitHubCredentialStore.managedPrivateKey`). Empty/absent → no managed key has been generated.
    public static let managedPublicKeyKey = "nucleic.github.managedPublicKey"
    /// Legacy key for "provision the Managed Git credential into sandboxes too". No longer a user
    /// choice — see ``availableInSandbox``, which is now unconditionally `true`. Kept so a device
    /// carrying the old preference (possibly set to `false`) still round-trips through
    /// ``GitCredentialBundle`` without a decode break; nothing reads it back for behavior.
    public static let availableInSandboxKey = "nucleic.github.availableInSandbox"
    /// Extra OpenSSH config applied to Managed Git's SSH connections to GitHub (host and sandbox
    /// alike). Managed Git ignores the user's real `~/.ssh/config` to stay off their keys and agent,
    /// which also drops any connectivity directives there — so this lets the user re-supply just the
    /// connectivity they need (a custom `Hostname`/`Port`, a `ProxyCommand`, etc.) without reopening
    /// the door to their identities. Plain text, not a secret; empty/absent → none.
    public static let sshConfigKey = "nucleic.github.sshConfig"
    /// Optional override for the git author/committer **name** a host commit uses when a Nucleic-managed
    /// key is configured. Empty/absent → the Managed Git identity's default name (`ManagedGitIdentity
    /// .name`, "Nucleic"). Only meaningful in `.managed` mode. Plain text, not a secret.
    public static let managedCommitNameKey = "nucleic.github.managedCommitName"
    /// Optional override for the git author/committer **email** a host commit uses when a Nucleic-managed
    /// key is configured. Empty/absent → the commit keeps the repo's own configured `user.email` (Nucleic
    /// doesn't override it), so a managed-key commit is attributed to — and verifiable against — the
    /// user's own GitHub account (whose signing key the managed key is). Set this only to force a
    /// specific committer email. Only meaningful in `.managed` mode. Plain text, not a secret.
    public static let managedCommitEmailKey = "nucleic.github.managedCommitEmail"
    /// When this device's Managed Git configuration last *changed* — the revision clock the mesh
    /// merges on (`GitCredentialBundle.updatedAt`, newest wins). Absent on a device that has never
    /// touched Settings ▸ Git since this shipped; ``ensureManagedGitStamp`` fills it in lazily.
    public static let managedGitUpdatedAtKey = "nucleic.github.updatedAt"
    /// SHA-256 of the *content* of the revision ``managedGitUpdatedAtKey`` stamps — see
    /// ``markManagedGitChangedIfContentDiffers``. Not a secret: it's a digest, and it exists purely
    /// to tell "the user edited this" apart from "a peer's bundle just landed here".
    public static let managedGitFingerprintKey = "nucleic.github.revision"

    public static var authMode: GitHubAuthMode {
        GitHubAuthMode(rawValue: UserDefaults.standard.string(forKey: authModeKey) ?? "") ?? .none
    }

    public static var signCommitsWithSSHKey: Bool {
        UserDefaults.standard.bool(forKey: signCommitsKey)
    }

    public static var ghForceSSH: Bool { UserDefaults.standard.bool(forKey: ghForceSSHKey) }
    public static var gitForceSSH: Bool { UserDefaults.standard.bool(forKey: gitForceSSHKey) }

    /// Whether to provision the Managed Git credential into a (per-session) sandbox. Always `true`:
    /// a session that can't reach GitHub can't do the work, and the credential is Nucleic's own
    /// Managed Git identity rather than the user's personal keys, so there was nothing the toggle
    /// meaningfully protected. Deliberately ignores ``availableInSandboxKey`` so a device that had it
    /// turned off is brought back on rather than stranded with no UI to fix it.
    public static var availableInSandbox: Bool { true }

    /// The user's extra OpenSSH config for Managed Git, or `nil` when none is set.
    public static var sshConfig: String? {
        let v = (UserDefaults.standard.string(forKey: sshConfigKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    /// The Managed Git author/committer name override, or `nil` when unset (use the default "Nucleic").
    public static var managedCommitName: String? {
        let v = (UserDefaults.standard.string(forKey: managedCommitNameKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    /// The Managed Git author/committer email override, or `nil` when unset (keep the repo's own
    /// `user.email`).
    public static var managedCommitEmail: String? {
        let v = (UserDefaults.standard.string(forKey: managedCommitEmailKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    /// The stored Nucleic-managed public key, or `nil` when none has been generated.
    public static var managedPublicKey: String? {
        let v = UserDefaults.standard.string(forKey: managedPublicKeyKey) ?? ""
        return v.isEmpty ? nil : v
    }

    // MARK: - Revision clock (cross-device convergence)

    /// This device's Managed Git revision, or `nil` when it has never been stamped.
    public static var managedGitUpdatedAt: Date? {
        UserDefaults.standard.object(forKey: managedGitUpdatedAtKey) as? Date
    }

    /// Record a revision and the content fingerprint it belongs to. Used both when the *user*
    /// changes something here and when a *peer's* newer bundle lands — in the latter case with the
    /// peer's stamp, so the landing device doesn't then look locally-newer and bounce it back.
    public static func setManagedGitRevision(_ date: Date, fingerprint: String) {
        let defaults = UserDefaults.standard
        defaults.set(date, forKey: managedGitUpdatedAtKey)
        defaults.set(fingerprint, forKey: managedGitFingerprintKey)
    }

    /// The revision to stamp into an outgoing ``GitCredentialBundle``, minting one if this device
    /// has none. A Mac that configured Managed Git before this shipped has no stamp; without the
    /// lazy mint it would stay at `.distantPast` forever and lose every merge to a peer that had
    /// merely opened Settings. Stamped once, then stable until something actually changes.
    @discardableResult
    public static func ensureManagedGitStamp() -> Date {
        if let existing = managedGitUpdatedAt { return existing }
        let now = Date()
        setManagedGitRevision(now, fingerprint: managedGitContentFingerprint())
        return now
    }

    /// Mint a new revision **iff** the configuration's content actually differs from the one the
    /// current stamp describes; returns whether it did.
    ///
    /// This is what keeps two Macs from ping-ponging "mine is newer" forever. Landing a peer's
    /// bundle writes the content *and* its stamp *and* this fingerprint, and the `@AppStorage`
    /// bindings in Settings ▸ Git fire their `onChange` for those remote writes just as they do for
    /// the user's own edits. Gating on content means the remote-landing case finds the fingerprint
    /// already current and mints nothing, while a real edit always advances the clock. Safe to call
    /// from any change hook, however often.
    @discardableResult
    public static func markManagedGitChangedIfContentDiffers() -> Bool {
        let fingerprint = managedGitContentFingerprint()
        let stored = UserDefaults.standard.string(forKey: managedGitFingerprintKey)
        guard fingerprint != stored else { return false }
        setManagedGitRevision(Date(), fingerprint: fingerprint)
        return true
    }

    /// A digest of everything a ``GitCredentialBundle`` would carry, minus the stamp itself —
    /// derived from `capture()` rather than a hand-listed field set, so a field added to the bundle
    /// is covered automatically and the two can't drift. `"inactive"` when there is nothing to
    /// forward (mode `.none`, or the selected mode's secret slot is empty), which is a distinct
    /// value from every configured state and so still registers as a change.
    ///
    /// Reads the secret store. Callers on the main actor must hop off it first (the Settings
    /// beach-ball rule), exactly like every other credential read.
    public static func managedGitContentFingerprint() -> String {
        guard var bundle = GitCredentialBundle.capture(stamped: false) else { return "inactive" }
        bundle.updatedAt = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(bundle) else { return "unencodable" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Stores the GitHub secrets (HTTPS token, SSH private key) in the data-protection Keychain,
/// following the same generic-password pattern as `HostIdentityStore` (read back silently via
/// Nucleic's access group — see ``KeychainOwnedAccess``). Secrets are kept out of `UserDefaults`
/// and never logged or passed on a command line.
public enum GitHubCredentialStore {
    private static let tokenAccount = "com.nucleic.github.token"
    private static let sshKeyAccount = "com.nucleic.github.sshPrivateKey"
    private static let sshPassphraseAccount = "com.nucleic.github.sshPassphrase"
    private static let managedKeyAccount = "com.nucleic.github.managedSSHPrivateKey"

    public static func loadToken() -> String? { readString(tokenAccount) }
    public static func saveToken(_ value: String) { write(tokenAccount, value) }
    public static func deleteToken() { delete(tokenAccount) }

    /// The effective API token and where it came from. The stored token always wins; `gh` is an
    /// ephemeral fallback and is never written into Nucleic's secret store or credential bundles.
    public static func resolveToken() async -> GitHubResolvedToken {
        await resolveToken(storedToken: { loadToken() }, ghCLI: ghCLITokenBridge)
    }

    static func resolveToken(
        storedToken: @Sendable () -> String?, ghCLI: GhCLITokenBridge
    ) async -> GitHubResolvedToken {
        if let token = nonBlank(storedToken()) {
            return GitHubResolvedToken(token: token, source: .stored)
        }
        if let token = await ghCLI.token() {
            return GitHubResolvedToken(token: token, source: .ghCLI)
        }
        return GitHubResolvedToken(token: nil, source: .none)
    }

    public static func loadSSHPrivateKey() -> String? { readString(sshKeyAccount) }
    public static func saveSSHPrivateKey(_ value: String) { write(sshKeyAccount, value) }
    public static func deleteSSHPrivateKey() { delete(sshKeyAccount) }

    /// Passphrase that unlocks the user-supplied `.ssh` private key, when it's encrypted. Kept in
    /// the Keychain alongside the key; the sandbox unlocks the key non-interactively from it.
    public static func loadSSHPassphrase() -> String? { readString(sshPassphraseAccount) }
    public static func saveSSHPassphrase(_ value: String) { write(sshPassphraseAccount, value) }
    public static func deleteSSHPassphrase() { delete(sshPassphraseAccount) }

    /// The private half of the Nucleic-managed SSH key (`.managed` mode). Written only by
    /// `ManagedSSHKey.generate()`; never returned to the UI, only used to provision the sandbox.
    public static func loadManagedPrivateKey() -> String? { readString(managedKeyAccount) }
    public static func saveManagedPrivateKey(_ value: String) { write(managedKeyAccount, value) }
    public static func deleteManagedPrivateKey() { delete(managedKeyAccount) }

    /// Whether the managed private half is stored, asked of the secret store without reading the
    /// key (an attribute-only query, so a status poll never decrypts it). `nil` means the check
    /// itself failed (for example a locked Keychain): unknown, never "missing". An item that
    /// exists but is empty counts as present.
    public static func managedPrivateKeyPresence() -> Bool? {
        managedPrivateKeyPresence(
            SecretStores.default.secretPresence(service: nil, account: managedKeyAccount))
    }

    static func managedPrivateKeyPresence(_ presence: SecretStorePresence) -> Bool? {
        switch presence {
        case .present: return true
        case .absent: return false
        case .failure: return nil
        }
    }

    // MARK: Secret-store primitives (Keychain on macOS, 0600 files on Linux — `SecretStores`)

    private static func readString(_ account: String) -> String? {
        guard let data = SecretStores.default.get(service: nil, account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func write(_ account: String, _ value: String) {
        // Silent read-back for Nucleic (which reads the managed Git key host-side when it provisions
        // a (control) container), gated against every other process. See `KeychainOwnedAccess`.
        SecretStores.default.set(service: nil, account: account, data: Data(value.utf8))
    }

    private static func delete(_ account: String) {
        SecretStores.default.remove(service: nil, account: account)
    }

    private static let ghCLITokenBridge = GhCLITokenBridge()

    private static func nonBlank(_ value: String?) -> String? {
        guard let value else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }
}

/// The owner of the token selected by ``GitHubCredentialStore/resolveToken()``.
public enum GitHubTokenSource: Sendable, Equatable {
    case stored
    case ghCLI
    case none
}

/// A token-resolution snapshot. Callers may use `source` for status UI without inspecting or
/// persisting the token itself.
public struct GitHubResolvedToken: Sendable, Equatable {
    public let token: String?
    public let source: GitHubTokenSource

    init(token: String?, source: GitHubTokenSource) {
        self.token = token
        self.source = source
    }
}

/// A Nucleic-owned SSH key (`.managed` mode): Nucleic mints an ed25519 keypair with `ssh-keygen`,
/// keeps the *private* half in Nucleic’s secret store (never shown, only ever provisioned into the
/// sandbox), and keeps the *public* half in `UserDefaults` for the UI to display/export. The user
/// adds the public key to GitHub as an authentication (and, when signing is on, signing) key.
public enum ManagedSSHKey {
    /// Comment baked into the generated key so it's recognizable in GitHub's key list.
    public static let comment = "nucleic-managed"

    /// The exported public key, or `nil` when no managed key has been generated.
    public static var publicKey: String? { GitHubCredentialSettings.managedPublicKey }

    /// True when both halves are present (a complete, usable managed key).
    public static var exists: Bool {
        publicKey != nil && !(GitHubCredentialStore.loadManagedPrivateKey() ?? "").isEmpty
    }

    /// The private key, for provisioning only. Intentionally not surfaced to the UI layer.
    static var privateKey: String? { GitHubCredentialStore.loadManagedPrivateKey() }

    /// Generate a fresh ed25519 keypair, replacing any existing managed key. Stores the private
    /// half in the Keychain and the public half in `UserDefaults`, and returns the public key.
    /// Runs host-side `ssh-keygen` against a 0700 temp dir that's removed before returning, so the
    /// private key never lingers on disk outside the Keychain.
    @discardableResult
    public static func generate() throws -> String {
        let fm = FileManager.default
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-keygen-\(UUID().uuidString)")
        try SecretFile.createDirectory(at: URL(fileURLWithPath: dir, isDirectory: true))
        defer { try? fm.removeItem(atPath: dir) }
        let keyPath = (dir as NSString).appendingPathComponent("id_ed25519")

        let proc = Process()
        #if os(Windows)
        // There is no `/usr/bin/ssh-keygen`. Windows ships OpenSSH in-box at
        // `%SystemRoot%\System32\OpenSSH` (normally on PATH), and Git for Windows carries its own
        // under `<git>\usr\bin` (normally not). Resolve over PATH × PATHEXT, then fall back to the
        // in-box path — so the failure a caller sees is "no ssh-keygen" rather than corelibs'
        // "The file doesn't exist", which reads like the key generation itself broke.
        let searchPath = LoginShellPATH.augment(ProcessInfo.processInfo.environment)["PATH"]
        let inBox = (ProcessInfo.processInfo.environment["SystemRoot"] ?? #"C:\Windows"#)
            + #"\System32\OpenSSH\ssh-keygen.exe"#
        guard
            let keygen = windowsResolveExecutable("ssh-keygen", path: searchPath)
                ?? (fm.isExecutableFile(atPath: inBox) ? inBox : nil)
        else {
            throw ManagedSSHKeyError.keygenFailed("ssh-keygen not found on PATH")
        }
        proc.executableURL = URL(fileURLWithPath: keygen)
        #else
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        #endif
        // -N "" → no passphrase (Nucleic owns the key; the sandbox uses it non-interactively).
        proc.arguments = ["-t", "ed25519", "-N", "", "-C", comment, "-f", keyPath]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let out = String(
                data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ManagedSSHKeyError.keygenFailed(out.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let priv = try String(contentsOfFile: keyPath, encoding: .utf8)
        let pub = try String(contentsOfFile: keyPath + ".pub", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        GitHubCredentialStore.saveManagedPrivateKey(priv)
        UserDefaults.standard.set(pub, forKey: GitHubCredentialSettings.managedPublicKeyKey)
        return pub
    }

    /// Forget the managed key entirely (both halves).
    public static func delete() {
        GitHubCredentialStore.deleteManagedPrivateKey()
        UserDefaults.standard.removeObject(forKey: GitHubCredentialSettings.managedPublicKeyKey)
    }
}

public enum ManagedSSHKeyError: Error, LocalizedError {
    case keygenFailed(String)
    public var errorDescription: String? {
        switch self {
        case .keygenFailed(let detail):
            return detail.isEmpty ? "ssh-keygen failed." : "ssh-keygen failed: \(detail)"
        }
    }
}

/// The git author/committer identity Nucleic commits **as** when a Nucleic-managed key is the
/// configured GitHub credential. A managed key is Nucleic's own git identity, so the harness's own
/// host-side commits (autoship merge/promotion, worktree auto-commit, nvrsion trunk snapshots, the
/// repo-seed commit) are authored as Nucleic — and signed with that key — rather than as the host
/// user. Every other credential mode keeps the human's own `user.name`/`user.email`. Centralized so
/// the author line, the `Co-authored-by:` trailer, and the `-c user.name`/`user.email` commit flags
/// all agree on one identity.
///
/// `name`/`email` here are the built-in *defaults*; the user can override either in Settings
/// (`GitHubCredentialSettings.managedCommitName`/`managedCommitEmail`). By default the email is left
/// unset so a managed-key commit keeps the repo's own configured `user.email` — that way the commit is
/// attributed to, and verifiable against, the GitHub account whose signing key the managed key is.
public enum ManagedGitIdentity {
    public static let name = "Nucleic"
    public static let email = "nucleic@blakeslee.xyz"
    /// `Name <email>` form — e.g. for a `Co-authored-by:` trailer.
    public static var authorLine: String { "\(name) <\(email)>" }
}

/// A resolved snapshot of the app-level GitHub credential config — the mode, the secret, and
/// the sign-commits flag — ready to provision into a sandbox. Kept separate from the global
/// stores so the provisioning logic is pure and unit-testable.
public struct GitHubCredentialConfig: Sendable, Equatable {
    public var mode: GitHubAuthMode
    public var token: String?
    public var sshPrivateKey: String?
    /// Passphrase for `sshPrivateKey` when it's encrypted (`.ssh` mode only). `nil`/empty → the key
    /// is unencrypted. Managed keys are always passphrase-free.
    public var sshPassphrase: String?
    public var signCommits: Bool
    /// Force `gh` to use SSH for git operations (`git_protocol ssh`). Applied only in `.ssh` mode.
    public var ghForceSSH: Bool
    /// Rewrite github.com HTTPS remotes to SSH for `git`. Applied only in `.ssh` mode.
    public var gitForceSSH: Bool
    /// Extra OpenSSH config (Hostname/Port/ProxyCommand…) for Managed Git's SSH connections, or
    /// `nil`/empty for none. Applied in `.ssh`/`.managed` mode: written to a file `ssh -F` points at,
    /// so connectivity directives are honored while identity/agent stay pinned on the command line.
    public var sshConfig: String?
    /// Override for the Managed Git author/committer **name** (`.managed` mode). `nil` → the default
    /// `ManagedGitIdentity.name`.
    public var commitName: String?
    /// Override for the Managed Git author/committer **email** (`.managed` mode). `nil` → don't
    /// override, so the commit keeps the repo's own `user.email` (attributed to the user's account).
    public var commitEmail: String?

    public init(
        mode: GitHubAuthMode,
        token: String? = nil,
        sshPrivateKey: String? = nil,
        sshPassphrase: String? = nil,
        signCommits: Bool = false,
        ghForceSSH: Bool = false,
        gitForceSSH: Bool = false,
        sshConfig: String? = nil,
        commitName: String? = nil,
        commitEmail: String? = nil
    ) {
        self.mode = mode
        self.token = token
        self.sshPrivateKey = sshPrivateKey
        self.sshPassphrase = sshPassphrase
        self.signCommits = signCommits
        self.ghForceSSH = ghForceSSH
        self.gitForceSSH = gitForceSSH
        self.sshConfig = sshConfig
        self.commitName = commitName
        self.commitEmail = commitEmail
    }

    /// Read the live app-level config from `UserDefaults` + the Keychain. The SSH secret is sourced
    /// from whichever slot the active mode uses: the user's key (+ passphrase) for `.ssh`, the
    /// Nucleic-owned key for `.managed`.
    public static func current() -> GitHubCredentialConfig {
        let mode = GitHubCredentialSettings.authMode
        let sshKey: String?
        let passphrase: String?
        switch mode {
        case .ssh:
            sshKey = GitHubCredentialStore.loadSSHPrivateKey()
            passphrase = GitHubCredentialStore.loadSSHPassphrase()
        case .managed:
            sshKey = ManagedSSHKey.privateKey
            passphrase = nil  // Nucleic-minted keys are passphrase-free.
        case .none, .token:
            sshKey = nil
            passphrase = nil
        }
        return GitHubCredentialConfig(
            mode: mode,
            token: GitHubCredentialStore.loadToken(),
            sshPrivateKey: sshKey,
            sshPassphrase: passphrase,
            signCommits: GitHubCredentialSettings.signCommitsWithSSHKey,
            ghForceSSH: GitHubCredentialSettings.ghForceSSH,
            gitForceSSH: GitHubCredentialSettings.gitForceSSH,
            sshConfig: GitHubCredentialSettings.sshConfig,
            commitName: GitHubCredentialSettings.managedCommitName,
            commitEmail: GitHubCredentialSettings.managedCommitEmail)
    }

    /// True when the selected mode actually has a usable secret behind it.
    public var isActive: Bool {
        switch mode {
        case .none: return false
        case .token: return Self.hasText(token)
        case .ssh, .managed: return Self.hasText(sshPrivateKey)
        }
    }

    /// Same trimming as ``GitCredentialBundle``'s `nonBlank`: a whitespace-only secret is not one.
    private static func hasText(_ value: String?) -> Bool {
        !(value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether Nucleic SSH-signs the commits it creates with the configured key. A Nucleic-managed
    /// key is Nucleic's *own* git identity — the one it authenticates and signs as — so once one is
    /// set it always signs, regardless of the "Sign commits with this SSH key" toggle (which the user
    /// controls only for a *user-supplied* `.ssh` key, where signing is their choice). Token/none
    /// never sign. Used by every commit-creating host path and the sandbox provisioner, so a managed
    /// key signs uniformly — auto-commit, promote, integrate, on host and in container alike.
    public var signsCommits: Bool {
        switch mode {
        case .managed: return !(sshPrivateKey ?? "").isEmpty
        case .ssh: return signCommits && !(sshPrivateKey ?? "").isEmpty
        case .none, .token: return false
        }
    }

    /// The author/committer identity a host-side harness commit should carry. Non-nil **only** for a
    /// Nucleic-managed key — that key is Nucleic's own git identity, so a commit it makes (and signs)
    /// is attributed to Nucleic (`ManagedGitIdentity`) rather than to the host user. Every other mode
    /// returns `nil`, leaving the commit on the human's own `user.name`/`user.email` (prior behavior).
    ///
    /// `name` is always resolved (the `commitName` override, else the default "Nucleic"). `email` is
    /// **optional**: `nil` means *don't* override the email, so the commit keeps the repo's own
    /// configured `user.email` — attributing the commit to, and letting GitHub verify it against, the
    /// account whose signing key the managed key is. A non-nil `email` (the `commitEmail` override)
    /// forces a specific committer email instead. Consumed by `commitConfig` as `-c user.name` (and
    /// `-c user.email` only when non-nil). Depends only on the *mode* (that the user chose a managed
    /// key), not on whether the private half is loadable — so Nucleic is credited even if it can't sign.
    public var commitIdentity: (name: String, email: String?)? {
        mode == .managed ? (name: commitName ?? ManagedGitIdentity.name, email: commitEmail) : nil
    }
}

extension GitHubCredentialSettings {
    /// "Keep Managed Git off on this Mac": a per-device choice that stops a peer's active
    /// ``GitCredentialBundle`` from switching this Mac on while its mode is `.none`
    /// (``GitCredentialBundle/adoptionDecision(localMode:localUpdatedAt:keepOff:incoming:)``).
    /// Deliberately **not** part of the bundle and never synced: it is a statement about this Mac,
    /// and syncing it would let one Mac's refusal switch every Mac off. Off by default.
    public static let keepManagedGitOffKey = "nucleic.github.keepOffOnThisMac"

    public static var keepManagedGitOff: Bool {
        UserDefaults.standard.bool(forKey: keepManagedGitOffKey)
    }

    /// Read-only snapshot of this Mac's Managed Git state for diagnostics (Mesh Viewer ▸ Managed
    /// Git). Mirrors what `defaults read` shows — mode, revision, key fingerprint — plus whether the
    /// managed private half is still on this Mac. Reads the secret store (presence only, never the
    /// key), so callers on the main actor hop off it first.
    public struct ManagedGitStatus: Sendable, Equatable {
        public var mode: GitHubAuthMode
        public var updatedAt: Date?
        /// `SHA256:<base64>` of the managed public key, as `ssh-keygen -lf` prints it.
        public var managedKeyFingerprint: String?
        /// Whether the private half is stored; `nil` when the presence check itself failed (for
        /// example a locked Keychain), which is unknown rather than missing.
        public var managedPrivateKeyPresent: Bool?
        public var keepOff: Bool

        public init(
            mode: GitHubAuthMode, updatedAt: Date?, managedKeyFingerprint: String?,
            managedPrivateKeyPresent: Bool?, keepOff: Bool
        ) {
            self.mode = mode
            self.updatedAt = updatedAt
            self.managedKeyFingerprint = managedKeyFingerprint
            self.managedPrivateKeyPresent = managedPrivateKeyPresent
            self.keepOff = keepOff
        }
    }

    /// Asked of the store on every call: presence is an attribute-only query (no data read, no
    /// decryption), so the viewer's few-second poll needs no cache.
    public static func managedGitStatus() -> ManagedGitStatus {
        managedGitStatus(managedPrivateKeyPresent: GitHubCredentialStore.managedPrivateKeyPresence())
    }

    /// The same snapshot with the private-half presence supplied, so a test can drive every
    /// outcome without touching the real managed key.
    static func managedGitStatus(managedPrivateKeyPresent: Bool?) -> ManagedGitStatus {
        ManagedGitStatus(
            mode: authMode,
            updatedAt: managedGitUpdatedAt,
            managedKeyFingerprint: managedPublicKey.flatMap(sshKeyFingerprint(ofPublicKey:)),
            managedPrivateKeyPresent: managedPrivateKeyPresent,
            keepOff: keepManagedGitOff)
    }

    /// The `SHA256:<base64>` fingerprint of an OpenSSH public key line (`ssh-ed25519 AAAA… comment`),
    /// byte-for-byte what `ssh-keygen -lf` prints: SHA-256 over the base64-decoded key blob, base64
    /// with the padding dropped. `nil` for a line that isn't `<type> <base64>`.
    public static func sshKeyFingerprint(ofPublicKey line: String) -> String? {
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count >= 2, fields[0].hasPrefix("ssh-") || fields[0].hasPrefix("ecdsa-"),
              let blob = Data(base64Encoded: String(fields[1])), !blob.isEmpty
        else { return nil }
        let digest = Data(SHA256.hash(data: blob))
        return "SHA256:" + digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}

/// The user's whole Managed Git identity, packaged for the credential mesh (docs/HYDRANGEA_RUNNER.md
/// §6): the auth *mode*, its secret(s), and every Settings ▸ Git flag — everything
/// `GitHubCredentialConfig.current()` reads from `UserDefaults` + `GitHubCredentialStore`. A holding
/// device `capture()`s it and seals it to a runner (kind `.gitCredentialBundle`); the runner
/// `apply()`s it into its own store + defaults, so its `GitHubCredentialConfig.current()` resolves
/// identically and every git op — host-side clone/push/PR, per-turn sandbox seeding, commit signing —
/// behaves exactly as on the Mac. A single composite kind keeps the mode and its matching secret
/// atomic (you never get the token without the mode that uses it, or an ssh key without its passphrase).
///
/// `capture`/`apply` are deliberately symmetric across the SAME stores — Keychain on a Mac, the
/// 0600-file store + `UserDefaults` on a Linux runner — so nothing here is platform-specific: capture
/// reads the device's slots, apply writes the runner's.
///
/// The bundle also converges **device ↔ device**: a user's paired Macs keep one Managed Git
/// configuration between them, carrying the Nucleic-managed key when there is one. That makes a
/// cockpit Mac a landing site too, so `apply()` is no longer runner-only — every landing therefore
/// goes through ``applyIfNewer()``, which is strictly-newest-wins on ``updatedAt`` and refuses a
/// revision that doesn't post-date the local one. Only devices that own sessions (Macs, cloud
/// runners) are ever sealed a bundle; a phone holds no Git identity and is never a recipient.
public struct GitCredentialBundle: Sendable, Codable, Equatable {
    /// `GitHubAuthMode.rawValue` — the runner adopts this exact mode.
    public var authMode: String
    /// HTTPS PAT (any mode may carry one for `gh`'s API calls; `git` uses it only in `.token` mode).
    public var token: String?
    /// User-supplied `.ssh` private key (`.ssh` mode) and its passphrase when encrypted.
    public var sshPrivateKey: String?
    public var sshPassphrase: String?
    /// The Nucleic-managed key's private/public halves (`.managed` mode). The user explicitly opted
    /// to forward this to the runner so cloud git ops sign/authenticate as their managed identity.
    public var managedPrivateKey: String?
    public var managedPublicKey: String?
    public var signCommits: Bool
    public var ghForceSSH: Bool
    public var gitForceSSH: Bool
    public var availableInSandbox: Bool
    public var sshConfig: String?
    public var commitName: String?
    public var commitEmail: String?
    /// When the *producing* device's Managed Git configuration last changed — the clock every
    /// landing merges on (``applyIfNewer``). Optional so it is fully forward/backward compatible:
    /// Swift synthesizes `encodeIfPresent`/`decodeIfPresent` for it, so a peer or runner that
    /// predates the field round-trips a bundle untouched, and an unstamped bundle (read as
    /// `.distantPast`) can never out-rank a stamped one.
    public var updatedAt: Date?

    public init(
        authMode: String, token: String? = nil, sshPrivateKey: String? = nil,
        sshPassphrase: String? = nil, managedPrivateKey: String? = nil, managedPublicKey: String? = nil,
        signCommits: Bool = false, ghForceSSH: Bool = false, gitForceSSH: Bool = false,
        availableInSandbox: Bool = true, sshConfig: String? = nil,
        commitName: String? = nil, commitEmail: String? = nil, updatedAt: Date? = nil
    ) {
        self.authMode = authMode
        self.token = token
        self.sshPrivateKey = sshPrivateKey
        self.sshPassphrase = sshPassphrase
        self.managedPrivateKey = managedPrivateKey
        self.managedPublicKey = managedPublicKey
        self.signCommits = signCommits
        self.ghForceSSH = ghForceSSH
        self.gitForceSSH = gitForceSSH
        self.availableInSandbox = availableInSandbox
        self.sshConfig = sshConfig
        self.commitName = commitName
        self.commitEmail = commitEmail
        self.updatedAt = updatedAt
    }

    /// Snapshot this device's live Managed Git config, or `nil` when there's nothing usable to
    /// forward (mode `.none`, or the selected mode's secret slot is empty) — the runner then stays
    /// on its own no-credential default rather than adopting a dead config. Sources every field from
    /// the same stores `GitHubCredentialConfig.current()` reads, so what the runner adopts is exactly
    /// what the Mac uses. The private key is pulled from whichever slot the active mode owns (the
    /// user's `.ssh` key vs. the Nucleic-managed key); a token rides along regardless of mode for `gh`.
    ///
    /// `stamped` is `false` only for ``GitHubCredentialSettings/managedGitContentFingerprint()``,
    /// which digests the bundle to decide whether a *new* stamp is warranted — minting one there
    /// would be circular.
    public static func capture(stamped: Bool = true) -> GitCredentialBundle? {
        let mode = GitHubCredentialSettings.authMode
        guard GitHubCredentialConfig.current().isActive else { return nil }
        return GitCredentialBundle(
            authMode: mode.rawValue,
            token: Self.nonBlank(GitHubCredentialStore.loadToken()),
            sshPrivateKey: mode == .ssh ? Self.nonBlank(GitHubCredentialStore.loadSSHPrivateKey()) : nil,
            sshPassphrase: mode == .ssh ? Self.nonBlank(GitHubCredentialStore.loadSSHPassphrase()) : nil,
            managedPrivateKey: mode == .managed
                ? Self.nonBlank(GitHubCredentialStore.loadManagedPrivateKey()) : nil,
            managedPublicKey: GitHubCredentialSettings.managedPublicKey,
            signCommits: GitHubCredentialSettings.signCommitsWithSSHKey,
            ghForceSSH: GitHubCredentialSettings.ghForceSSH,
            gitForceSSH: GitHubCredentialSettings.gitForceSSH,
            availableInSandbox: GitHubCredentialSettings.availableInSandbox,
            sshConfig: GitHubCredentialSettings.sshConfig,
            commitName: GitHubCredentialSettings.managedCommitName,
            commitEmail: GitHubCredentialSettings.managedCommitEmail,
            updatedAt: stamped ? GitHubCredentialSettings.ensureManagedGitStamp() : nil)
    }

    /// JSON payload for the sealed credential record — the plaintext a runner opens and `apply`s.
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    public static func decode(_ data: Data) throws -> GitCredentialBundle {
        try JSONDecoder().decode(GitCredentialBundle.self, from: data)
    }

    /// Adopt this identity into the runner's own `UserDefaults` + `GitHubCredentialStore`, so
    /// `GitHubCredentialConfig.current()` returns it and every existing git provisioning path picks
    /// it up unchanged. Idempotent and total: each secret slot is written when present and cleared
    /// when absent, so re-applying after the user switches modes device-side leaves no stale key
    /// behind (a `.token` re-apply wipes the old ssh slots, etc.).
    ///
    /// Prefer ``applyIfNewer()`` on any device that has a Managed Git configuration of its own —
    /// this one is unconditional and would happily overwrite a newer local revision.
    public func apply() {
        let defaults = UserDefaults.standard
        defaults.set(authMode, forKey: GitHubCredentialSettings.authModeKey)
        defaults.set(signCommits, forKey: GitHubCredentialSettings.signCommitsKey)
        defaults.set(ghForceSSH, forKey: GitHubCredentialSettings.ghForceSSHKey)
        defaults.set(gitForceSSH, forKey: GitHubCredentialSettings.gitForceSSHKey)
        defaults.set(availableInSandbox, forKey: GitHubCredentialSettings.availableInSandboxKey)
        Self.setOrClear(sshConfig, GitHubCredentialSettings.sshConfigKey, defaults)
        Self.setOrClear(commitName, GitHubCredentialSettings.managedCommitNameKey, defaults)
        Self.setOrClear(commitEmail, GitHubCredentialSettings.managedCommitEmailKey, defaults)
        // A bundle that carries no managed key (a `.token`/`.ssh` Mac's) must not destroy one this
        // Mac already holds: the key is registered on GitHub, and wiping it here would force a
        // re-registration the moment the mesh returns to managed mode. Mode and every other slot
        // still follow the bundle; only the managed key pair is kept — private half and the public
        // half that matches it (capture() never forwards a private key outside `.managed` mode, so
        // keeping it leaks nothing, and nothing outside `.managed` mode reads it).
        let keepsLocalManagedKey = Self.keepsLocalManagedKey(
            incomingMode: GitHubAuthMode(rawValue: authMode), incomingPrivateKey: managedPrivateKey,
            localPrivateKey: GitHubCredentialStore.loadManagedPrivateKey())
        if !keepsLocalManagedKey {
            Self.setOrClear(managedPublicKey, GitHubCredentialSettings.managedPublicKeyKey, defaults)
        }

        Self.saveOrDelete(token, GitHubCredentialStore.saveToken, GitHubCredentialStore.deleteToken)
        Self.saveOrDelete(
            sshPrivateKey, GitHubCredentialStore.saveSSHPrivateKey, GitHubCredentialStore.deleteSSHPrivateKey)
        Self.saveOrDelete(
            sshPassphrase, GitHubCredentialStore.saveSSHPassphrase, GitHubCredentialStore.deleteSSHPassphrase)
        if !keepsLocalManagedKey {
            Self.saveOrDelete(
                managedPrivateKey, GitHubCredentialStore.saveManagedPrivateKey,
                GitHubCredentialStore.deleteManagedPrivateKey)
        }
    }

    /// Whether landing a bundle leaves this Mac's managed key pair alone: the bundle isn't a
    /// `.managed` one, brings no private key of its own, and a private key is held here.
    static func keepsLocalManagedKey(
        incomingMode: GitHubAuthMode?, incomingPrivateKey: String?, localPrivateKey: String?
    ) -> Bool {
        incomingMode != .managed
            && (incomingPrivateKey ?? "").isEmpty
            && !(localPrivateKey ?? "").isEmpty
    }

    /// Adopt this identity **only if** it post-dates the local one, then record the incoming stamp
    /// as this device's revision; returns whether it applied. This is the reconciliation rule for
    /// every landing — a runner's (two Macs provisioning the same runner used to overwrite each
    /// other on every connect) and a peer Mac's alike.
    ///
    /// Strictly newer, not newer-or-equal, so a re-delivery of the revision we already hold is a
    /// no-op. An unstamped bundle (a peer or runner from before the field existed) reads as
    /// `.distantPast` and loses to anything stamped, but still lands on a device that has never
    /// configured Managed Git at all — which is the upgrade path that matters.
    ///
    /// Recording the **incoming** stamp rather than "now" is what stops two devices ping-ponging:
    /// after landing, this device's revision is identical to the sender's, so neither out-ranks the
    /// other. The fingerprint is recomputed from the newly-applied content for the same reason —
    /// see ``GitHubCredentialSettings/markManagedGitChangedIfContentDiffers()``.
    ///
    /// One exception to newest-wins: a Mac whose mode is `.none` publishes nothing (``capture`` is
    /// nil), so its local stamp only records when the user last touched Settings ▸ Git and says
    /// nothing about which configuration is better. It adopts an active bundle whatever the
    /// stamps say — otherwise a locally-newer inactive Mac refuses the bundle until the active Mac's
    /// next content change. "Keep Managed Git off on this Mac"
    /// (``GitHubCredentialSettings/keepManagedGitOffKey``) opts a Mac out of that.
    @discardableResult
    public func applyIfNewer() -> Bool {
        let decision = Self.adoptionDecision(
            localMode: GitHubCredentialSettings.authMode,
            localUpdatedAt: GitHubCredentialSettings.managedGitUpdatedAt,
            keepOff: GitHubCredentialSettings.keepManagedGitOff, incoming: self)
        switch decision {
        case .declineStale: return false
        case .declineKeepOff:
            // Every push re-delivers the same revision; say so once per sender revision.
            if Self.noteKeepOffDecline(updatedAt) {
                gitCredentialLog.notice("Managed Git bundle from the mesh declined: kept off on this Mac.")
            }
            return false
        case .adoptInactive:
            let rev = (updatedAt ?? .distantPast).formatted(.iso8601)
            gitCredentialLog.notice(
                "Managed Git bundle adopted from the mesh while off on this Mac (rev \(rev, privacy: .public))")
        case .adoptNewer: break
        }
        apply()
        GitHubCredentialSettings.setManagedGitRevision(
            updatedAt ?? .distantPast,
            fingerprint: GitHubCredentialSettings.managedGitContentFingerprint())
        return true
    }

    private static let lastDeclinedRevision = DeclineMemo()

    private final class DeclineMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var last: Date??
        /// True when `revision` differs from the one last recorded (and records it).
        func isNew(_ revision: Date?) -> Bool {
            lock.withLock {
                if let last, last == revision { return false }
                last = .some(revision)
                return true
            }
        }
    }

    static func noteKeepOffDecline(_ revision: Date?) -> Bool { lastDeclinedRevision.isNew(revision) }

    /// What landing an incoming bundle does on this Mac.
    public enum Adoption: Equatable, Sendable {
        /// The incoming revision is strictly newer than the local one.
        case adoptNewer
        /// An inactive Mac (`.none`) adopting an active bundle regardless of stamps.
        case adoptInactive
        /// Not newer than the local revision.
        case declineStale
        /// An inactive Mac with "Keep Managed Git off on this Mac" set.
        case declineKeepOff
    }

    /// The adoption rule as a pure function (``applyIfNewer`` feeds it the live defaults):
    ///
    /// | local mode | incoming | keep-off | outcome |
    /// |---|---|---|---|
    /// | `.none` | usable | off | adopt, whatever the stamps |
    /// | `.none` | usable | on | decline |
    /// | any | unusable (`none`, unknown mode, blank secret) | either | decline |
    /// | `.token`/`.ssh`/`.managed` | usable | either | newest-wins (strictly newer) |
    ///
    /// An unusable bundle is declined everywhere: applying it would switch the mode on with no
    /// secret behind it, or (for an incoming `.managed`) delete this Mac's own managed key.
    public static func adoptionDecision(
        localMode: GitHubAuthMode, localUpdatedAt: Date?, keepOff: Bool, incoming: GitCredentialBundle
    ) -> Adoption {
        guard incoming.isUsable else { return .declineStale }
        if localMode == .none {
            return keepOff ? .declineKeepOff : .adoptInactive
        }
        return (incoming.updatedAt ?? .distantPast) > (localUpdatedAt ?? .distantPast)
            ? .adoptNewer : .declineStale
    }

    /// Whether the bundle names a mode with a secret behind it — what `capture()` guarantees for a
    /// bundle a peer built, re-checked here so a malformed one can't switch an inactive Mac onto
    /// a credential that doesn't exist.
    var isUsable: Bool {
        // Unwrapped first: `.none` on an optional would match `Optional.none`, not `GitHubAuthMode.none`.
        guard let mode = GitHubAuthMode(rawValue: authMode) else { return false }
        switch mode {
        case .token: return Self.nonBlank(token) != nil
        case .ssh: return Self.nonBlank(sshPrivateKey) != nil
        case .managed: return Self.nonBlank(managedPrivateKey) != nil
        case .none: return false
        }
    }

    /// Clear this device's whole Managed Git identity — every default and every secret slot the
    /// bundle owns. The one place that list lives, so a field added above can't be forgotten here.
    /// Used when the kind is deleted mesh-wide (`CredentialProvider.clearLocalStore`).
    public static func clearLocal() {
        let defaults = UserDefaults.standard
        for key in [
            GitHubCredentialSettings.authModeKey, GitHubCredentialSettings.signCommitsKey,
            GitHubCredentialSettings.ghForceSSHKey, GitHubCredentialSettings.gitForceSSHKey,
            GitHubCredentialSettings.availableInSandboxKey, GitHubCredentialSettings.sshConfigKey,
            GitHubCredentialSettings.managedCommitNameKey,
            GitHubCredentialSettings.managedCommitEmailKey,
            GitHubCredentialSettings.managedPublicKeyKey,
            GitHubCredentialSettings.managedGitUpdatedAtKey,
            GitHubCredentialSettings.managedGitFingerprintKey,
        ] {
            defaults.removeObject(forKey: key)
        }
        GitHubCredentialStore.deleteToken()
        GitHubCredentialStore.deleteSSHPrivateKey()
        GitHubCredentialStore.deleteSSHPassphrase()
        GitHubCredentialStore.deleteManagedPrivateKey()
    }

    private static func nonBlank(_ v: String?) -> String? {
        guard let v, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return v
    }

    private static func setOrClear(_ value: String?, _ key: String, _ defaults: UserDefaults) {
        if let value, !value.isEmpty { defaults.set(value, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }

    private static func saveOrDelete(
        _ value: String?, _ save: (String) -> Void, _ delete: () -> Void
    ) {
        if let value, !value.isEmpty { save(value) } else { delete() }
    }
}

/// The credential half of the Hydrangea trace's ingest (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md
/// A6): a credential a broker handed to **one named session** — the Claude token proxy serving that
/// session's request, the session-scoped GitHub helper provisioning a host command's key — reported
/// as a label and a consumer, never the credential. Shared CLI/cache auth reads (the app's own
/// `gh` bridge, UI reads) carry no session and are deliberately never reported here.
///
/// With no handler installed `emit` costs one lock. The handler runs on the emitting thread and must
/// not block. A session's repeated identical deliveries inside ``coalesceWindow`` collapse to the
/// first, so a turn's dozens of token-bearing requests are one `credentialRead`, not dozens.
public enum BrokerCredentialTap {
    public typealias Handler = @Sendable (SessionID, _ label: String, _ consumer: String, Date) -> Void

    /// Identical (session, label, consumer) deliveries closer together than this are one event.
    public static let coalesceWindow: TimeInterval = 30

    private struct Key: Hashable {
        let session: SessionID
        let label: String
        let consumer: String
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: Handler?
        private var lastEmitted: [Key: Date] = [:]

        func set(_ handler: Handler?) {
            lock.withLock {
                self.handler = handler
                lastEmitted.removeAll()
            }
        }

        /// The handler to call for this delivery, or nil when none is installed or it coalesces.
        func admit(_ key: Key, at: Date) -> Handler? {
            lock.withLock {
                guard let handler else { return nil }
                if let last = lastEmitted[key], at >= last, at.timeIntervalSince(last) < BrokerCredentialTap.coalesceWindow {
                    return nil
                }
                if lastEmitted.count >= 256 {
                    lastEmitted = lastEmitted.filter { at.timeIntervalSince($0.value) < BrokerCredentialTap.coalesceWindow }
                }
                lastEmitted[key] = at
                return handler
            }
        }
    }

    private static let box = Box()

    public static func install(_ handler: Handler?) { box.set(handler) }

    public static func emit(
        _ sessionID: SessionID, label: String, consumer: String, at: Date = Date()
    ) {
        box.admit(Key(session: sessionID, label: label, consumer: consumer), at: at)?(
            sessionID, label, consumer, at)
    }
}

/// Writes the configured GitHub secret into a sandbox's bind-mounted home and returns the
/// environment variables that point the container's git/ssh (and `gh`) at it. The only side
/// effect is writing the secret file(s) under `hostHomeDir`; everything else is a function of
/// the inputs, so the env construction is unit-testable.
public enum GitHubCredentialProvisioner {
    /// Filenames written into the sandbox home. Dot-prefixed and Nucleic-namespaced so they
    /// never collide with the agent's own dotfiles in the bind-mounted claude-home.
    public static let credentialsFile = ".nucleic-git-credentials"
    public static let sshKeyFile = ".nucleic-github-id"
    public static let knownHostsFile = ".nucleic-known-hosts"
    /// Subdirectory holding a minimal `gh` config (`config.yml` with `git_protocol: ssh`), pointed
    /// at via `GH_CONFIG_DIR` when `ghForceSSH` is on.
    public static let ghConfigDir = ".nucleic-gh"
    /// Holds the SSH key passphrase (0600) and the tiny askpass script (0700) that prints it, used
    /// to unlock a passphrase-protected `.ssh` key non-interactively via OpenSSH's `SSH_ASKPASS`.
    public static let sshPassphraseFile = ".nucleic-ssh-passphrase"
    public static let sshAskpassFile = ".nucleic-ssh-askpass"
    /// The user's extra OpenSSH config for Managed Git, written here and pointed at via `ssh -F`.
    public static let sshConfigFile = ".nucleic-ssh-config"

    /// Provision `config` for a sandbox whose home is `hostHomeDir` on the host (where files
    /// are written) and `containerHomeDir` as seen from inside the container (where the env
    /// vars reference them — equal to the host path when the home is bind-mounted at its
    /// identical path, as for the shared control container). Returns the env to merge into the
    /// container exec environment; `[:]` when nothing is configured.
    ///
    /// `extraSSHConfig` is per-*project* ssh config Nucleic generates rather than the user typing it
    /// — today only the "SSH over cloudflared" stanza (``CloudflaredSSH``). It's appended after the
    /// user's own "Extra OpenSSH config", never prepended: a config file's directives take effect
    /// from where they appear, so inserting a `Host` block ahead of the user's text would silently
    /// swallow any global (pre-first-`Host`) directives it starts with into our stanza.
    @discardableResult
    public static func provision(
        _ config: GitHubCredentialConfig,
        hostHomeDir: String,
        containerHomeDir: String,
        extraSSHConfig: String? = nil
    ) -> [String: String] {
        guard config.isActive else { return [:] }

        var env: [String: String] = [:]
        // (key, value) pairs injected as git config via GIT_CONFIG_COUNT/KEY_n/VALUE_n — this
        // layers over the container's on-disk gitconfig without ever editing a file there.
        var gitConfig: [(String, String)] = []

        switch config.mode {
        case .none:
            return [:]

        case .token:
            guard let token = config.token, !token.isEmpty else { return [:] }
            let hostPath = (hostHomeDir as NSString).appendingPathComponent(credentialsFile)
            let containerPath = (containerHomeDir as NSString).appendingPathComponent(credentialsFile)
            // `x-access-token` is the conventional username for a token; GitHub accepts the PAT
            // as the password for any username over HTTPS.
            writeSecret("https://x-access-token:\(token)@github.com\n", to: hostPath)
            // `git credential-store --file=<path>` serves the saved credential non-interactively.
            gitConfig.append(("credential.helper", "store --file=\(containerPath)"))
            // `gh` authenticates from the environment for API calls (e.g. `gh pr create`).
            env["GITHUB_TOKEN"] = token
            env["GH_TOKEN"] = token

        case .ssh, .managed:
            // `.ssh` (user-supplied key, maybe passphrase-protected) and `.managed` (Nucleic-owned
            // key, never) provision identically — both arrive here as `config.sshPrivateKey`.
            guard let key = config.sshPrivateKey, !key.isEmpty else { return [:] }
            let hostKey = (hostHomeDir as NSString).appendingPathComponent(sshKeyFile)
            let containerKey = (containerHomeDir as NSString).appendingPathComponent(sshKeyFile)
            let containerKnown = (containerHomeDir as NSString).appendingPathComponent(knownHostsFile)
            // OpenSSH refuses a private key whose file is group/world-readable, so write 0600.
            writeSecret(key.hasSuffix("\n") ? key : key + "\n", to: hostKey)
            // `IdentitiesOnly` forces use of exactly this key; `IdentityAgent=none` keeps ssh off any
            // ssh-agent (so an agent — e.g. 1Password's — is never consulted, whether reached via env
            // or a user `-F` config); `accept-new` trusts GitHub's host key on first connect and
            // records it in a writable known_hosts inside the sandbox — avoids bundling host keys that
            // GitHub periodically rotates.
            // Every path is single-quoted: `GIT_SSH_COMMAND` is word-split by the shell when git
            // invokes it, so an unquoted macOS home (`~/Library/Application Support/…`) would split
            // mid-path — ssh would read a truncated `-i` path and treat the rest as the hostname.
            var sshCommand =
                "ssh -i \(singleQuoted(containerKey)) -o IdentitiesOnly=yes -o IdentityAgent=none"
                + " -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=\(singleQuoted(containerKnown))"
            let extraConfig = [config.sshConfig, extraSSHConfig]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
            if !extraConfig.isEmpty {
                // The extra ssh config — the user's own (a custom Hostname/Port, a ProxyCommand…)
                // and/or the project's generated cloudflared stanza. Written to a
                // file ssh reads via `-F`, so its connectivity directives are honored. Identity/agent
                // are pinned on the command line above, which wins over anything the config sets
                // (first-obtained-value), so a stray `IdentityFile`/`IdentityAgent` here can't divert
                // Managed Git off its own key. Host-side, `-F` also replaces the `-F /dev/null` that
                // would otherwise shut out the user's real `~/.ssh/config`.
                let hostConfig = (hostHomeDir as NSString).appendingPathComponent(sshConfigFile)
                let containerConfig = (containerHomeDir as NSString).appendingPathComponent(sshConfigFile)
                writeSecret(extraConfig.hasSuffix("\n") ? extraConfig : extraConfig + "\n", to: hostConfig)
                sshCommand += " -F \(singleQuoted(containerConfig))"
            } else {
                // No user-supplied ssh config: pin ssh to its command-line options only, ignoring BOTH
                // the container's `/etc/ssh/ssh_config` AND any `~/.ssh/config`. Without this, a
                // `Host github.com` stanza in either — one a tool, `gh`, or the agent itself could write
                // into the bind-mounted home mid-session — would be honored, and a stray `IdentityFile`
                // there is added to ssh's identity list *even under `IdentitiesOnly`* (which only
                // suppresses agent-offered keys, not config/default IdentityFiles), diverting the push
                // off the Managed Git key onto whatever that file names. `IdentityAgent=none` already
                // covers an agent; `-F /dev/null` closes the config-file vector too. This makes the
                // sandbox ssh hermetic exactly like the host path (which previously appended this in
                // `provisionHost`); a user who needs real connectivity directives supplies them via the
                // "Extra OpenSSH config" setting, which takes the `-F <that file>` branch above instead.
                sshCommand += " -F /dev/null"
            }
            // `GIT_SSH_COMMAND` pins git's ssh to the Managed Git key for **every** remote (GitLab,
            // Bitbucket, self-hosted, …), not just github.com — Managed Git is the one git identity.
            // It governs only git's own ssh, so a standalone `ssh somehost` the agent/build runs is
            // unaffected; a host needing different connectivity uses the "Extra OpenSSH config" setting.
            env["GIT_SSH_COMMAND"] = sshCommand
            if let passphrase = config.sshPassphrase, !passphrase.isEmpty {
                // Encrypted key: OpenSSH can read the passphrase from an askpass helper instead of a
                // terminal. Write the passphrase to a 0600 file and a 0700 script that prints it,
                // then point ssh (and `ssh-keygen` when signing) at the script. `SSH_ASKPASS_REQUIRE
                // =force` makes OpenSSH ≥ 8.4 use askpass even with a tty, so the non-interactive
                // git/signing paths in the sandbox never block on a passphrase prompt.
                let hostPass = (hostHomeDir as NSString).appendingPathComponent(sshPassphraseFile)
                let containerPass = (containerHomeDir as NSString).appendingPathComponent(sshPassphraseFile)
                let hostAskpass = (hostHomeDir as NSString).appendingPathComponent(sshAskpassFile)
                let containerAskpass = (containerHomeDir as NSString).appendingPathComponent(sshAskpassFile)
                // One trailing newline: `cat` re-emits it and OpenSSH strips the single trailing
                // newline from askpass output, recovering the passphrase exactly.
                writeSecret(passphrase.hasSuffix("\n") ? passphrase : passphrase + "\n", to: hostPass)
                writeScript("#!/bin/sh\nexec cat \(singleQuoted(containerPass))\n", to: hostAskpass)
                env["SSH_ASKPASS"] = containerAskpass
                env["SSH_ASKPASS_REQUIRE"] = "force"
                // Some OpenSSH builds still gate askpass on a non-empty DISPLAY; harmless to set.
                env["DISPLAY"] = ":0"
            }
            if config.signsCommits {
                // SSH commit signing: ssh-keygen signs with the private key at `user.signingkey`.
                // Pin the signer to OpenSSH's ssh-keygen at its standard path. In the container this
                // just makes the default explicit (the image's `openssh-client` installs it there); the
                // payoff is host-side — when this env is used by `provisionHost`/host_exec, it overrides
                // a global `gpg.ssh.program` like 1Password's `op-ssh-sign`, which can't sign with this
                // key (it would fail the commit). Mirrors `commitSigning`'s same pin.
                gitConfig.append(("gpg.format", "ssh"))
                gitConfig.append(("gpg.ssh.program", "/usr/bin/ssh-keygen"))
                gitConfig.append(("user.signingkey", containerKey))
                gitConfig.append(("commit.gpgsign", "true"))
                gitConfig.append(("tag.gpgsign", "true"))
            }
            if config.gitForceSSH {
                // Restrict github.com to SSH: rewrite HTTPS remotes to scp-style SSH so even an
                // `https://github.com/…` origin pushes/fetches over the injected key. The subsection
                // (`git@github.com:`) is the substring between the first and last dot of the key.
                gitConfig.append(("url.git@github.com:.insteadOf", "https://github.com/"))
            }
            if config.ghForceSSH {
                // Force `gh`'s own git operations (clone/checkout, the push in `gh pr create`) onto
                // SSH via a minimal config in a dir we point `GH_CONFIG_DIR` at — the file-write
                // equivalent of `gh config set git_protocol ssh`.
                let hostGhDir = (hostHomeDir as NSString).appendingPathComponent(Self.ghConfigDir)
                let containerGhDir = (containerHomeDir as NSString).appendingPathComponent(Self.ghConfigDir)
                // The directory is a name the container can plant a link at: it is made a real
                // directory without following one, and the file is written only into that.
                if preparedDirectory(atPath: hostGhDir) {
                    let configPath = (hostGhDir as NSString).appendingPathComponent("config.yml")
                    writeSecret("git_protocol: ssh\n", to: configPath)
                }
                env["GH_CONFIG_DIR"] = containerGhDir
            }
            if let token = config.token, !token.isEmpty {
                // Optional: a PAT so `gh`'s API calls (and other GITHUB_TOKEN-aware tooling)
                // authenticate while `git` itself stays on SSH. `git` never reads these env vars, so
                // the SSH transport is unaffected — and no HTTPS credential helper is configured, so
                // git can't fall back to token-over-HTTPS.
                env["GH_TOKEN"] = token
                env["GITHUB_TOKEN"] = token
            }
        }

        if !gitConfig.isEmpty {
            env["GIT_CONFIG_COUNT"] = String(gitConfig.count)
            for (i, entry) in gitConfig.enumerated() {
                env["GIT_CONFIG_KEY_\(i)"] = entry.0
                env["GIT_CONFIG_VALUE_\(i)"] = entry.1
            }
        }
        return env
    }

    /// Provision the current GitHub credential config for a **host-side** `git` invocation that
    /// targets GitHub (a project clone, the `createPR` push) — as opposed to a sandbox. The app runs
    /// these on the host, inheriting the user's environment *and* their `~/.ssh/config`, so OpenSSH
    /// would otherwise fall back to the user's personal keys / agent — prompting for them — even when
    /// the user picked a Nucleic-managed / SSH key for GitHub. This writes the configured secret into
    /// a private 0700 temp dir and returns an env that pins `git`/`ssh` to *only* that key, hermetic
    /// from the user's ssh setup (see below). In token mode it returns the same HTTPS credential
    /// helper used in the sandbox.
    ///
    /// The caller MUST invoke `cleanup()` once the git command finishes, to shred the temp secret.
    /// Returns an empty env and a no-op cleanup when nothing is configured (mode `.none`/inactive) —
    /// leaving the host git operation to behave exactly as before.
    ///
    /// `session` is the explicit session context of a session-scoped delivery (the agent's
    /// `host_exec`): when the provisioned env carries a credential, one ``BrokerCredentialTap``
    /// event names that session and which kind of credential (never its value). Nucleic's own
    /// host git (clone, push, UI) passes no session and reports nothing.
    public static func provisionHost(
        _ config: GitHubCredentialConfig = .current(),
        session: SessionID? = nil
    ) -> (env: [String: String], cleanup: @Sendable () -> Void) {
        guard config.isActive else { return ([:], {}) }
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-githost-\(UUID().uuidString)")
        try? SecretFile.createDirectory(at: URL(fileURLWithPath: dir, isDirectory: true))
        // On the host the secret dir *is* the path the env references (no bind-mount remap), so the
        // host home and the "container" home are the same directory. `provision` already makes the
        // ssh command hermetic — `-F /dev/null` (no user config) or `-F <that file>` (user config) —
        // so the host inherits the same isolation from the user's `~/.ssh/config` / ssh-agent that the
        // sandbox gets, with no extra step here.
        let env = provision(config, hostHomeDir: dir, containerHomeDir: dir)
        if let session, let label = deliveryLabel(env: env) {
            BrokerCredentialTap.emit(session, label: label, consumer: "host_exec")
        }
        let cleanup: @Sendable () -> Void = { try? FileManager.default.removeItem(atPath: dir) }
        return (env, cleanup)
    }

    /// What a successful `provision` handed a session, as a trace label: the key it pinned git's ssh
    /// to, or the token it exported. nil when it delivered neither (mode `.none`, a missing secret).
    static func deliveryLabel(env: [String: String]) -> String? {
        if env["GIT_SSH_COMMAND"] != nil { return "github-ssh-key" }
        if env["GH_TOKEN"] != nil || env["GITHUB_TOKEN"] != nil { return "github-token" }
        return nil
    }

    /// Host-side **commit signing**. When signing is in effect for the configured key — always for a
    /// Nucleic-managed key (Nucleic's own git identity), or for a user `.ssh` key when they enabled
    /// "Sign commits with this SSH key" — write that key into a private 0700 temp dir and return the
    /// `git -c …` flags that make a host-side `git commit`/`git merge`/`git rebase` SSH-sign with it
    /// (`gpg.format=ssh`, `user.signingkey=<that key>`, `commit.gpgsign=true`, `tag.gpgsign=true`),
    /// plus any env needed to unlock a passphrase-protected `.ssh` key non-interactively. Returns
    /// empty flags + env and a no-op cleanup when signing is off or no usable key is configured, so a
    /// caller can splice the result in unconditionally.
    ///
    /// Distinct from `provisionHost`, which pins the *transport* key for clone/push: those operations
    /// create no commits, so the signing config it builds never reaches one. This is the piece the
    /// commit-creating host paths (nvrsion promote, WorktreeManager integrate) need — without it,
    /// Nucleic's own commits fall back to the host's ambient gitconfig, signing with the user's
    /// personal key (or, where Nucleic forces `commit.gpgsign=false`, not at all) instead of the
    /// configured Managed Git key. The flags are passed on the command line (not via `GIT_CONFIG_*`)
    /// so they compose cleanly with — and override — an existing `-c commit.gpgsign=false`.
    ///
    /// The caller MUST invoke `cleanup()` once the git command finishes, to shred the temp key.
    public static func commitSigning(
        _ config: GitHubCredentialConfig = .current()
    ) -> (flags: [String], env: [String: String], cleanup: @Sendable () -> Void) {
        guard config.signsCommits,
              let key = config.sshPrivateKey, !key.isEmpty
        else { return ([], [:], {}) }

        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-gitsign-\(UUID().uuidString)")
        try? SecretFile.createDirectory(at: URL(fileURLWithPath: dir, isDirectory: true))
        let keyPath = (dir as NSString).appendingPathComponent(sshKeyFile)
        // ssh-keygen signs with the private key at `user.signingkey`; OpenSSH needs it 0600.
        writeSecret(key.hasSuffix("\n") ? key : key + "\n", to: keyPath)

        var env: [String: String] = [:]
        if let passphrase = config.sshPassphrase, !passphrase.isEmpty {
            // Encrypted `.ssh` key: ssh-keygen reads the passphrase from an askpass helper, so the
            // headless signing path never blocks on a prompt (mirrors `provision`'s sandbox askpass).
            // Managed keys are passphrase-free, so this branch only ever runs for a user `.ssh` key.
            let passPath = (dir as NSString).appendingPathComponent(sshPassphraseFile)
            let askpassPath = (dir as NSString).appendingPathComponent(sshAskpassFile)
            writeSecret(passphrase.hasSuffix("\n") ? passphrase : passphrase + "\n", to: passPath)
            writeScript("#!/bin/sh\nexec cat \(singleQuoted(passPath))\n", to: askpassPath)
            env["SSH_ASKPASS"] = askpassPath
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = ":0"
        }

        let flags = [
            "-c", "gpg.format=ssh",
            // Pin the signer to OpenSSH's own ssh-keygen, hermetic from the user's global
            // `gpg.ssh.program`. A 1Password user (common — they're the reason `provision` pins
            // `IdentityAgent=none`) has `gpg.ssh.program` set to 1Password's `op-ssh-sign`, which
            // signs only with keys in *its* vault and rejects a raw private-key path outright
            // ("invalid ssh public key", "failed to write commit object"). Without this pin the
            // Managed Git key can't sign at all, and a key 1Password *does* hold would sign in its
            // place — a key Nucleic doesn't manage. Absolute path, matching `ManagedSSHKey.generate`.
            "-c", "gpg.ssh.program=/usr/bin/ssh-keygen",
            "-c", "user.signingkey=\(keyPath)",
            "-c", "commit.gpgsign=true",
            "-c", "tag.gpgsign=true",
        ]
        let cleanup: @Sendable () -> Void = { try? FileManager.default.removeItem(atPath: dir) }
        return (flags, env, cleanup)
    }

    /// How a host commit should behave when it is **not** signing with a configured key.
    public enum UnsignedFallback: Sendable {
        /// Leave signing to the repo's ambient git config. The worktree finalize/integrate default:
        /// a user who isn't on a managed key but signs with their *own* key keeps that signature.
        case ambient
        /// Force `commit.gpgsign=false`. The nvrsion trunk / repo-seed default: a per-edit land, a
        /// promotion, or the seed commit stays unsigned (fast, and never blocked or slowed by the
        /// user's ambient signing config) unless a managed key actually signs it.
        case forceOff
    }

    /// The full host-side commit configuration for the Managed Git identity: the `git -c …` flags
    /// (and any env) that make a host `git commit`/`merge`/`rebase` commit **as Nucleic, signed with
    /// the Nucleic-managed key**, plus the `cleanup()` that shreds the temp key. Wraps `commitSigning`
    /// (the key material) and adds the two things it doesn't:
    ///
    ///   • **Identity** — when a managed key is configured (`config.commitIdentity`), `user.name` is
    ///     set to the Managed Git identity (default "Nucleic", overridable in Settings), so the shipped
    ///     commit is attributed to Nucleic rather than the host user. The committer **email** is left on
    ///     the repo's own `user.email` by default (so GitHub can verify the commit against the account
    ///     whose signing key the managed key is); a Settings override forces a specific email. A user
    ///     `.ssh` key keeps the human's own identity entirely, so their attribution is unchanged.
    ///   • **No host-key fallback** — when a managed key is configured but can't sign right now (its
    ///     private half isn't loadable), the commit is left explicitly UNSIGNED (`commit.gpgsign=
    ///     false`) rather than silently falling through to the host's ambient `user.signingkey` — the
    ///     user's personal / "host" key. This is the fix for autoship commits appearing signed by the
    ///     host key: once a Nucleic-managed key is chosen, a harness commit signs with THAT key or not
    ///     at all, never with the host's key.
    ///
    /// `unsignedFallback` picks what a *non-managed* mode does when it isn't signing: `.ambient`
    /// (leave it to the repo config — the worktree default) or `.forceOff` (deterministically
    /// unsigned — the nvrsion / repo-seed default). For `.none`/`.token` with `.ambient` this returns
    /// empty flags, so a caller can splice the result in unconditionally with no behavior change.
    ///
    /// The caller MUST invoke `cleanup()` once the git command finishes, to shred the temp key.
    public static func commitConfig(
        _ config: GitHubCredentialConfig = .current(),
        unsignedFallback: UnsignedFallback = .ambient
    ) -> (flags: [String], env: [String: String], cleanup: @Sendable () -> Void) {
        var flags: [String] = []
        if let identity = config.commitIdentity {
            flags += ["-c", "user.name=\(identity.name)"]
            // Only override the email when the user set an explicit one; otherwise leave the commit on
            // the repo's own `user.email`, so it's attributed to / verifiable against their account.
            if let email = identity.email {
                flags += ["-c", "user.email=\(email)"]
            }
        }
        let (signFlags, env, cleanup) = commitSigning(config)
        if !signFlags.isEmpty {
            flags += signFlags
        } else if config.mode == .managed {
            // A managed key is Nucleic's own identity, but its private half isn't loadable right now,
            // so it can't sign. Never let the host's ambient signing key sign in its place — leave the
            // commit unsigned. This is the guard that keeps a managed-key project off the host key.
            gitCredentialLog.error(
                "Managed Git key is configured but unavailable to sign; committing UNSIGNED rather than with the host key.")
            flags += ["-c", "commit.gpgsign=false"]
        } else if unsignedFallback == .forceOff {
            // Non-managed, not signing, and the caller wants a deterministically unsigned commit.
            flags += ["-c", "commit.gpgsign=false"]
        }
        return (flags, env, cleanup)
    }

    /// Write `contents` to `path` with 0600 permissions, enforcing the mode even if the file
    /// already existed (a prior turn's copy). Best-effort, matching the credential-export path.
    ///
    /// A sandbox home is a directory the container can write, so a name under it may be a link or a
    /// special file the container planted. Such an entry is removed (the link itself, never its
    /// target, and never opened), and the file is written by a temporary file in the same
    /// directory renamed over the name (`SecretFile.write`, which sets 0600 on the file before the
    /// rename), so a name is replaced and never written through and no permission change reaches
    /// a link's target.
    private static func writeSecret(_ contents: String, to path: String) {
        guard clearedForWrite(path) else { return }
        _ = try? SecretFile.write(Data(contents.utf8), to: URL(fileURLWithPath: path))
    }

    /// Like `writeSecret` but 0700 — the file is meant to be executed (the askpass helper). Same
    /// replace-by-rename rule: the temporary file is created 0700 and renamed over the name.
    private static func writeScript(_ contents: String, to path: String) {
        guard clearedForWrite(path) else { return }
        #if os(Windows)
        _ = try? SecretFile.write(Data(contents.utf8), to: URL(fileURLWithPath: path))
        #else
        let url = URL(fileURLWithPath: path)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o700))
        guard descriptor >= 0 else { return }
        let data = Data(contents.utf8)
        var written = fchmod(descriptor, mode_t(0o700)) == 0
        if written {
            written = data.withUnsafeBytes { buffer -> Bool in
                var offset = 0
                while offset < buffer.count {
                    let count = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                    if count < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += count
                }
                return true
            }
        }
        let closed = close(descriptor) == 0
        if written && closed && rename(temporary, path) == 0 { return }
        _ = unlink(temporary)
        #endif
    }

    /// Whether `path` can be written by replacing it: a name that is absent or a regular file is
    /// left for the write to replace; a symbolic link or any other kind (a FIFO, a socket, a
    /// directory) is removed first, unread and unfollowed, and one line from a closed vocabulary (the
    /// file's own name, one of the constants above; no path, no content) says so. False when such an
    /// entry could not be removed.
    private static func clearedForWrite(_ path: String) -> Bool {
        switch ClaudeSessionHomeScrub.entryKind(atPath: path) {
        case .absent, .regularFile:
            return true
        case .symlink, .other:
            return removedEntry(atPath: path)
        }
    }

    /// Removes the directory entry at `path` itself and logs it; true when the name is gone.
    private static func removedEntry(atPath path: String) -> Bool {
        try? FileManager.default.removeItem(atPath: path)
        let gone = ClaudeSessionHomeScrub.entryKind(atPath: path) == .absent
        if gone {
            let name = (path as NSString).lastPathComponent
            gitCredentialLog.notice(
                "Managed Git provisioning: removed a link or special entry at \(name, privacy: .public)")
        }
        return gone
    }

    /// Makes `path` a real directory without following anything: a name that is absent is created
    /// (a non-recursive create, which fails on an existing name rather than following it); a real
    /// directory is kept; a symbolic link or any other kind is removed first (the link itself) and
    /// the directory created in its place. True when a real directory is there afterwards.
    private static func preparedDirectory(atPath path: String) -> Bool {
        func isRealDirectory() -> Bool {
            guard ClaudeSessionHomeScrub.entryKind(atPath: path) == .other else { return false }
            // Not a link (`lstat`), so what `fileExists` reports is this entry's own kind.
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        if isRealDirectory() { return true }
        if ClaudeSessionHomeScrub.entryKind(atPath: path) != .absent {
            guard removedEntry(atPath: path) else { return false }
        }
        try? FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: false)
        return isRealDirectory()
    }

    /// Single-quote a string for safe interpolation into a `/bin/sh` script. The only interpolated
    /// value is a Nucleic-controlled path, but quoting keeps it correct regardless of its contents.
    private static func singleQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
