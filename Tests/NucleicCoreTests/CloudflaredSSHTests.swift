import Foundation
import Testing

@testable import NucleicCore

@Suite("SSH over cloudflared")
struct CloudflaredSSHTests {

    /// A fresh temp dir standing in for a session's bind-mounted claude-home.
    private func tempHome() -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-cfssh-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sshConfigPath(_ home: String) -> String {
        ((home as NSString).appendingPathComponent(".ssh") as NSString)
            .appendingPathComponent("config")
    }

    // MARK: - origin → host

    @Test func parsesSSHRemotesIntoABareHost() {
        let cases: [(String, String)] = [
            ("git@github.com:AbkSLM/Nucleic.git", "github.com"),
            ("  git@box.example.com:repos/thing.git\n", "box.example.com"),
            ("box.example.com:repos/thing.git", "box.example.com"),
            ("ssh://git@box.example.com/repos/thing.git", "box.example.com"),
            ("ssh://git@box.example.com:2222/repos/thing.git", "box.example.com"),
            ("SSH://box.example.com/thing", "box.example.com"),
            ("ssh://git@[2001:db8::1]:22/thing.git", "2001:db8::1"),
        ]
        for (url, host) in cases {
            #expect(CloudflaredSSH.sshHost(fromRemoteURL: url) == host, "\(url)")
        }
    }

    @Test func rejectsRemotesWithNoSSHHostToTunnel() {
        // https/git/local remotes have no ssh host — the checkbox says so rather than writing a
        // stanza that would match nothing (or, worse, match a garbage pattern).
        for url in [
            "https://github.com/AbkSLM/Nucleic.git",
            "http://example.com/repo.git",
            "git://example.com/repo.git",
            "/srv/git/repo.git",
            "../sibling-repo",
            "",
            "   ",
            "git@:repo.git",
            "git@ho st.com:repo.git",
            "git@*:repo.git",
        ] {
            #expect(CloudflaredSSH.sshHost(fromRemoteURL: url) == nil, "\(url)")
        }
    }

    // MARK: - stanza

