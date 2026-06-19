import Foundation
import Security

// MARK: - GitHub credentials for sandboxed sessions
//
// An app-level choice of how a sandboxed agent's `git` / `gh` reach GitHub: nothing, an
// HTTPS personal access token, or an SSH key (optionally used to sign commits too). One
// setting for every sandbox — per-session containers and the shared Nucleic Control
// container alike. The *mode* and the sign-commits flag live in `UserDefaults`; the actual
// secret (token or private key) lives in the login Keychain, never in defaults and never on
// a command line.
//
// Provisioning is host-side and mirrors `SessionController.exportLoginCredentials`: the
// secret files are written into the session's bind-mounted claude-home (0600), and the
// container's git/ssh are pointed at them via environment variables. Nothing is `container
// exec`'d in; the files refresh each turn, so changing the secret takes effect on the next
// turn without recreating the container.

/// How a sandboxed session authenticates to GitHub. App-level — one choice for all sandboxes.
public enum GitHubAuthMode: String, Sendable, Codable, CaseIterable, Identifiable {
    /// No credentials injected — git/gh reach only public repos (today's behavior).
    case none
    /// An HTTPS personal access token, injected as a git credential for github.com and as
    /// `GITHUB_TOKEN`/`GH_TOKEN` for the `gh` CLI.
    case token
    /// An SSH private key, injected at a known path with `GIT_SSH_COMMAND` pointed at it.
    case ssh

    public var id: String { rawValue }
}

/// App-wide GitHub-credential preferences persisted in `UserDefaults`. Keys (and the
/// Keychain accounts) live here so `NucleicCore` and the SwiftUI settings layer agree on
/// them. The secrets themselves are in `GitHubCredentialStore` (Keychain).
public enum GitHubCredentialSettings {
    /// Selected `GitHubAuthMode` (raw value). Absent/invalid → `.none`.
    public static let authModeKey = "nucleic.github.authMode"
    /// Whether to SSH-sign commits with the configured SSH key. Only meaningful in `.ssh` mode.
    public static let signCommitsKey = "nucleic.github.signCommitsSSH"
    /// Force the `gh` CLI to use SSH for git operations (`gh config set git_protocol ssh`). Only
    /// meaningful in `.ssh` mode (it needs the injected key). Off by default.
    public static let ghForceSSHKey = "nucleic.github.ghForceSSH"
    /// Restrict `git` to SSH for github.com — rewrite `https://github.com/` remotes to SSH so even
    /// an HTTPS remote pushes/fetches over the injected key. Only meaningful in `.ssh` mode. Off by
    /// default.
    public static let gitForceSSHKey = "nucleic.github.gitForceSSH"

    public static var authMode: GitHubAuthMode {
        GitHubAuthMode(rawValue: UserDefaults.standard.string(forKey: authModeKey) ?? "") ?? .none
    }

    public static var signCommitsWithSSHKey: Bool {
        UserDefaults.standard.bool(forKey: signCommitsKey)
    }

    public static var ghForceSSH: Bool { UserDefaults.standard.bool(forKey: ghForceSSHKey) }
    public static var gitForceSSH: Bool { UserDefaults.standard.bool(forKey: gitForceSSHKey) }
}

/// Stores the GitHub secrets (HTTPS token, SSH private key) in the login Keychain, following
/// the same generic-password pattern as `HostIdentityStore`. Secrets are kept out of
/// `UserDefaults` and never logged or passed on a command line.
public enum GitHubCredentialStore {
    private static let tokenAccount = "com.nucleic.github.token"
    private static let sshKeyAccount = "com.nucleic.github.sshPrivateKey"

    public static func loadToken() -> String? { readString(tokenAccount) }
    public static func saveToken(_ value: String) { write(tokenAccount, value) }
    public static func deleteToken() { delete(tokenAccount) }

    public static func loadSSHPrivateKey() -> String? { readString(sshKeyAccount) }
    public static func saveSSHPrivateKey(_ value: String) { write(sshKeyAccount, value) }
    public static func deleteSSHPrivateKey() { delete(sshKeyAccount) }

    // MARK: Keychain primitives

    private static func readString(_ account: String) -> String? {
        guard let data = read(account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func read(_ account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func write(_ account: String, _ value: String) {
        delete(account)
        SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ] as CFDictionary, nil)
    }

    private static func delete(_ account: String) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }
}

