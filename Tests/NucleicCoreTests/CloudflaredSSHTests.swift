import Foundation
import HydrangeaRuntime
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

    // MARK: - names the container planted (E1, round 3)

    #if !os(Windows)
    private final class LogRecorder: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append(message) }
        }
        /// A `Bool`, so a failure never prints the text it looked for.
        func mentions(_ text: String) -> Bool { lines.contains { $0.contains(text) } }
    }

    /// Whether any regular file under `root` holds `needle` (links are not followed).
    private func someFile(under root: String, contains needle: Data) -> Bool {
        let names = FileManager.default.enumerator(atPath: root)?.allObjects as? [String] ?? []
        return names.contains { name in
            let path = (root as NSString).appendingPathComponent(name)
            guard ClaudeSessionHomeScrub.entryKind(atPath: path) == .regularFile,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path))
            else { return false }
            return data.range(of: needle) != nil
        }
    }

    private static let removedAtSSH = "SSH config: removed a link or special entry at .ssh"
    private static let removedAtConfig = "SSH config: removed a link or special entry at .ssh/config"

    @Test("A link planted at .ssh/config is removed unread: its target is byte-identical, its content appears nowhere in the home, and the home's config is ours alone",
          arguments: [true, false])
    func aLinkAtConfigIsNotFollowed(withStanza: Bool) throws {
        let home = tempHome()
        let host = tempHome()
        defer {
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: host)
        }
        let secret = Data("SENT-host-file-\(UUID().uuidString)".utf8)
        let target = (host as NSString).appendingPathComponent("host-credentials")
        try secret.write(to: URL(fileURLWithPath: target))
        let sshDir = (home as NSString).appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(atPath: sshDir, withIntermediateDirectories: true)
        let config = sshConfigPath(home)
        try FileManager.default.createSymbolicLink(atPath: config, withDestinationPath: target)
        let log = LogRecorder()

        CloudflaredSSH.writeUserSSHConfig(
            stanza: withStanza ? CloudflaredSSH.configStanza(host: "box.example.com") : nil,
            homeDir: home, log: log)

        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == secret)
        #expect(!someFile(under: home, contains: secret))
        if withStanza {
            // A regular file now, holding only our block.
            #expect(ClaudeSessionHomeScrub.entryKind(atPath: config) == .regularFile)
            let text = try String(contentsOfFile: config, encoding: .utf8)
            #expect(text == CloudflaredSSH.managedBlock(
                CloudflaredSSH.configStanza(host: "box.example.com")))
        } else {
            #expect(ClaudeSessionHomeScrub.entryKind(atPath: config) == .absent)
        }
        #expect(log.lines == [Self.removedAtConfig])
        #expect(!log.mentions(home) && !log.mentions(host))
    }

    @Test("A link planted at .ssh is removed, never followed: nothing is written into its target directory, whose own config is byte-identical",
          arguments: [true, false])
    func aLinkAtSSHIsNotFollowed(withStanza: Bool) throws {
        let home = tempHome()
        let host = tempHome()
        defer {
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: host)
        }
        let secret = Data("SENT-host-ssh-\(UUID().uuidString)".utf8)
        let targetDirectory = (host as NSString).appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(
            atPath: targetDirectory, withIntermediateDirectories: true)
        let targetConfig = (targetDirectory as NSString).appendingPathComponent("config")
        try secret.write(to: URL(fileURLWithPath: targetConfig))
        let sshDir = (home as NSString).appendingPathComponent(".ssh")
        try FileManager.default.createSymbolicLink(atPath: sshDir, withDestinationPath: targetDirectory)
        let log = LogRecorder()

        CloudflaredSSH.writeUserSSHConfig(
            stanza: withStanza ? CloudflaredSSH.configStanza(host: "box.example.com") : nil,
            homeDir: home, log: log)

        #expect(try Data(contentsOf: URL(fileURLWithPath: targetConfig)) == secret)
        #expect(try FileManager.default.contentsOfDirectory(atPath: targetDirectory) == ["config"])
        #expect(!someFile(under: home, contains: secret))
        if withStanza {
            // A real directory now, with a config of ours in it.
            #expect(ClaudeSessionHomeScrub.entryKind(atPath: sshDir) == .other)
            #expect(ClaudeSessionHomeScrub.entryKind(atPath: sshConfigPath(home)) == .regularFile)
            #expect(try String(contentsOfFile: sshConfigPath(home), encoding: .utf8)
                == CloudflaredSSH.managedBlock(CloudflaredSSH.configStanza(host: "box.example.com")))
        } else {
            #expect(ClaudeSessionHomeScrub.entryKind(atPath: sshDir) == .absent)
        }
        #expect(log.lines == [Self.removedAtSSH])
        #expect(!log.mentions(home) && !log.mentions(host))
    }

    @Test("A FIFO at .ssh/config or at .ssh is removed without being opened: the call returns, and ours replaces it",
          .timeLimit(.minutes(1)))
    func aFifoIsRemovedWithoutBeingOpened() throws {
        let atConfig = tempHome()
        defer { try? FileManager.default.removeItem(atPath: atConfig) }
        try FileManager.default.createDirectory(
            atPath: (atConfig as NSString).appendingPathComponent(".ssh"),
            withIntermediateDirectories: true)
        #expect(mkfifo(sshConfigPath(atConfig), 0o600) == 0)
        let configLog = LogRecorder()
        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: atConfig,
            log: configLog)
        #expect(ClaudeSessionHomeScrub.entryKind(atPath: sshConfigPath(atConfig)) == .regularFile)
        #expect(configLog.lines == [Self.removedAtConfig])

        let atSSH = tempHome()
        defer { try? FileManager.default.removeItem(atPath: atSSH) }
        let sshDir = (atSSH as NSString).appendingPathComponent(".ssh")
        #expect(mkfifo(sshDir, 0o600) == 0)
        let sshLog = LogRecorder()
        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: atSSH,
            log: sshLog)
        #expect(ClaudeSessionHomeScrub.entryKind(atPath: sshConfigPath(atSSH)) == .regularFile)
        #expect(sshLog.lines == [Self.removedAtSSH])
    }

    @Test("A directory at .ssh/config is removed as the scrub removes such entries, and ours replaces it")
    func aDirectoryAtConfigIsRemoved() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(
            atPath: (sshConfigPath(home) as NSString).appendingPathComponent("inner"),
            withIntermediateDirectories: true)
        let log = LogRecorder()

        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: home, log: log)

        #expect(ClaudeSessionHomeScrub.entryKind(atPath: sshConfigPath(home)) == .regularFile)
        #expect(log.lines == [Self.removedAtConfig])
    }

    @Test("An ordinary config logs nothing and keeps its foreign lines and modes (the link guard changes nothing for it)")
    func anOrdinaryConfigIsHandledAsBefore() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let sshDir = (home as NSString).appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(
            atPath: sshDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try "Host other\n  User someone\n".write(
            toFile: sshConfigPath(home), atomically: true, encoding: .utf8)
        let log = LogRecorder()

        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: home, log: log)

        let text = try String(contentsOfFile: sshConfigPath(home), encoding: .utf8)
        #expect(text == "Host other\n  User someone\n"
            + CloudflaredSSH.managedBlock(CloudflaredSSH.configStanza(host: "box.example.com")))
        let attributes = try FileManager.default.attributesOfItem(atPath: sshConfigPath(home))
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(log.lines.isEmpty)
    }

    @Test("A config larger than the read bound is left exactly as it is, and one closed line says so")
    func anOversizedConfigIsLeftUntouched() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(
            atPath: (home as NSString).appendingPathComponent(".ssh"),
            withIntermediateDirectories: true)
        let big = Data(repeating: UInt8(ascii: "#"), count: CloudflaredSSH.configReadLimit + 1)
        try big.write(to: URL(fileURLWithPath: sshConfigPath(home)))
        let log = LogRecorder()

        CloudflaredSSH.writeUserSSHConfig(
            stanza: CloudflaredSSH.configStanza(host: "box.example.com"), homeDir: home, log: log)
        CloudflaredSSH.writeUserSSHConfig(stanza: nil, homeDir: home, log: log)

        #expect(try Data(contentsOf: URL(fileURLWithPath: sshConfigPath(home))) == big)
        let line = "SSH config: left unchanged (too large or not readable as a regular file)"
        #expect(log.lines == [line, line])
        #expect(!log.mentions(home))
    }
    #endif
}