    @Test func stanzaProxiesTheHostThroughCloudflared() {
        let stanza = CloudflaredSSH.configStanza(host: "box.example.com")
        #expect(stanza == "Host box.example.com\n\tProxyCommand \(CloudflaredSSH.binaryPath)"
            + " access ssh --hostname %h\n")
        // The absolute path is the one the runtime install writes to.
        #expect(CloudflaredSSH.binaryPath == "/usr/local/bin/cloudflared")
    }

    // MARK: - ~/.ssh/config

    @Test func writesTheStanzaIntoTheAgentsOwnSSHConfig() throws {
        let home = tempHome()
        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: home)

        let path = sshConfigPath(home)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text.contains("Host box.example.com"))
        #expect(text.contains("ProxyCommand /usr/local/bin/cloudflared access ssh --hostname %h"))
        // OpenSSH refuses a group/world-writable config, so both the file and its dir are locked down.
        let fm = FileManager.default
        #expect(try fm.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        let dir = (home as NSString).appendingPathComponent(".ssh")
        #expect(try fm.attributesOfItem(atPath: dir)[.posixPermissions] as? Int == 0o700)
    }

    @Test func rewriteReplacesOnlyItsOwnBlockAndIsIdempotent() throws {
        let home = tempHome()
        let path = sshConfigPath(home)
        let foreign = "Host other\n  User someone\n"
        try FileManager.default.createDirectory(
            atPath: (home as NSString).appendingPathComponent(".ssh"),
            withIntermediateDirectories: true)
        try foreign.write(toFile: path, atomically: true, encoding: .utf8)

        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "one.example.com"), homeDir: home)
        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "two.example.com"), homeDir: home)

        let text = try String(contentsOfFile: path, encoding: .utf8)
        // Repointing origin moves the stanza rather than stacking a second one.
        #expect(text.contains("Host two.example.com"))
        #expect(!text.contains("Host one.example.com"))
        #expect(text.components(separatedBy: CloudflaredSSH.blockBegin).count == 2)
        // Whatever else was in the file is untouched.
        #expect(text.contains("Host other"))
        #expect(text.contains("User someone"))
    }

    @Test func turningItOffRemovesTheBlockAndKeepsTheRest() throws {
        let home = tempHome()
        let path = sshConfigPath(home)
        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: home)

        // A file that was nothing but our block goes away entirely.
        CloudflaredSSH.writeUserSSHConfig(stanza: nil, homeDir: home)
        #expect(!FileManager.default.fileExists(atPath: path))

        // A file with the user's own content keeps it, minus our block.
        try "Host other\n  User someone\n".write(toFile: path, atomically: true, encoding: .utf8)
        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: home)
        CloudflaredSSH.writeUserSSHConfig(stanza: nil, homeDir: home)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text.contains("Host other"))
        #expect(!text.contains("cloudflared"))
    }

    @Test func offWithNoExistingConfigWritesNothing() {
        let home = tempHome()
        CloudflaredSSH.writeUserSSHConfig(stanza: nil, homeDir: home)
        // The common case (the flag off) must not litter every sandbox home with a `.ssh` dir.
        #expect(!FileManager.default.fileExists(
            atPath: (home as NSString).appendingPathComponent(".ssh")))
    }

    // MARK: - Managed Git's `-F` config

    @Test func stanzaRidesAlongInManagedGitsSSHConfig() throws {
        let home = tempHome()
        let containerHome = "/root/.claude"
        let fakeKey = "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----"
        let env = GitHubCredentialProvisioner.provision(
            GitHubCredentialConfig(
                mode: .managed, sshPrivateKey: fakeKey,
                sshConfig: "Host github.com\n  Port 443"),
            hostHomeDir: home, containerHomeDir: containerHome,
            extraSSHConfig: CloudflaredSSH.configStanza(host: "box.example.com"))

        // git's ssh is pointed at the file (not the hermetic /dev/null) and keeps its pinned identity.
        let cmd = try #require(env["GIT_SSH_COMMAND"])
        let containerConfig = (containerHome as NSString)
            .appendingPathComponent(GitHubCredentialProvisioner.sshConfigFile)
        #expect(cmd.contains("-F '\(containerConfig)'"))
        #expect(cmd.contains("IdentitiesOnly=yes"))

        let text = try String(
            contentsOfFile: (home as NSString)
                .appendingPathComponent(GitHubCredentialProvisioner.sshConfigFile),
            encoding: .utf8)
        // The user's own config comes first — appending ours can't swallow global directives it
        // opens with into our `Host` block.
        let userIndex = try #require(text.range(of: "Port 443")).lowerBound
        let ourIndex = try #require(text.range(of: "ProxyCommand")).lowerBound
        #expect(userIndex < ourIndex)
        #expect(text.contains("Host box.example.com"))
    }

    @Test func stanzaAloneStillGetsAConfigFile() throws {
        let home = tempHome()
        // No user "Extra OpenSSH config" — the cloudflared stanza alone must still take the `-F`
        // branch instead of the `-F /dev/null` one, or git would never see the ProxyCommand.
        let fakeKey = "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----"
        let env = GitHubCredentialProvisioner.provision(
            GitHubCredentialConfig(mode: .managed, sshPrivateKey: fakeKey),
            hostHomeDir: home, containerHomeDir: home,
            extraSSHConfig: CloudflaredSSH.configStanza(host: "box.example.com"))
        #expect(env["GIT_SSH_COMMAND"]?.contains("-F /dev/null") != true)
        let text = try String(
            contentsOfFile: (home as NSString)
                .appendingPathComponent(GitHubCredentialProvisioner.sshConfigFile),
            encoding: .utf8)
        #expect(text.contains("ProxyCommand /usr/local/bin/cloudflared access ssh --hostname %h"))
    }

    // MARK: - install

    @Test func installScriptIsIdempotentAndArchAware() {
        let script = CloudflaredSSH.installScript()
        // Already installed ⇒ exits before spending a download.
        #expect(script.contains("[ -x /usr/local/bin/cloudflared ] && exit 0"))
        #expect(script.contains("uname -m"))
        #expect(script.contains("cloudflared-linux-$arch"))
        #expect(script.contains(CloudflaredSSH.version))
        // Downloads to a temp name and renames, so an interrupted fetch leaves nothing `test -x`
        // would later accept as installed.
        #expect(script.contains("mv -f \"$tmp\" /usr/local/bin/cloudflared"))
        // The URL must land on the curl's own line — the `\` before it in the Swift literal is a
        // *Swift* line continuation, so a regression there would leave the shell a bare URL to run.
        let curl = script.split(separator: "\n").first { $0.contains("curl ") }
        #expect(curl?.contains("https://github.com/cloudflare/cloudflared/releases/download/") == true)
    }

    // MARK: - persistence

    @Test func flagRoundTripsAndLegacyRowsDefaultOff() throws {
        let data = try JSONEncoder().encode(
            ProjectSandbox(enabled: true, sshOverCloudflared: true))
        #expect(try JSONDecoder().decode(ProjectSandbox.self, from: data).sshOverCloudflared)
        // A sandbox persisted before the field existed decodes to off, not to a decode failure
        // (the store decodes with `try?`, so a strict miss would drop the whole config).
        let legacy = Data(#"{"enabled":true,"idleTimeoutSeconds":900}"#.utf8)
        #expect(try JSONDecoder().decode(ProjectSandbox.self, from: legacy).sshOverCloudflared == false)
    }
}