/// A resolved snapshot of the app-level GitHub credential config — the mode, the secret, and
/// the sign-commits flag — ready to provision into a sandbox. Kept separate from the global
/// stores so the provisioning logic is pure and unit-testable.
public struct GitHubCredentialConfig: Sendable, Equatable {
    public var mode: GitHubAuthMode
    public var token: String?
    public var sshPrivateKey: String?
    public var signCommits: Bool
    /// Force `gh` to use SSH for git operations (`git_protocol ssh`). Applied only in `.ssh` mode.
    public var ghForceSSH: Bool
    /// Rewrite github.com HTTPS remotes to SSH for `git`. Applied only in `.ssh` mode.
    public var gitForceSSH: Bool

    public init(
        mode: GitHubAuthMode,
        token: String? = nil,
        sshPrivateKey: String? = nil,
        signCommits: Bool = false,
        ghForceSSH: Bool = false,
        gitForceSSH: Bool = false
    ) {
        self.mode = mode
        self.token = token
        self.sshPrivateKey = sshPrivateKey
        self.signCommits = signCommits
        self.ghForceSSH = ghForceSSH
        self.gitForceSSH = gitForceSSH
    }

    /// Read the live app-level config from `UserDefaults` + the Keychain.
    public static func current() -> GitHubCredentialConfig {
        GitHubCredentialConfig(
            mode: GitHubCredentialSettings.authMode,
            token: GitHubCredentialStore.loadToken(),
            sshPrivateKey: GitHubCredentialStore.loadSSHPrivateKey(),
            signCommits: GitHubCredentialSettings.signCommitsWithSSHKey,
            ghForceSSH: GitHubCredentialSettings.ghForceSSH,
            gitForceSSH: GitHubCredentialSettings.gitForceSSH)
    }

    /// True when the selected mode actually has a usable secret behind it.
    public var isActive: Bool {
        switch mode {
        case .none: return false
        case .token: return !(token ?? "").isEmpty
        case .ssh: return !(sshPrivateKey ?? "").isEmpty
        }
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

    /// Provision `config` for a sandbox whose home is `hostHomeDir` on the host (where files
    /// are written) and `containerHomeDir` as seen from inside the container (where the env
    /// vars reference them — equal to the host path when the home is bind-mounted at its
    /// identical path, as for the shared control container). Returns the env to merge into the
    /// container exec environment; `[:]` when nothing is configured.
    @discardableResult
    public static func provision(
        _ config: GitHubCredentialConfig,
        hostHomeDir: String,
        containerHomeDir: String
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

        case .ssh:
            guard let key = config.sshPrivateKey, !key.isEmpty else { return [:] }
            let hostKey = (hostHomeDir as NSString).appendingPathComponent(sshKeyFile)
            let containerKey = (containerHomeDir as NSString).appendingPathComponent(sshKeyFile)
            let containerKnown = (containerHomeDir as NSString).appendingPathComponent(knownHostsFile)
            // OpenSSH refuses a private key whose file is group/world-readable, so write 0600.
            writeSecret(key.hasSuffix("\n") ? key : key + "\n", to: hostKey)
            // `IdentitiesOnly` forces use of exactly this key; `accept-new` trusts GitHub's host
            // key on first connect and records it in a writable known_hosts inside the sandbox —
            // avoids bundling host keys that GitHub periodically rotates.
            env["GIT_SSH_COMMAND"] =
                "ssh -i \(containerKey) -o IdentitiesOnly=yes"
                + " -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=\(containerKnown)"
            if config.signCommits {
                // SSH commit signing: ssh-keygen signs with the private key at `user.signingkey`.
                gitConfig.append(("gpg.format", "ssh"))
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
                try? FileManager.default.createDirectory(
                    atPath: hostGhDir, withIntermediateDirectories: true)
                let configPath = (hostGhDir as NSString).appendingPathComponent("config.yml")
                writeSecret("git_protocol: ssh\n", to: configPath)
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

    /// Write `contents` to `path` with 0600 permissions, enforcing the mode even if the file
    /// already existed (a prior turn's copy). Best-effort, matching the credential-export path.
    private static func writeSecret(_ contents: String, to path: String) {
        let fm = FileManager.default
        fm.createFile(
            atPath: path, contents: Data(contents.utf8),
            attributes: [.posixPermissions: 0o600])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }
}
