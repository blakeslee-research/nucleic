import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if !os(Windows)
/// The Codex and Grok login files under a session home, which the container (assumed hostile) can
/// replace at any name with a link, a FIFO or a directory: the agent directory is used only while it
/// is a real directory, a login file is read without following a link, without blocking and within
/// 1 MiB, written by replacing the directory entry, and removed by `unlink` of the entry itself.
///
/// Every credential below is a sentinel built at run time and looks like no real credential; no
/// assertion prints one (each is reduced to a `Bool` first), the log is captured through an injected
/// sink, and nothing touches the real `~/.codex` or `~/.grok` (the "user home" is a temp directory).
/// A FIFO case runs its work on a plain thread under a bound and releases a stuck thread by opening
/// the FIFO's other end.
@Suite("Agent login files under a session home: links, FIFOs, directories")
struct AgentLoginFileLinkTests {
    private static let tag = "abcd1234"
    private static let prefix = "Agent home \(tag):"

    private final class LogRecorder: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append(message) }
        }
        func mentions(_ text: String) -> Bool { lines.contains { $0.contains(text) } }
    }

    // MARK: - Sentinel logins

    /// A Codex login that `CodexAuthFile` accepts and orders by `last_refresh`.
    private static func codexLogin(marker: String, lastRefresh: String = "2026-07-09T10:00:00Z") -> String {
        let object: [String: Any] = [
            "tokens": ["refresh_token": marker, "access_token": "SENT-access-\(marker)"],
            "last_refresh": lastRefresh,
        ]
        return String(
            data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            encoding: .utf8)!
    }

    /// A Grok login that `GrokAuthFile` accepts and orders by `expires_at`.
    private static func grokLogin(
        marker: String, expiresAt: String = "2026-08-09T12:00:00Z",
        extraScopes: [String: Any] = [:]
    ) -> String {
        let entry: [String: Any] = [
            "key": marker, "access_token": marker, "refresh_token": "SENT-refresh-\(marker)",
            "expires_at": expiresAt, "create_time": "2026-08-09T11:00:00Z",
            "user_id": "user-1", "auth_mode": "oidc",
        ]
        var root: [String: Any] = [GrokCredentialFormat.xaiScopeID: entry]
        for (scope, value) in extraScopes { root[scope] = value }
        return String(
            data: try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]),
            encoding: .utf8)!
    }

    private static func sentinel(_ label: String) -> String { "SENT-\(label)-\(UUID().uuidString)" }

    // MARK: - Fixture

    /// `<root>/user` is the user's home (with `.codex` and `.grok`, each holding a login and a
    /// config file), `<root>/sessions/sess/claude-home` the session home, `<root>/other` a place for
    /// files the container must not be able to make us read or change.
    private struct Fixture {
        let root: URL
        let userHome: URL
        let home: URL
        let other: URL
        let codexMarker = AgentLoginFileLinkTests.sentinel("codex-user")
        let grokMarker = AgentLoginFileLinkTests.sentinel("grok-user")

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent(
                "nucleic-agent-login-links-\(UUID().uuidString)", isDirectory: true)
            userHome = root.appendingPathComponent("user", isDirectory: true)
            home = root.appendingPathComponent("sessions/sess/claude-home", isDirectory: true)
            other = root.appendingPathComponent("other", isDirectory: true)
            for directory in [
                userHome.appendingPathComponent(".codex"), userHome.appendingPathComponent(".grok"),
                home, other,
            ] {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data(AgentLoginFileLinkTests.codexLogin(marker: codexMarker).utf8)
                .write(to: URL(fileURLWithPath: userCodexAuth))
            try Data(AgentLoginFileLinkTests.grokLogin(marker: grokMarker).utf8)
                .write(to: URL(fileURLWithPath: userGrokAuth))
            for name in [".codex", ".grok"] {
                try Data("config".utf8).write(
                    to: userHome.appendingPathComponent(name).appendingPathComponent("config.toml"))
            }
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        var userCodexAuth: String { userHome.path + "/.codex/auth.json" }
        var userGrokAuth: String { userHome.path + "/.grok/auth.json" }
        var homeCodex: String { home.path + "/.codex" }
        var homeGrok: String { home.path + "/.grok" }
        var homeCodexAuth: String { homeCodex + "/auth.json" }
        var homeGrokAuth: String { homeGrok + "/auth.json" }

        /// What the user's login files hold now, to compare after a step ran.
        func snapshot() -> [String: Data] {
            var result: [String: Data] = [:]
            for path in [userCodexAuth, userGrokAuth] {
                if let data = FileManager.default.contents(atPath: path) { result[path] = data }
            }
            return result
        }

        /// The turn setup's sequence for Codex under a session home, as `containerSpec` runs it.
        func codexTurnSetup(apiKey: Bool, log: LogRecorder) {
            var skipped = SessionController.codexSeedExclusions
            if apiKey { skipped.insert("auth.json") }
            AgentHomeLogin.prepareDirectory(
                .codex, inHome: home.path, sessionTag: AgentLoginFileLinkTests.tag, log: log)
            SessionController.seedAgentHome(
                hostDir: ".codex", skipping: skipped, into: home.path, hostHome: userHome.path)
            if apiKey {
                AgentHomeLogin.removeLogin(
                    .codex, inHome: home.path, sessionTag: AgentLoginFileLinkTests.tag, log: log)
            } else {
                AgentHomeLogin.pushCodexLogin(
                    from: userCodexAuth, inHome: home.path, sessionTag: AgentLoginFileLinkTests.tag,
                    log: log)
            }
        }

        /// The same for Grok.
        func grokTurnSetup(apiKey: Bool, log: LogRecorder) {
            var skipped: Set<String> = ["sessions", "logs"]
            if apiKey { skipped.insert("auth.json") }
            AgentHomeLogin.prepareDirectory(
                .grok, inHome: home.path, sessionTag: AgentLoginFileLinkTests.tag, log: log)
            SessionController.seedAgentHome(
                hostDir: ".grok", skipping: skipped, into: home.path, hostHome: userHome.path)
            if apiKey {
                AgentHomeLogin.removeLogin(
                    .grok, inHome: home.path, sessionTag: AgentLoginFileLinkTests.tag, log: log)
            } else {
                AgentHomeLogin.pushGrokLogin(
                    from: userGrokAuth, inHome: home.path, sessionTag: AgentLoginFileLinkTests.tag,
                    log: log)
            }
        }
    }

    // MARK: - Helpers

    private static func isLink(_ path: String) -> Bool {
        ClaudeSessionHomeScrub.entryKind(atPath: path) == .symlink
    }
    private static func isRegularFile(_ path: String) -> Bool {
        ClaudeSessionHomeScrub.entryKind(atPath: path) == .regularFile
    }
    private static func isDirectory(_ path: String) -> Bool {
        AgentHomeLogin.isRealDirectory(atPath: path)
    }
    private static func exists(_ path: String) -> Bool {
        ClaudeSessionHomeScrub.entryKind(atPath: path) != .absent
    }
    private static func mode(_ path: String) -> Int? {
        var status = stat()
        guard lstat(path, &status) == 0 else { return nil }
        return Int(status.st_mode & 0o7777)
    }
    private static func bytes(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }

    private static func codexMarker(atPath path: String) -> String? {
        guard let data = bytes(path),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = object["tokens"] as? [String: Any]
        else { return nil }
        return tokens["refresh_token"] as? String
    }
    private static func grokMarker(atPath path: String) -> String? {
        guard let data = bytes(path),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let entry = object[GrokCredentialFormat.xaiScopeID] as? [String: Any]
        else { return nil }
        return entry["key"] as? String
    }
    private static func topLevelKeys(atPath path: String) -> Set<String> {
        guard let data = bytes(path),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        return Set(object.keys)
    }

    /// Runs `work` on a plain thread. True when it finished by itself within `bound` seconds.
    /// Otherwise it releases a thread stuck on the FIFO at `fifo` by opening the other end, waits
    /// for it, and answers false.
    private static func finishes(
        within bound: TimeInterval = 10, releasing fifo: String? = nil,
        _ work: @escaping @Sendable () -> Void
    ) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            work()
            done.signal()
        }
        thread.start()
        if done.wait(timeout: .now() + bound) == .success { return true }
        if let fifo {
            let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
            if descriptor >= 0 { _ = close(descriptor) }
        }
        _ = done.wait(timeout: .now() + 5)
        return false
    }

    private func fifo(at path: String) throws {
        try #require(mkfifo(path, 0o600) == 0)
    }

    // MARK: - Rule 1: the agent directory

    @Test("API-key mode, .codex planted as a link to the user's .codex (absolute or relative): the user's auth.json is untouched, the link is replaced by a real directory that is seeded afresh")
    func codexAPIKeyRemovalDoesNotReachThroughALinkedDirectory() throws {
        for relative in [false, true] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let before = fixture.snapshot()
            let target = relative ? "../../../user/.codex" : fixture.userHome.path + "/.codex"
            try FileManager.default.createSymbolicLink(
                atPath: fixture.homeCodex, withDestinationPath: target)
            let log = LogRecorder()

            fixture.codexTurnSetup(apiKey: true, log: log)

            #expect(Self.isDirectory(fixture.homeCodex) && !Self.isLink(fixture.homeCodex))
            #expect(Self.exists(fixture.userCodexAuth))
            #expect(fixture.snapshot() == before)
            // Seeded as for a new home, minus the login the API-key mode never seeds.
            #expect(Self.isRegularFile(fixture.homeCodex + "/config.toml"))
            #expect(!Self.exists(fixture.homeCodexAuth))
            #expect(log.mentions("\(Self.prefix) replaced a link or special entry at .codex"))
        }
    }

    @Test("OAuth mode, .codex planted as a link to the user's .codex: the user's auth.json stays byte-identical and the link is replaced by a real directory that holds a copy")
    func codexOAuthPushDoesNotWriteThroughALinkedDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let before = fixture.snapshot()
        try FileManager.default.createSymbolicLink(
            atPath: fixture.homeCodex, withDestinationPath: fixture.userHome.path + "/.codex")
        let log = LogRecorder()

        fixture.codexTurnSetup(apiKey: false, log: log)

        #expect(Self.isDirectory(fixture.homeCodex) && !Self.isLink(fixture.homeCodex))
        #expect(fixture.snapshot() == before)
        #expect(Self.codexMarker(atPath: fixture.homeCodexAuth) == fixture.codexMarker)
        #expect(Self.isRegularFile(fixture.homeCodexAuth))
        #expect(log.mentions("\(Self.prefix) replaced a link or special entry at .codex"))
    }

    @Test("API-key mode, .grok planted as a link to the user's .grok: the user's auth.json is untouched and the link is replaced by a real directory")
    func grokAPIKeyRemovalDoesNotReachThroughALinkedDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let before = fixture.snapshot()
        try FileManager.default.createSymbolicLink(
            atPath: fixture.homeGrok, withDestinationPath: "../../../user/.grok")
        let log = LogRecorder()

        fixture.grokTurnSetup(apiKey: true, log: log)

        #expect(Self.isDirectory(fixture.homeGrok) && !Self.isLink(fixture.homeGrok))
        #expect(Self.exists(fixture.userGrokAuth))
        #expect(fixture.snapshot() == before)
        #expect(Self.isRegularFile(fixture.homeGrok + "/config.toml"))
        #expect(!Self.exists(fixture.homeGrokAuth))
        #expect(log.mentions("\(Self.prefix) replaced a link or special entry at .grok"))
    }

    @Test("OAuth mode, .grok planted as a link to the user's .grok: the user's auth.json stays byte-identical and the link is replaced by a real directory that holds a copy")
    func grokOAuthPushDoesNotWriteThroughALinkedDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let before = fixture.snapshot()
        try FileManager.default.createSymbolicLink(
            atPath: fixture.homeGrok, withDestinationPath: fixture.userHome.path + "/.grok")
        let log = LogRecorder()

        fixture.grokTurnSetup(apiKey: false, log: log)

        #expect(Self.isDirectory(fixture.homeGrok) && !Self.isLink(fixture.homeGrok))
        #expect(fixture.snapshot() == before)
        #expect(Self.grokMarker(atPath: fixture.homeGrokAuth) == fixture.grokMarker)
        #expect(log.mentions("\(Self.prefix) replaced a link or special entry at .grok"))
    }

    @Test("OAuth mode, .codex planted as a link to the user's .grok: the user's Grok login is byte-identical after a Codex turn setup, and after a Codex push that skips the replacement")
    func codexLinkedToGrokNeverOverwritesTheGrokLogin() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let before = fixture.snapshot()
        try FileManager.default.createSymbolicLink(
            atPath: fixture.homeCodex, withDestinationPath: fixture.userHome.path + "/.grok")

        // The step on its own, with the link still in place (the race: a link planted after the
        // replacement): it is skipped and logged, and nothing is written through the link.
        let skipLog = LogRecorder()
        AgentHomeLogin.pushCodexLogin(
            from: fixture.userCodexAuth, inHome: fixture.home.path, sessionTag: Self.tag, log: skipLog)
        #expect(fixture.snapshot() == before)
        #expect(Self.isLink(fixture.homeCodex))
        #expect(skipLog.mentions("\(Self.prefix) .codex is not a directory; login step skipped"))

        // The whole sequence: the link is replaced first.
        fixture.codexTurnSetup(apiKey: false, log: LogRecorder())
        #expect(fixture.snapshot() == before)
        #expect(Self.isDirectory(fixture.homeCodex) && !Self.isLink(fixture.homeCodex))
        #expect(Self.codexMarker(atPath: fixture.homeCodexAuth) == fixture.codexMarker)
    }

    @Test("A planted entry that is not a real directory at the agent directory (dangling link, file, FIFO) is unlinked and replaced; a real directory is never removed")
    func prepareDirectoryUnlinksEveryOtherKind() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fm = FileManager.default

        // A dangling link.
        try fm.createSymbolicLink(
            atPath: fixture.homeCodex, withDestinationPath: fixture.other.path + "/missing")
        var log = LogRecorder()
        #expect(AgentHomeLogin.prepareDirectory(
            .codex, inHome: fixture.home.path, sessionTag: Self.tag, log: log))
        #expect(!Self.exists(fixture.homeCodex))
        #expect(log.lines == ["\(Self.prefix) replaced a link or special entry at .codex"])

        // A regular file.
        try Data("x".utf8).write(to: URL(fileURLWithPath: fixture.homeCodex))
        log = LogRecorder()
        #expect(AgentHomeLogin.prepareDirectory(
            .codex, inHome: fixture.home.path, sessionTag: Self.tag, log: log))
        #expect(!Self.exists(fixture.homeCodex))

        // A FIFO.
        try fifo(at: fixture.homeGrok)
        log = LogRecorder()
        #expect(AgentHomeLogin.prepareDirectory(
            .grok, inHome: fixture.home.path, sessionTag: Self.tag, log: log))
        #expect(!Self.exists(fixture.homeGrok))
        #expect(log.lines == ["\(Self.prefix) replaced a link or special entry at .grok"])

        // A real directory, with content: untouched and silent. So is an absent name.
        try fm.createDirectory(atPath: fixture.homeCodex, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: URL(fileURLWithPath: fixture.homeCodex + "/keep"))
        log = LogRecorder()
        #expect(AgentHomeLogin.prepareDirectory(
            .codex, inHome: fixture.home.path, sessionTag: Self.tag, log: log))
        #expect(Self.isRegularFile(fixture.homeCodex + "/keep"))
        #expect(AgentHomeLogin.prepareDirectory(
            .grok, inHome: fixture.home.path, sessionTag: Self.tag, log: log))
        #expect(log.lines.isEmpty)
    }

    @Test("seedAgentHome judges the destination by lstat: a link there is left alone and nothing is written through it; an absent name is made and seeded")
    func seedAgentHomeDoesNotFollowALinkedDestination() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let target = fixture.other.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.homeCodex, withDestinationPath: target.path)

        SessionController.seedAgentHome(
            hostDir: ".codex", skipping: [], refillingMissing: ["config.toml"],
            into: fixture.home.path, hostHome: fixture.userHome.path)

        #expect(Self.isLink(fixture.homeCodex))
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)

        try FileManager.default.removeItem(atPath: fixture.homeCodex)
        SessionController.seedAgentHome(
            hostDir: ".codex", skipping: [], into: fixture.home.path, hostHome: fixture.userHome.path)
        #expect(Self.isDirectory(fixture.homeCodex))
        #expect(Self.isRegularFile(fixture.homeCodex + "/config.toml"))
    }

    @Test("A login step finds a link (or a file) at the agent directory: it is skipped and logged, the entry is left, and nothing under the target changes")
    func aLoginStepSkipsANonDirectoryAgentDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let before = fixture.snapshot()
        let fm = FileManager.default

        try fm.createSymbolicLink(
            atPath: fixture.homeGrok, withDestinationPath: fixture.userHome.path + "/.grok")
        let log = LogRecorder()
        AgentHomeLogin.removeLogin(.grok, inHome: fixture.home.path, sessionTag: Self.tag, log: log)
        AgentHomeLogin.pushGrokLogin(
            from: fixture.userGrokAuth, inHome: fixture.home.path, sessionTag: Self.tag, log: log)
        #expect(Self.isLink(fixture.homeGrok))
        #expect(fixture.snapshot() == before)
        #expect(log.lines == Array(repeating:
            "\(Self.prefix) .grok is not a directory; login step skipped", count: 2))

        try Data("x".utf8).write(to: URL(fileURLWithPath: fixture.homeCodex))
        let fileLog = LogRecorder()
        AgentHomeLogin.removeLogin(.codex, inHome: fixture.home.path, sessionTag: Self.tag, log: fileLog)
        AgentHomeLogin.pushCodexLogin(
            from: fixture.userCodexAuth, inHome: fixture.home.path, sessionTag: Self.tag, log: fileLog)
        #expect(Self.isRegularFile(fixture.homeCodex))
        #expect(fileLog.mentions("\(Self.prefix) .codex is not a directory; login step skipped"))
    }

    // MARK: - Rules 2 to 5: the login file

    @Test("auth.json planted as a link to a sentinel JSON object file: the push replaces the link with a regular file that carries none of the sentinel's keys, and the sentinel is untouched")
    func aLinkedLoginFileIsReplacedNotMergedOrWrittenThrough() throws {
        for backend in ["codex", "grok"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let foreignKey = Self.sentinel("foreign-key")
            let foreign = fixture.other.appendingPathComponent("foreign.json")
            try Data(#"{"\#(foreignKey)":{"key":"SENT-v"},"user_note":1}"#.utf8).write(to: foreign)
            let foreignBefore = try Data(contentsOf: foreign)
            let homeDirectory = backend == "codex" ? fixture.homeCodex : fixture.homeGrok
            let homeAuth = homeDirectory + "/auth.json"
            try FileManager.default.createDirectory(
                atPath: homeDirectory, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(
                atPath: homeAuth, withDestinationPath: foreign.path)
            let before = fixture.snapshot()

            if backend == "codex" {
                AgentHomeLogin.pushCodexLogin(
                    from: fixture.userCodexAuth, inHome: fixture.home.path, sessionTag: Self.tag,
                    log: LogRecorder())
                #expect(Self.codexMarker(atPath: homeAuth) == fixture.codexMarker)
            } else {
                AgentHomeLogin.pushGrokLogin(
                    from: fixture.userGrokAuth, inHome: fixture.home.path, sessionTag: Self.tag,
                    log: LogRecorder())
                #expect(Self.grokMarker(atPath: homeAuth) == fixture.grokMarker)
            }

            #expect(Self.isRegularFile(homeAuth) && !Self.isLink(homeAuth))
            #expect(!Self.topLevelKeys(atPath: homeAuth).contains(foreignKey))
            #expect(!Self.topLevelKeys(atPath: homeAuth).contains("user_note"))
            #expect(Self.mode(homeAuth) == 0o600)
            #expect(try Data(contentsOf: foreign) == foreignBefore)
            #expect(fixture.snapshot() == before)
        }
    }

    @Test("auth.json planted as a dangling link: the push replaces the link and creates nothing at its target")
    func aDanglingLoginLinkCreatesNothingAtItsTarget() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let target = fixture.other.path + "/created-through-link"
        try FileManager.default.createDirectory(
            atPath: fixture.homeGrok, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.homeGrokAuth, withDestinationPath: target)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.homeGrok + "/auth.json.lock", withDestinationPath: target)

        AgentHomeLogin.pushGrokLogin(
            from: fixture.userGrokAuth, inHome: fixture.home.path, sessionTag: Self.tag,
            log: LogRecorder())

        #expect(Self.isRegularFile(fixture.homeGrokAuth))
        #expect(!Self.exists(target))
        // The lock file was never opened through its link either.
        #expect(Self.isLink(fixture.homeGrok + "/auth.json.lock"))
    }

    @Test("API-key mode removal: a regular file and a link are unlinked (the target of a link stays), an absent name is a no-op, a directory is left and logged",
          .timeLimit(.minutes(1)))
    func removalUnlinksOnlyAFileOrALink() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fm = FileManager.default
        try fm.createDirectory(atPath: fixture.homeCodex, withIntermediateDirectories: false)
        let log = LogRecorder()
        func remove() {
            AgentHomeLogin.removeLogin(
                .codex, inHome: fixture.home.path, sessionTag: Self.tag, log: log)
        }

        remove()  // absent
        #expect(log.lines.isEmpty)

        try Data(Self.codexLogin(marker: "SENT-regular").utf8)
            .write(to: URL(fileURLWithPath: fixture.homeCodexAuth))
        remove()
        #expect(!Self.exists(fixture.homeCodexAuth))

        let before = fixture.snapshot()
        try fm.createSymbolicLink(
            atPath: fixture.homeCodexAuth, withDestinationPath: fixture.userCodexAuth)
        remove()
        #expect(!Self.exists(fixture.homeCodexAuth))
        #expect(fixture.snapshot() == before)

        try fm.createDirectory(atPath: fixture.homeCodexAuth, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: URL(fileURLWithPath: fixture.homeCodexAuth + "/keep"))
        remove()
        #expect(Self.isRegularFile(fixture.homeCodexAuth + "/keep"))
        #expect(log.lines == [
            "\(Self.prefix) auth.json under .codex is not a file or a link; left in place"
        ])
    }

    @Test("auth.json as a FIFO: the push, the removal and the read-back each return within the bound; the push replaces the FIFO with a regular login, the removal leaves it, the read-back adopts nothing",
          .timeLimit(.minutes(2)))
    func aFifoLoginFileNeverBlocks() throws {
        for backend in ["codex", "grok"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let directory = backend == "codex" ? fixture.homeCodex : fixture.homeGrok
            let homeAuth = directory + "/auth.json"
            let userAuth = backend == "codex" ? fixture.userCodexAuth : fixture.userGrokAuth
            let kind: AgentHomeLogin.AgentDirectory = backend == "codex" ? .codex : .grok
            let home = fixture.home.path
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            let before = fixture.snapshot()
            let log = LogRecorder()
            try fifo(at: homeAuth)

            // The read-back first (it must not adopt, and must not open the FIFO).
            #expect(Self.finishes(releasing: homeAuth) {
                if kind == .codex {
                    AgentHomeLogin.adoptCodexLogin(
                        fromHome: home, into: userAuth, sessionTag: Self.tag, log: log)
                } else {
                    AgentHomeLogin.adoptGrokLogin(
                        fromHome: home, into: userAuth, sessionTag: Self.tag, log: log)
                }
            })
            #expect(fixture.snapshot() == before)
            #expect(log.mentions("\(Self.prefix) auth.json under \(kind.rawValue) is not a regular file; nothing adopted"))

            // The removal leaves a FIFO.
            #expect(Self.finishes(releasing: homeAuth) {
                AgentHomeLogin.removeLogin(kind, inHome: home, sessionTag: Self.tag, log: log)
            })
            #expect(Self.exists(homeAuth) && !Self.isRegularFile(homeAuth))
            #expect(log.mentions("not a file or a link; left in place"))

            // The push reads the FIFO as nothing and replaces it.
            #expect(Self.finishes(releasing: homeAuth) {
                if kind == .codex {
                    AgentHomeLogin.pushCodexLogin(
                        from: userAuth, inHome: home, sessionTag: Self.tag, log: log)
                } else {
                    AgentHomeLogin.pushGrokLogin(
                        from: userAuth, inHome: home, sessionTag: Self.tag, log: log)
                }
            })
            #expect(Self.isRegularFile(homeAuth))
            #expect(fixture.snapshot() == before)
            if kind == .codex {
                #expect(Self.codexMarker(atPath: homeAuth) == fixture.codexMarker)
            } else {
                #expect(Self.grokMarker(atPath: homeAuth) == fixture.grokMarker)
            }
        }
    }

    @Test("The Grok lock file as a FIFO or a directory costs nothing: the push still lands, within the bound",
          .timeLimit(.minutes(2)))
    func aSpecialLockFileDoesNotStallThePush() throws {
        for lockKind in ["fifo", "directory"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            try FileManager.default.createDirectory(
                atPath: fixture.homeGrok, withIntermediateDirectories: false)
            let lock = fixture.homeGrok + "/auth.json.lock"
            if lockKind == "fifo" {
                try fifo(at: lock)
            } else {
                try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
            }
            let home = fixture.home.path
            let source = fixture.userGrokAuth

            let began = Date()
            #expect(Self.finishes(releasing: lock) {
                AgentHomeLogin.pushGrokLogin(
                    from: source, inHome: home, sessionTag: Self.tag, log: LogRecorder())
            })
            // No wait for a lock that cannot be taken: far below the 5 second bound.
            #expect(Date().timeIntervalSince(began) < 4)
            #expect(Self.grokMarker(atPath: fixture.homeGrokAuth) == fixture.grokMarker)
        }
    }

    @Test("A regular lock file that another descriptor holds costs one push at most the 5 second bound, and the push still lands",
          .timeLimit(.minutes(2)))
    func aHeldLockFileIsWaitedForAtMostTheBound() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            atPath: fixture.homeGrok, withIntermediateDirectories: false)
        let lock = fixture.homeGrok + "/auth.json.lock"
        let held = open(lock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(held >= 0)
        defer { _ = close(held) }
        try #require(flock(held, LOCK_EX | LOCK_NB) == 0)
        let home = fixture.home.path
        let source = fixture.userGrokAuth

        let began = Date()
        #expect(Self.finishes(within: 20) {
            AgentHomeLogin.pushGrokLogin(
                from: source, inHome: home, sessionTag: Self.tag, log: LogRecorder())
        })
        let elapsed = Date().timeIntervalSince(began)
        #expect(elapsed >= 4 && elapsed < 15)
        #expect(Self.grokMarker(atPath: fixture.homeGrokAuth) == fixture.grokMarker)
    }

    @Test("auth.json as a directory: the push writes nothing and returns, the removal leaves it, the read-back adopts nothing; the user's logins are unchanged",
          .timeLimit(.minutes(2)))
    func aDirectoryLoginFileIsLeftAlone() throws {
        for backend in ["codex", "grok"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let kind: AgentHomeLogin.AgentDirectory = backend == "codex" ? .codex : .grok
            let directory = backend == "codex" ? fixture.homeCodex : fixture.homeGrok
            let homeAuth = directory + "/auth.json"
            let userAuth = backend == "codex" ? fixture.userCodexAuth : fixture.userGrokAuth
            try FileManager.default.createDirectory(atPath: homeAuth, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: URL(fileURLWithPath: homeAuth + "/keep"))
            let before = fixture.snapshot()
            let log = LogRecorder()
            let home = fixture.home.path

            #expect(Self.finishes {
                if kind == .codex {
                    AgentHomeLogin.pushCodexLogin(from: userAuth, inHome: home, sessionTag: Self.tag, log: log)
                    AgentHomeLogin.adoptCodexLogin(fromHome: home, into: userAuth, sessionTag: Self.tag, log: log)
                } else {
                    AgentHomeLogin.pushGrokLogin(from: userAuth, inHome: home, sessionTag: Self.tag, log: log)
                    AgentHomeLogin.adoptGrokLogin(fromHome: home, into: userAuth, sessionTag: Self.tag, log: log)
                }
                AgentHomeLogin.removeLogin(kind, inHome: home, sessionTag: Self.tag, log: log)
            })

            #expect(Self.isDirectory(homeAuth))
            #expect(Self.isRegularFile(homeAuth + "/keep"))
            #expect(fixture.snapshot() == before)
            #expect(log.mentions("is not a file or a link; left in place"))
            // No temporary file of the failed replacement stays behind.
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory)
                .filter { $0.hasSuffix(".tmp") }
            #expect(leftovers.isEmpty)
        }
    }

    @Test("An oversized auth.json (over 1 MiB) reads as no usable file: the read-back adopts nothing even though it parses as a newer login, and a push replaces it with a fresh copy")
    func anOversizedLoginFileIsNotRead() throws {
        for backend in ["codex", "grok"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let kind: AgentHomeLogin.AgentDirectory = backend == "codex" ? .codex : .grok
            let directory = backend == "codex" ? fixture.homeCodex : fixture.homeGrok
            let homeAuth = directory + "/auth.json"
            let userAuth = backend == "codex" ? fixture.userCodexAuth : fixture.userGrokAuth
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            let padding = String(repeating: "A", count: AgentHomeLogin.readLimit + 16)
            let newer: String
            if backend == "codex" {
                let base = Self.codexLogin(marker: Self.sentinel("big"), lastRefresh: "2030-01-01T00:00:00Z")
                newer = String(base.dropLast()) + #","pad":"\#(padding)"}"#
            } else {
                let base = Self.grokLogin(marker: Self.sentinel("big"), expiresAt: "2030-01-01T00:00:00Z")
                newer = String(base.dropLast()) + #","pad":"\#(padding)"}"#
            }
            try Data(newer.utf8).write(to: URL(fileURLWithPath: homeAuth))
            let before = fixture.snapshot()
            let log = LogRecorder()

            if kind == .codex {
                AgentHomeLogin.adoptCodexLogin(
                    fromHome: fixture.home.path, into: userAuth, sessionTag: Self.tag, log: log)
            } else {
                AgentHomeLogin.adoptGrokLogin(
                    fromHome: fixture.home.path, into: userAuth, sessionTag: Self.tag, log: log)
            }
            #expect(fixture.snapshot() == before)

            // A push finds nothing usable there, so its (older-looking) login lands as a fresh copy.
            if kind == .codex {
                AgentHomeLogin.pushCodexLogin(
                    from: userAuth, inHome: fixture.home.path, sessionTag: Self.tag, log: log)
                #expect(Self.codexMarker(atPath: homeAuth) == fixture.codexMarker)
            } else {
                AgentHomeLogin.pushGrokLogin(
                    from: userAuth, inHome: fixture.home.path, sessionTag: Self.tag, log: log)
                #expect(Self.grokMarker(atPath: homeAuth) == fixture.grokMarker)
            }
            #expect((Self.bytes(homeAuth)?.count ?? Int.max) < AgentHomeLogin.readLimit)
        }
    }

    @Test("The read-back with a link at auth.json adopts nothing and the user's login is unchanged, though the link's target is a valid, newer login")
    func aLinkedLoginFileIsNotAdopted() throws {
        for backend in ["codex", "grok"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let kind: AgentHomeLogin.AgentDirectory = backend == "codex" ? .codex : .grok
            let directory = backend == "codex" ? fixture.homeCodex : fixture.homeGrok
            let userAuth = backend == "codex" ? fixture.userCodexAuth : fixture.userGrokAuth
            let newer = fixture.other.path + "/newer.json"
            let content = backend == "codex"
                ? Self.codexLogin(marker: Self.sentinel("linked"), lastRefresh: "2030-01-01T00:00:00Z")
                : Self.grokLogin(marker: Self.sentinel("linked"), expiresAt: "2030-01-01T00:00:00Z")
            try Data(content.utf8).write(to: URL(fileURLWithPath: newer))
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(
                atPath: directory + "/auth.json", withDestinationPath: newer)
            let before = fixture.snapshot()
            let log = LogRecorder()

            if kind == .codex {
                AgentHomeLogin.adoptCodexLogin(
                    fromHome: fixture.home.path, into: userAuth, sessionTag: Self.tag, log: log)
            } else {
                AgentHomeLogin.adoptGrokLogin(
                    fromHome: fixture.home.path, into: userAuth, sessionTag: Self.tag, log: log)
            }

            #expect(fixture.snapshot() == before)
            #expect(log.mentions("not a regular file; nothing adopted"))
            // The same through a linked agent directory.
            try FileManager.default.removeItem(atPath: directory)
            try FileManager.default.createSymbolicLink(
                atPath: directory, withDestinationPath: fixture.other.path)
            try FileManager.default.moveItem(atPath: newer, toPath: fixture.other.path + "/auth.json")
            if kind == .codex {
                AgentHomeLogin.adoptCodexLogin(
                    fromHome: fixture.home.path, into: userAuth, sessionTag: Self.tag, log: log)
            } else {
                AgentHomeLogin.adoptGrokLogin(
                    fromHome: fixture.home.path, into: userAuth, sessionTag: Self.tag, log: log)
            }
            #expect(fixture.snapshot() == before)
            #expect(log.mentions("is not a directory; nothing adopted"))
        }
    }

    // MARK: - The ordinary case

    @Test("An ordinary Codex home (real directory, regular files): the push seeds and refreshes the login at 0600, a not-newer home login stays, the removal unlinks the file, the read-back adopts a newer login and not an older one")
    func theOrdinaryCodexCaseBehavesAsBefore() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let log = LogRecorder()

        fixture.codexTurnSetup(apiKey: false, log: log)
        #expect(Self.codexMarker(atPath: fixture.homeCodexAuth) == fixture.codexMarker)
        #expect(log.lines.isEmpty)

        // The user's login rotates: the next push refreshes the home's copy.
        let rotated = Self.sentinel("codex-rotated")
        try Data(Self.codexLogin(marker: rotated, lastRefresh: "2026-08-01T00:00:00Z").utf8)
            .write(to: URL(fileURLWithPath: fixture.userCodexAuth))
        fixture.codexTurnSetup(apiKey: false, log: log)
        #expect(Self.codexMarker(atPath: fixture.homeCodexAuth) == rotated)
        #expect(Self.mode(fixture.homeCodexAuth) == 0o600)

        // The container's own newer login is kept by the push…
        let container = Self.sentinel("codex-container")
        try Data(Self.codexLogin(marker: container, lastRefresh: "2026-09-01T00:00:00Z").utf8)
            .write(to: URL(fileURLWithPath: fixture.homeCodexAuth))
        fixture.codexTurnSetup(apiKey: false, log: log)
        #expect(Self.codexMarker(atPath: fixture.homeCodexAuth) == container)

        // …and adopted by the read-back; an older one is not.
        AgentHomeLogin.adoptCodexLogin(
            fromHome: fixture.home.path, into: fixture.userCodexAuth, sessionTag: Self.tag, log: log)
        #expect(Self.codexMarker(atPath: fixture.userCodexAuth) == container)
        try Data(Self.codexLogin(marker: "SENT-old", lastRefresh: "2026-01-01T00:00:00Z").utf8)
            .write(to: URL(fileURLWithPath: fixture.homeCodexAuth))
        AgentHomeLogin.adoptCodexLogin(
            fromHome: fixture.home.path, into: fixture.userCodexAuth, sessionTag: Self.tag, log: log)
        #expect(Self.codexMarker(atPath: fixture.userCodexAuth) == container)
        #expect(log.lines.isEmpty)

        // API-key mode removes the login file and leaves the rest of the seeded directory.
        fixture.codexTurnSetup(apiKey: true, log: log)
        #expect(!Self.exists(fixture.homeCodexAuth))
        #expect(Self.isRegularFile(fixture.homeCodex + "/config.toml"))
        #expect(log.lines.isEmpty)
    }

    @Test("An ordinary Grok home: the push merges at 0600 and keeps the container's other scope, a newer container login stays, the removal unlinks the file, the read-back adopts a newer login")
    func theOrdinaryGrokCaseBehavesAsBefore() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let log = LogRecorder()

        fixture.grokTurnSetup(apiKey: false, log: log)
        #expect(Self.grokMarker(atPath: fixture.homeGrokAuth) == fixture.grokMarker)

        // The container's file carries a scope of its own beside the x.ai login: the merge keeps it.
        let foreignScope = "https://sso.example::container-client"
        let foreignEntry: [String: Any] = ["key": Self.sentinel("foreign")]
        try Data(Self.grokLogin(
            marker: fixture.grokMarker, extraScopes: [foreignScope: foreignEntry]).utf8)
            .write(to: URL(fileURLWithPath: fixture.homeGrokAuth))
        let rotated = Self.sentinel("grok-rotated")
        try Data(Self.grokLogin(marker: rotated, expiresAt: "2026-08-20T00:00:00Z").utf8)
            .write(to: URL(fileURLWithPath: fixture.userGrokAuth))
        fixture.grokTurnSetup(apiKey: false, log: log)
        #expect(Self.grokMarker(atPath: fixture.homeGrokAuth) == rotated)
        #expect(Self.topLevelKeys(atPath: fixture.homeGrokAuth).contains(foreignScope))
        #expect(Self.mode(fixture.homeGrokAuth) == 0o600)

        // A newer container login is kept; the read-back adopts it.
        let container = Self.sentinel("grok-container")
        try Data(Self.grokLogin(marker: container, expiresAt: "2026-09-20T00:00:00Z").utf8)
            .write(to: URL(fileURLWithPath: fixture.homeGrokAuth))
        fixture.grokTurnSetup(apiKey: false, log: log)
        #expect(Self.grokMarker(atPath: fixture.homeGrokAuth) == container)
        AgentHomeLogin.adoptGrokLogin(
            fromHome: fixture.home.path, into: fixture.userGrokAuth, sessionTag: Self.tag, log: log)
        #expect(Self.grokMarker(atPath: fixture.userGrokAuth) == container)
        #expect(log.lines.isEmpty)

        fixture.grokTurnSetup(apiKey: true, log: log)
        #expect(!Self.exists(fixture.homeGrokAuth))
        #expect(Self.isRegularFile(fixture.homeGrok + "/config.toml"))
        #expect(log.lines.isEmpty)
    }
}
#endif
