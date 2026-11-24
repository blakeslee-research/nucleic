import Foundation
import HydrangeaRuntime
import Testing

@testable import NucleicCore

/// Companion item E1, table EH (HYDRANGEA_CREDENTIAL_VAULT_PLAN §4.1.4): the per-session Claude home
/// is scrubbed of every Anthropic credential and endpoint at each turn's setup. Each case names the
/// table row it pins. Every credential below is a sentinel built at run time; no assertion prints
/// one (each is reduced to a `Bool` first), the log is captured through an injected sink, and the
/// suite never touches the real `~/.claude` (the host home is a temp directory).
@Suite("Claude session home scrub (E1, table EH)")
struct ClaudeSessionHomeScrubTests {
    private static let tag = "abcd1234"
    private static let prefix = "Claude session home \(tag):"

    private final class LogRecorder: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append(message) }
        }
        /// Whether any captured line contains `text` (a `Bool`, so no failure message prints it).
        func mentions(_ text: String) -> Bool { lines.contains { $0.contains(text) } }
    }

    /// A temp tree: `<root>/sessions/sess/claude-home` is the session home (verified through the
    /// real check, so the scrub runs with a genuine verified value), `<root>/host/.claude` the
    /// host's Claude directory, `<root>/other` a place for files the container must not be able to
    /// make us read.
    private struct Fixture {
        let root: URL
        let sessionDirectory: URL
        let home: URL
        let hostHome: URL
        let hostClaude: URL
        let other: URL
        let verified: ClaudeSessionHomeScrub.VerifiedHome

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent(
                "nucleic-home-scrub-\(UUID().uuidString)", isDirectory: true)
            sessionDirectory = root.appendingPathComponent("sessions/sess", isDirectory: true)
            home = sessionDirectory.appendingPathComponent("claude-home", isDirectory: true)
            hostHome = root.appendingPathComponent("host", isDirectory: true)
            hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
            other = root.appendingPathComponent("other", isDirectory: true)
            for directory in [home, hostClaude, other] {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            verified = try ClaudeSessionHomeScrub.verifiedHome(
                transcriptPath: sessionDirectory.appendingPathComponent("transcript.jsonl").path,
                sessionTag: ClaudeSessionHomeScrubTests.tag, log: HydrangeaDiscardingLogSink()
            ).get()
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        func path(_ name: String) -> String { home.appendingPathComponent(name).path }

        /// The scrub of the verified home. A failed re-check cannot happen in these cases (nothing
        /// swaps a directory), so it reads as an empty result and the case's own expectations fail.
        @discardableResult
        func scrub(_ log: LogRecorder, removingKeys: Bool = true) -> [String] {
            (try? ClaudeSessionHomeScrub.scrubHome(
                verified, sessionTag: ClaudeSessionHomeScrubTests.tag, hostHome: hostHome.path,
                log: log, removingKeys: removingKeys)) ?? []
        }
    }

    private static func sentinel(_ label: String) -> String { "SENT-\(label)-\(UUID().uuidString)" }

    private static func write(_ object: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    private static func object(at url: URL) throws -> [String: Any] {
        try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private static func equal(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        (lhs as NSDictionary).isEqual(rhs as NSDictionary)
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
            == .typeRegular
    }

    /// Whether anything (a dangling link included) occupies `path`.
    private static func occupied(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    private static func permissions(_ url: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions]
            as? NSNumber)?.intValue
    }

    /// A settings document carrying `env` entries and the top-level key helper, plus things to keep.
    private static func settingsDocument(env: [String: String]) -> [String: Any] {
        [
            "model": "opus",
            "env": env.merging(["KEEP_ME": "1"]) { current, _ in current },
            "apiKeyHelper": "echo \(sentinel("helper"))",
            "hooks": ["Stop": [["hooks": [["type": "command", "command": "true"]]]]],
            "permissions": ["allow": ["Bash(ls)"]],
        ]
    }

    // MARK: - EH2: keys removed, everything else kept

    @Test("EH2: each removedEnvironmentKeys entry is removed from the env, other keys kept, no value logged",
          arguments: ClaudeSessionHomeScrub.removedEnvironmentKeys)
    func eh2RemovesEachEnvironmentKey(key: String) throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let value = Self.sentinel("env")
        let document = Self.settingsDocument(env: [key: value])
        try Self.write(document, to: fixture.home.appendingPathComponent("settings.json"))
        let log = LogRecorder()

        fixture.scrub(log)

        let result = try Self.object(at: fixture.home.appendingPathComponent("settings.json"))
        var expected = document
        expected["env"] = ["KEEP_ME": "1"]
        expected.removeValue(forKey: "apiKeyHelper")
        #expect(Self.equal(result, expected))
        #expect(log.lines == ["\(Self.prefix) settings.json removed \(key), apiKeyHelper"])
        #expect(!log.mentions(value))
    }

    @Test("EH2: the closed lists hold the decided names (the cloud keys, the Foundry and proxy names, the helper commands, customApiKeyResponses)")
    func eh2TheClosedListsHoldTheDecidedNames() {
        let environment = Set(ClaudeSessionHomeScrub.removedEnvironmentKeys)
        for name in [
            "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
            "ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS", "ANTHROPIC_BEDROCK_BASE_URL",
            "ANTHROPIC_VERTEX_BASE_URL", "ANTHROPIC_FOUNDRY_API_KEY", "ANTHROPIC_FOUNDRY_BASE_URL",
            "ANTHROPIC_FOUNDRY_RESOURCE", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
            "CLAUDE_CODE_USE_FOUNDRY", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY",
            "AWS_SESSION_TOKEN", "AWS_BEARER_TOKEN_BEDROCK", "NODE_EXTRA_CA_CERTS",
            "NODE_TLS_REJECT_UNAUTHORIZED", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
            "http_proxy", "https_proxy", "all_proxy",
            "CLAUDE_CODE_CLIENT_KEY_PASSPHRASE", "CLAUDE_CODE_CLIENT_CERT", "CLAUDE_CODE_CLIENT_KEY",
            "OTEL_EXPORTER_OTLP_HEADERS", "OTEL_EXPORTER_OTLP_TRACES_HEADERS",
            "OTEL_EXPORTER_OTLP_METRICS_HEADERS", "OTEL_EXPORTER_OTLP_LOGS_HEADERS",
        ] {
            #expect(environment.contains(name), "\(name)")
        }
        #expect(!environment.contains(ClaudeSessionHomeScrub.conditionallyRemovedEnvironmentKey))
        #expect(ClaudeSessionHomeScrub.conditionallyRemovedEnvironmentKey
            == "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC")
        #expect(Set(ClaudeSessionHomeScrub.removedTopLevelSettingsKeys)
            == ["apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "otelHeadersHelper"])
        #expect(ClaudeSessionHomeScrub.removedConfigKeys == ["primaryApiKey", "customApiKeyResponses"])
        #expect(!ClaudeSessionHomeScrub.removedConfigKeys.contains("mcpServers"))
        #expect(Set(ClaudeSessionHomeScrub.endpointSwitchingKeys) == [
            "ANTHROPIC_BASE_URL", "ANTHROPIC_BEDROCK_BASE_URL", "ANTHROPIC_VERTEX_BASE_URL",
            "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
            "apiKeyHelper",
        ])
    }

    @Test("EH2: each top-level helper key is removed and named, the file stays a 0600 regular file",
          arguments: ClaudeSessionHomeScrub.removedTopLevelSettingsKeys)
    func eh2RemovesEachTopLevelHelper(key: String) throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let url = fixture.home.appendingPathComponent("settings.local.json")
        try Self.write([key: "echo \(Self.sentinel("helper"))", "model": "sonnet"], to: url)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(Self.equal(try Self.object(at: url), ["model": "sonnet"]))
        #expect(log.lines == ["\(Self.prefix) settings.local.json removed \(key)"])
        #expect(Self.isRegularFile(url))
        #expect(Self.permissions(url) == 0o600)
    }

    @Test("EH2: every listed key at once comes out in the table's order, and the pure rule agrees")
    func eh2AllKeysInTableOrder() throws {
        var env: [String: String] = [:]
        for key in ClaudeSessionHomeScrub.removedEnvironmentKeys { env[key] = Self.sentinel("k") }
        var document = Self.settingsDocument(env: env)
        for key in ClaudeSessionHomeScrub.removedTopLevelSettingsKeys {
            document[key] = "echo \(Self.sentinel("h"))"
        }
        let data = try JSONSerialization.data(withJSONObject: document)

        let pure = ClaudeSessionHomeScrub.scrubbedSettings(data)
        let expectedNames = ClaudeSessionHomeScrub.removedEnvironmentKeys
            + ClaudeSessionHomeScrub.removedTopLevelSettingsKeys
        #expect(pure.outcome == .scrubbed(removed: expectedNames))
        let scrubbed = try #require(pure.data)
        let result = try #require(try JSONSerialization.jsonObject(with: scrubbed) as? [String: Any])
        #expect(Self.equal(result["env"] as? [String: Any] ?? [:], ["KEEP_ME": "1"]))
        for key in ClaudeSessionHomeScrub.removedTopLevelSettingsKeys { #expect(result[key] == nil) }
        #expect(result["model"] as? String == "opus")
    }

    @Test("EH2: CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC is kept only when its value is truthy (1, true, yes, on, trimmed, any case); every other spelling is removed",
          arguments: [
            ("1", false), ("true", false), ("TRUE", false), ("True", false), ("yes", false),
            ("YES", false), ("on", false), ("On", false), (" 1 ", false), ("\ttrue\n", false),
            ("0", true), ("false", true), ("FALSE", true), ("off", true), ("no", true), ("2", true),
            ("", true), ("  ", true), ("enabled", true), ("truee", true), ("11", true), ("-1", true),
          ])
    func eh2NonessentialTrafficOnlyWhenTruthy(value: String, removed: Bool) throws {
        let key = ClaudeSessionHomeScrub.conditionallyRemovedEnvironmentKey
        let data = try JSONSerialization.data(withJSONObject: ["env": [key: value, "KEEP": "1"]])

        let pure = ClaudeSessionHomeScrub.scrubbedSettings(data)

        let scrubbed = try #require(pure.data)
        let env = try #require(
            (try JSONSerialization.jsonObject(with: scrubbed) as? [String: Any])?["env"] as? [String: Any])
        #expect((env[key] == nil) == removed)
        #expect(env["KEEP"] as? String == "1")
        #expect(pure.outcome == (removed ? .scrubbed(removed: [key]) : .unchanged))
    }

    @Test("EH2: for CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC a JSON true and the number 1 are kept; false, 0, 2, null, an array, an object and the strings that are not truthy are removed")
    func eh2NonessentialTrafficJSONTypes() throws {
        let key = ClaudeSessionHomeScrub.conditionallyRemovedEnvironmentKey
        for (text, removed) in [
            ("false", true), ("0", true), ("2", true), ("null", true), ("[]", true),
            ("{}", true), ("[1]", true), ("\"off\"", true), ("\"yes\"", false),
            ("true", false), ("1", false),
        ] {
            let data = Data(#"{"env":{"\#(key)":\#(text)}}"#.utf8)
            let outcome = ClaudeSessionHomeScrub.scrubbedSettings(data).outcome
            #expect((outcome == .scrubbed(removed: [key])) == removed, "\(text)")
        }
    }

    @Test("EH2: a document with none of the keys is unchanged, and so is a document whose env is not an object; both come back re-serialised")
    func eh2UnchangedDocuments() throws {
        let clean = try JSONSerialization.data(withJSONObject: ["model": "opus", "env": ["A": "1"]])
        let odd = try JSONSerialization.data(withJSONObject: ["env": ["not", "an", "object"]])
        for data in [clean, odd] {
            let pure = ClaudeSessionHomeScrub.scrubbedSettings(data)
            #expect(pure.outcome == .unchanged)
            // What a caller writes is always the re-serialised document, one parser for the CLI.
            let rewritten = try #require(pure.data)
            let before = try JSONSerialization.jsonObject(with: data) as? NSDictionary
            let after = try JSONSerialization.jsonObject(with: rewritten) as? NSDictionary
            #expect(before == after)
        }
    }

    @Test("EH2: a settled home is not rewritten (bytes and modification time unchanged); an unsettled one is rewritten once, in the re-serialised form, and then settles")
    func eh2SettledFilesAreNotRewritten() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        // A settled file is exactly what the scrub would write.
        let settledObject: [String: Any] = ["model": "opus", "env": ["A": "1"], "b": [1, 2]]
        let settled = try #require(
            ClaudeSessionHomeScrub.scrubbedSettings(
                try JSONSerialization.data(withJSONObject: settledObject)).data)
        for name in ClaudeSessionHomeScrub.settingsFiles {
            let url = fixture.home.appendingPathComponent(name)
            try settled.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let config = fixture.home.appendingPathComponent(".claude.json")
        // Deliberately not what a rewrite would produce: compact. A config is never rewritten
        // unless a key is removed from it.
        let configBytes = Data(#"{"hasCompletedOnboarding":true}"#.utf8)
        try configBytes.write(to: config)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: config.path)
        let log = LogRecorder()

        fixture.scrub(log)

        for name in ClaudeSessionHomeScrub.settingsFiles {
            let url = fixture.home.appendingPathComponent(name)
            #expect(try Data(contentsOf: url) == settled)
            let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]
                as? Date
            #expect(modified == old)
        }
        #expect(try Data(contentsOf: config) == configBytes)
        let configModified = try FileManager.default.attributesOfItem(atPath: config.path)[
            .modificationDate] as? Date
        #expect(configModified == old)
        #expect(log.lines.isEmpty)

        // A compact settings file (the CLI's own formatting, say) is rewritten once to the
        // re-serialised form with the same content, silently, and then settles.
        let compact = fixture.home.appendingPathComponent("settings.json")
        try Data(#"{"model":"opus","env":{"A":"1"},"b":[1,2]}"#.utf8).write(to: compact)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: compact.path)
        fixture.scrub(log)
        #expect(try Data(contentsOf: compact) == settled)
        #expect(log.lines.isEmpty)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: compact.path)
        fixture.scrub(log)
        let after = try FileManager.default.attributesOfItem(atPath: compact.path)[.modificationDate]
            as? Date
        #expect(after == old)

        // And a second pass over a scrubbed home logs nothing either.
        try Self.write(Self.settingsDocument(env: ["ANTHROPIC_API_KEY": Self.sentinel("k")]),
                       to: fixture.home.appendingPathComponent("settings.json"))
        fixture.scrub(log)
        let afterFirst = log.lines.count
        fixture.scrub(log)
        #expect(afterFirst == 1)
        #expect(log.lines.count == afterFirst)
    }

    #if canImport(Darwin)
    @Test("EH3: a settings file with a comment and a trailing comma is parsed leniently, scrubbed and rewritten as strict JSON (Darwin)")
    func eh3LenientParseOnDarwin() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let value = Self.sentinel("json5")
        let text = """
        {
          // the user's own comment
          "model": "opus",
          "env": { "ANTHROPIC_BASE_URL": "\(value)", "KEEP_ME": "1", },
        }
        """
        let url = fixture.home.appendingPathComponent("settings.json")
        try Data(text.utf8).write(to: url)
        let log = LogRecorder()

        fixture.scrub(log)

        let result = try Self.object(at: url)
        #expect(Self.equal(result, ["model": "opus", "env": ["KEEP_ME": "1"]]))
        #expect(log.lines == ["\(Self.prefix) settings.json removed ANTHROPIC_BASE_URL"])
        #expect(!log.mentions(value))
        // Strict now: the strict parser reads what was written.
        #expect((try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) != nil)
    }
    #endif

    // MARK: - EH3: not a JSON object

    @Test("EH3: an existing settings file that is not a JSON object is removed and logged unparseable",
          arguments: ["not json", "[1,2,3]", "", "\"a string\"", "{\"env\":"])
    func eh3ExistingUnparseableFileIsRemoved(text: String) throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let path = fixture.path("settings.json")
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(path))
        #expect(log.lines == ["\(Self.prefix) settings.json unparseable"])
    }

    @Test("EH3: a host settings file that is not a JSON object is not seeded")
    func eh3UnparseableHostFileIsNotSeeded() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let host = fixture.hostClaude.appendingPathComponent("settings.json")
        try Data("not json".utf8).write(to: host)
        let destination = fixture.path("settings.json")

        let outcome = ClaudeSessionHomeScrub.seedSettingsFile(from: host.path, to: destination)

        #expect(outcome == .unparseable)
        #expect(!Self.occupied(destination))
    }

    @Test("EH3: an unparseable file in the home is replaced in the same turn by a fresh scrubbed seed from the host; an unparseable host file is still not seeded")
    func eh3RemovedFileIsReseededFromTheHost() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = Self.sentinel("host-key")
        try Self.write(
            ["model": "haiku", "env": ["ANTHROPIC_API_KEY": key, "KEEP_ME": "1"]],
            to: fixture.hostClaude.appendingPathComponent("settings.json"))
        try Data("not json".utf8).write(to: fixture.hostClaude.appendingPathComponent("settings.local.json"))
        try Data("junk".utf8).write(to: URL(fileURLWithPath: fixture.path("settings.json")))
        try Data("junk".utf8).write(to: URL(fileURLWithPath: fixture.path("settings.local.json")))
        let log = LogRecorder()

        fixture.scrub(log)

        // settings.json: removed, then seeded from the host, scrubbed.
        let seeded = try Self.object(at: fixture.home.appendingPathComponent("settings.json"))
        #expect(Self.equal(seeded, ["model": "haiku", "env": ["KEEP_ME": "1"]]))
        #expect(Self.permissions(fixture.home.appendingPathComponent("settings.json")) == 0o600)
        // settings.local.json: the host's own file is unparseable too: nothing to seed.
        #expect(!Self.occupied(fixture.path("settings.local.json")))
        #expect(log.lines == [
            "\(Self.prefix) settings.json unparseable",
            "\(Self.prefix) settings.json removed ANTHROPIC_API_KEY",
            "\(Self.prefix) settings.local.json unparseable",
        ])
        #expect(!log.mentions(key))
    }

    // MARK: - EH2 at seeding: an unscrubbed copy never exists in the home

    @Test("EH2: a new home is seeded from the host file already scrubbed, 0600, and the host file is untouched")
    func eh2SeedWritesTheScrubbedFile() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let value = Self.sentinel("seed")
        let host = fixture.hostClaude.appendingPathComponent("settings.json")
        let document = Self.settingsDocument(env: ["ANTHROPIC_BASE_URL": value])
        try Self.write(document, to: host)
        let hostBytes = try Data(contentsOf: host)
        let destination = fixture.home.appendingPathComponent("settings.json")

        let outcome = ClaudeSessionHomeScrub.seedSettingsFile(from: host.path, to: destination.path)

        #expect(outcome == .scrubbed(removed: ["ANTHROPIC_BASE_URL", "apiKeyHelper"]))
        let seeded = try Self.object(at: destination)
        let leaked = (try Data(contentsOf: destination)).range(of: Data(value.utf8)) != nil
        #expect(!leaked)
        #expect(seeded["apiKeyHelper"] == nil)
        #expect(Self.equal(seeded["env"] as? [String: Any] ?? [:], ["KEEP_ME": "1"]))
        #expect(Self.permissions(destination) == 0o600)
        #expect(try Data(contentsOf: host) == hostBytes)
    }

    @Test("EH2: a clean host file is seeded as the re-serialised document, never as its own bytes; an occupied destination and an absent host file seed nothing")
    func eh2SeedCleanOccupiedAndAbsent() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let host = fixture.hostClaude.appendingPathComponent("settings.json")
        let text = #"{ "model" : "opus" }"#
        try Data(text.utf8).write(to: host)

        let clean = fixture.path("settings.json")
        #expect(ClaudeSessionHomeScrub.seedSettingsFile(from: host.path, to: clean) == .unchanged)
        let written = try Data(contentsOf: URL(fileURLWithPath: clean))
        let reserialised = try #require(ClaudeSessionHomeScrub.scrubbedSettings(Data(text.utf8)).data)
        #expect(written == reserialised)
        #expect(written != Data(text.utf8))
        #expect(Self.equal(try Self.object(at: URL(fileURLWithPath: clean)), ["model": "opus"]))

        // Occupied: the session's own copy is never overwritten (fill-missing only).
        let occupied = fixture.path("settings.local.json")
        try Data("session edit".utf8).write(to: URL(fileURLWithPath: occupied))
        #expect(ClaudeSessionHomeScrub.seedSettingsFile(from: host.path, to: occupied) == .unchanged)
        #expect(try Data(contentsOf: URL(fileURLWithPath: occupied)) == Data("session edit".utf8))

        // Absent host file.
        let absent = fixture.path("absent.json")
        let missing = fixture.hostClaude.appendingPathComponent("missing.json").path
        #expect(ClaudeSessionHomeScrub.seedSettingsFile(from: missing, to: absent) == .unchanged)
        #expect(!Self.occupied(absent))
    }

    @Test("EH2: a duplicated env key is settled by the re-serialisation, one parser decides what the CLI sees")
    func eh2DuplicateKeysAreSettled() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let value = Self.sentinel("dup")
        let host = fixture.hostClaude.appendingPathComponent("settings.json")
        let text = #"{"env":{"ANTHROPIC_BASE_URL":"\#(value)","KEEP":"1"},"env":{"KEEP":"2"}}"#
        try Data(text.utf8).write(to: host)
        let destination = fixture.path("settings.json")

        ClaudeSessionHomeScrub.seedSettingsFile(from: host.path, to: destination)

        // Whatever Foundation made of the duplicate, what is on disk has one `env` and no value of
        // the removed key anywhere.
        let written = try Data(contentsOf: URL(fileURLWithPath: destination))
        #expect(written.range(of: Data(value.utf8)) == nil)
        let occurrences = String(decoding: written, as: UTF8.self).components(separatedBy: "\"env\"").count - 1
        #expect(occurrences <= 1)
    }

    // MARK: - EH4: links and special files

    #if !os(Windows)
    @Test("EH4: a link in the home to the host's own settings file becomes a scrubbed regular file; the target is untouched")
    func eh4LinkToTheHostsOwnFileIsReplacedByARegularFile() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let value = Self.sentinel("own")
        let host = fixture.hostClaude.appendingPathComponent("settings.json")
        try Self.write(Self.settingsDocument(env: ["ANTHROPIC_API_KEY": value]), to: host)
        let hostBytes = try Data(contentsOf: host)
        let link = fixture.home.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: host.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(Self.isRegularFile(link))
        let result = try Self.object(at: link)
        #expect(Self.equal(result["env"] as? [String: Any] ?? [:], ["KEEP_ME": "1"]))
        #expect(result["apiKeyHelper"] == nil)
        #expect(try Data(contentsOf: host) == hostBytes)
        #expect(log.lines == ["\(Self.prefix) settings.json removed ANTHROPIC_API_KEY, apiKeyHelper"])
        #expect(!log.mentions(value))
    }

    @Test("EH4: a link to the host's own file with nothing to scrub is still replaced by a regular copy")
    func eh4CleanOwnLinkBecomesARegularFile() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let host = fixture.hostClaude.appendingPathComponent("settings.local.json")
        let text = #"{"model":"haiku"}"#
        try Data(text.utf8).write(to: host)
        let link = fixture.home.appendingPathComponent("settings.local.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: host.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(Self.isRegularFile(link))
        #expect(Self.equal(try Self.object(at: link), ["model": "haiku"]))
        #expect(try Data(contentsOf: host) == Data(text.utf8))
        #expect(log.lines.isEmpty)
    }

    @Test("EH4: a link to any other file is removed unread; its content is nowhere in the home or the log, the target untouched")
    func eh4LinkToAnotherHostFileIsRemovedUnread() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let secret = Self.sentinel("planted-target")
        let target = fixture.other.appendingPathComponent("auth.json")
        try Self.write(["token": secret], to: target)
        let targetBytes = try Data(contentsOf: target)
        let link = fixture.path("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(link))
        #expect(try Data(contentsOf: target) == targetBytes)
        #expect(log.lines == ["\(Self.prefix) settings.json unparseable"])
        #expect(!log.mentions(secret))
        // Nothing in the home holds the content.
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.home.path)
        var found = false
        for name in names {
            let data = try? Data(contentsOf: fixture.home.appendingPathComponent(name))
            if data?.range(of: Data(secret.utf8)) != nil { found = true }
        }
        #expect(!found)
    }

    @Test("EH4: a planted link is replaced in the same turn by a seed from the host's own file, never by its target")
    func eh4PlantedLinkIsReseededFromTheHost() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let secret = Self.sentinel("planted")
        let hostKey = Self.sentinel("host-key")
        try Self.write(["model": "opus", "env": ["ANTHROPIC_API_KEY": hostKey]],
                       to: fixture.hostClaude.appendingPathComponent("settings.json"))
        let target = fixture.other.appendingPathComponent("other.json")
        try Self.write(["env": ["ANTHROPIC_BASE_URL": secret]], to: target)
        let link = fixture.home.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(Self.isRegularFile(link))
        #expect(Self.equal(try Self.object(at: link), ["model": "opus", "env": [String: Any]()]))
        #expect(!log.mentions(secret))
        #expect(!log.mentions(hostKey))
    }

    @Test("EH4: a dangling link and a link to a directory are removed")
    func eh4DanglingAndDirectoryLinksAreRemoved() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let dangling = fixture.path("settings.json")
        try FileManager.default.createSymbolicLink(
            atPath: dangling, withDestinationPath: fixture.other.appendingPathComponent("nope").path)
        let toDirectory = fixture.path("settings.local.json")
        try FileManager.default.createSymbolicLink(
            atPath: toDirectory, withDestinationPath: fixture.other.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(dangling))
        #expect(!Self.occupied(toDirectory))
        #expect(FileManager.default.fileExists(atPath: fixture.other.path))
        #expect(log.lines.count == 2)
    }

    @Test("EH4: a chain of links is judged by its final target (the host's own file is scrubbed, any other is removed)")
    func eh4LinkChains() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fm = FileManager.default
        let ownKey = Self.sentinel("chain-own")
        let host = fixture.hostClaude.appendingPathComponent("settings.json")
        try Self.write(["env": ["ANTHROPIC_API_KEY": ownKey], "model": "opus"], to: host)
        let middle = fixture.other.appendingPathComponent("middle")
        try fm.createSymbolicLink(atPath: middle.path, withDestinationPath: host.path)
        let chained = fixture.home.appendingPathComponent("settings.json")
        try fm.createSymbolicLink(atPath: chained.path, withDestinationPath: middle.path)

        let secret = Self.sentinel("chain-other")
        let foreign = fixture.other.appendingPathComponent("foreign.json")
        try Self.write(["token": secret], to: foreign)
        let middleForeign = fixture.other.appendingPathComponent("middle-foreign")
        try fm.createSymbolicLink(atPath: middleForeign.path, withDestinationPath: foreign.path)
        let chainedForeign = fixture.home.appendingPathComponent("settings.local.json")
        try fm.createSymbolicLink(atPath: chainedForeign.path, withDestinationPath: middleForeign.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(Self.isRegularFile(chained))
        #expect(Self.equal(try Self.object(at: chained), ["env": [String: Any](), "model": "opus"]))
        #expect(!Self.occupied(chainedForeign.path))
        #expect(!log.mentions(secret))
        #expect(!log.mentions(ownKey))
    }

    @Test("EH4: a link at the host's settings name that loops is removed, not followed forever", .timeLimit(.minutes(1)))
    func eh4LinkLoopIsRemoved() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let link = fixture.path("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: link)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(link))
    }

    @Test("EH4: a FIFO and a directory at a settings name are removed without being opened",
          .timeLimit(.minutes(1)))
    func eh4SpecialFilesAreRemovedWithoutOpening() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let fifo = fixture.path("settings.json")
        #expect(mkfifo(fifo, 0o600) == 0)
        let directory = fixture.path("settings.local.json")
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(fifo))
        #expect(!Self.occupied(directory))
        #expect(log.lines.count == 2)
    }
    #endif

    // MARK: - The read is bounded

    @Test("EH3: a settings file larger than the read limit is dropped (read at most the limit plus one byte), and a larger config is left alone",
          .timeLimit(.minutes(1)))
    func eh3AnOversizeFileIsNotRead() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let size = 33 * 1024 * 1024
        for name in ["settings.json", ".claude.json"] {
            let url = fixture.home.appendingPathComponent(name)
            #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(fixture.path("settings.json")))
        // The config is the CLI's own state: unreadable here means left as it is.
        #expect(Self.occupied(fixture.path(".claude.json")))
        #expect(log.lines == [
            "\(Self.prefix) settings.json unparseable",
            "\(Self.prefix) .claude.json unparseable",
        ])
    }

    // MARK: - EH1: a login file is deleted unread

    @Test("EH1: a .credentials.json is deleted without being read and logged once, with no content in the log")
    func eh1LoginFileIsDeletedUnread() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let access = Self.sentinel("access")
        let refresh = Self.sentinel("refresh")
        let login = #"{"claudeAiOauth":{"accessToken":"\#(access)","refreshToken":"\#(refresh)","expiresAt":99999999999999}}"#
        let path = fixture.path(".credentials.json")
        try Data(login.utf8).write(to: URL(fileURLWithPath: path))
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(path))
        #expect(log.lines == ["\(Self.prefix) removed a login file without reading it"])
        #expect(!log.mentions(access))
        #expect(!log.mentions(refresh))
        // Nothing to remove: nothing logged.
        let quiet = LogRecorder()
        fixture.scrub(quiet)
        #expect(quiet.lines.isEmpty)
    }

    #if !os(Windows)
    @Test("EH1: a .credentials.json that is a link is unlinked; its target is not read and not removed")
    func eh1LoginLinkIsUnlinkedNotFollowed() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let secret = Self.sentinel("login-target")
        let target = fixture.other.appendingPathComponent("elsewhere.json")
        try Data(secret.utf8).write(to: target)
        let path = fixture.path(".credentials.json")
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(path))
        #expect(try Data(contentsOf: target) == Data(secret.utf8))
        #expect(log.lines == ["\(Self.prefix) removed a login file without reading it"])
    }
    #endif

    // MARK: - The lever

    @Test("Lever off (removingKeys false): a login file is still removed unread, and settings and config keep every key exactly as they are")
    func leverOffOnlyTheLoginFileGoes() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = Self.sentinel("kept")
        let settings = fixture.home.appendingPathComponent("settings.json")
        try Data(#"{"env":{"ANTHROPIC_API_KEY":"\#(key)"},"apiKeyHelper":"echo"}"#.utf8).write(to: settings)
        let config = fixture.home.appendingPathComponent(".claude.json")
        try Data(#"{"primaryApiKey":"\#(key)"}"#.utf8).write(to: config)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: fixture.path(".credentials.json")))
        let settingsBytes = try Data(contentsOf: settings)
        let configBytes = try Data(contentsOf: config)
        // And an unparseable settings file is not removed either.
        let local = fixture.home.appendingPathComponent("settings.local.json")
        try Data("not json".utf8).write(to: local)
        let log = LogRecorder()

        let notice = fixture.scrub(log, removingKeys: false)

        #expect(!Self.occupied(fixture.path(".credentials.json")))
        #expect(try Data(contentsOf: settings) == settingsBytes)
        #expect(try Data(contentsOf: config) == configBytes)
        #expect(try Data(contentsOf: local) == Data("not json".utf8))
        #expect(log.lines == ["\(Self.prefix) removed a login file without reading it"])
        #expect(notice.isEmpty)
    }

    // MARK: - The visible notice

    @Test("The notice: removing an endpoint-switching key returns its name from the closed list, and the fixed text names only those")
    func theNoticeNamesTheEndpointSwitchingKeys() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let secret = Self.sentinel("url")
        try Self.write(
            ["env": ["ANTHROPIC_BASE_URL": secret, "CLAUDE_CODE_USE_BEDROCK": "1", "AWS_SESSION_TOKEN": "x",
                     "KEEP": "1"],
             "apiKeyHelper": "echo", "awsAuthRefresh": "echo"],
            to: fixture.home.appendingPathComponent("settings.json"))
        let log = LogRecorder()

        let names = fixture.scrub(log)

        #expect(names == ["ANTHROPIC_BASE_URL", "CLAUDE_CODE_USE_BEDROCK", "apiKeyHelper"])
        let text = try #require(ClaudeSessionHomeScrub.noticeText(removing: names))
        #expect(text.contains("ANTHROPIC_BASE_URL, CLAUDE_CODE_USE_BEDROCK, apiKeyHelper"))
        #expect(!text.contains(secret))
        #expect(!text.contains("AWS_SESSION_TOKEN") && !text.contains("awsAuthRefresh"))
        // A removal that does not switch the endpoint says nothing.
        #expect(ClaudeSessionHomeScrub.noticeText(removing: ["ANTHROPIC_API_KEY", "AWS_SESSION_TOKEN"]) == nil)
        #expect(ClaudeSessionHomeScrub.noticeText(removing: []) == nil)
    }

    // MARK: - EH5: .claude.json

    @Test("EH5: an existing .claude.json loses primaryApiKey and customApiKeyResponses and keeps mcpServers and the rest; the keys are named, no value")
    func eh5ConfigLosesTheKeysOnly() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = Self.sentinel("primary")
        let approved = Self.sentinel("approved")
        let mcpSecret = Self.sentinel("mcp")
        let document: [String: Any] = [
            "primaryApiKey": key,
            "customApiKeyResponses": ["approved": [approved], "rejected": []],
            "mcpServers": ["tool": ["command": "run", "env": ["TOKEN": mcpSecret]]],
            "hasCompletedOnboarding": true,
            "numStartups": 7,
        ]
        let url = fixture.home.appendingPathComponent(".claude.json")
        try Self.write(document, to: url)
        let log = LogRecorder()

        fixture.scrub(log)

        let result = try Self.object(at: url)
        var expected = document
        expected.removeValue(forKey: "primaryApiKey")
        expected.removeValue(forKey: "customApiKeyResponses")
        #expect(Self.equal(result, expected))
        #expect(Self.permissions(url) == 0o600)
        #expect(log.lines == ["\(Self.prefix) .claude.json removed primaryApiKey, customApiKeyResponses"])
        #expect(!log.mentions(key))
        #expect(!log.mentions(approved))
        #expect(!log.mentions(mcpSecret))
    }

    @Test("EH5: the pure config rule removes only the listed keys; an unparseable config is reported, not touched")
    func eh5PureRuleAndUnparseableConfig() throws {
        let data = try JSONSerialization.data(withJSONObject: ["primaryApiKey": "x", "mcpServers": [String: Any]()])
        let pure = ClaudeSessionHomeScrub.scrubbedConfig(data)
        #expect(pure.outcome == .scrubbed(removed: ["primaryApiKey"]))
        #expect(ClaudeSessionHomeScrub.scrubbedConfig(Data("nope".utf8)).outcome == .unparseable)
        #expect(ClaudeSessionHomeScrub.scrubbedConfig(Data(#"{"a":1}"#.utf8)).outcome == .unchanged)

        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let url = fixture.home.appendingPathComponent(".claude.json")
        try Data("not json".utf8).write(to: url)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(try Data(contentsOf: url) == Data("not json".utf8))
        #expect(log.lines == ["\(Self.prefix) .claude.json unparseable"])
    }

    #if !os(Windows)
    @Test("EH5: a .claude.json that is a link is removed unread")
    func eh5ConfigLinkIsRemovedUnread() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let secret = Self.sentinel("config-target")
        let target = fixture.other.appendingPathComponent("host-config.json")
        try Self.write(["primaryApiKey": secret], to: target)
        let targetBytes = try Data(contentsOf: target)
        let link = fixture.path(".claude.json")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target.path)
        let log = LogRecorder()

        fixture.scrub(log)

        #expect(!Self.occupied(link))
        #expect(try Data(contentsOf: target) == targetBytes)
        #expect(!log.mentions(secret))
    }
    #endif

    // MARK: - LE1-7 and LE1-8 carry only closed vocabulary

    @Test("LE1-7 and LE1-8: every line is the session tag, a file name from the closed list and key names from the closed lists")
    func logLinesUseOnlyClosedVocabulary() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var env: [String: String] = [:]
        for key in ClaudeSessionHomeScrub.removedEnvironmentKeys { env[key] = Self.sentinel("v") }
        env[ClaudeSessionHomeScrub.conditionallyRemovedEnvironmentKey] = "0"
        var document = Self.settingsDocument(env: env)
        for key in ClaudeSessionHomeScrub.removedTopLevelSettingsKeys {
            document[key] = "echo \(Self.sentinel("h"))"
        }
        try Self.write(document, to: fixture.home.appendingPathComponent("settings.json"))
        try Data("junk".utf8).write(to: fixture.home.appendingPathComponent("settings.local.json"))
        var config: [String: Any] = [:]
        for key in ClaudeSessionHomeScrub.removedConfigKeys { config[key] = Self.sentinel("p") }
        try Self.write(config, to: fixture.home.appendingPathComponent(".claude.json"))
        try Data("{}".utf8).write(to: fixture.home.appendingPathComponent(".credentials.json"))
        let log = LogRecorder()

        fixture.scrub(log)

        let allowedKeys = Set(
            ClaudeSessionHomeScrub.removedEnvironmentKeys
                + [ClaudeSessionHomeScrub.conditionallyRemovedEnvironmentKey]
                + ClaudeSessionHomeScrub.removedTopLevelSettingsKeys
                + ClaudeSessionHomeScrub.removedConfigKeys)
        let files = Set(ClaudeSessionHomeScrub.settingsFiles + [ClaudeSessionHomeScrub.configFileName])
        var recognised = 0
        for line in log.lines {
            #expect(line.hasPrefix(Self.prefix + " "))
            let rest = String(line.dropFirst(Self.prefix.count + 1))
            if rest == "removed a login file without reading it" { recognised += 1; continue }
            let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
            #expect(parts.count == 2 && files.contains(parts[0]))
            guard parts.count == 2 else { continue }
            if parts[1] == "unparseable" { recognised += 1; continue }
            #expect(parts[1].hasPrefix("removed "))
            let names = parts[1].dropFirst("removed ".count).split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            #expect(!names.isEmpty && names.allSatisfy { allowedKeys.contains($0) })
            recognised += 1
        }
        #expect(recognised == log.lines.count)
        #expect(log.lines.count == 4)
        // No path, home location or value.
        #expect(!log.mentions(fixture.root.path))
        #expect(!log.mentions("SENT-"))
    }

    // MARK: - The session home's own directories (fix 2)

    /// A temp sessions root with `<root>/<id>/transcript.jsonl` as the session's transcript path,
    /// and a 'host' directory holding sentinel files a link in the shared tree could point at.
    private struct HomeFixture {
        let root: URL
        let sessions: URL
        let hostDirectory: URL
        let sessionID = UUID().uuidString.lowercased()

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent(
                "nucleic-home-check-\(UUID().uuidString)", isDirectory: true)
            sessions = root.appendingPathComponent("sessions", isDirectory: true)
            hostDirectory = root.appendingPathComponent("host-claude", isDirectory: true)
            try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
            try fm.createDirectory(at: hostDirectory, withIntermediateDirectories: true)
            try Data("host settings".utf8).write(to: hostDirectory.appendingPathComponent("settings.json"))
            try Data("host login".utf8).write(to: hostDirectory.appendingPathComponent(".credentials.json"))
        }

        var sessionDirectory: URL { sessions.appendingPathComponent(sessionID, isDirectory: true) }
        var home: URL { sessionDirectory.appendingPathComponent("claude-home", isDirectory: true) }
        var transcriptPath: String { sessionDirectory.appendingPathComponent("transcript.jsonl").path }
        func cleanup() { try? FileManager.default.removeItem(at: root) }

        /// The host directory's files and bytes, to compare after a refused check.
        func hostSnapshot() throws -> [String: Data] {
            var result: [String: Data] = [:]
            for name in try FileManager.default.contentsOfDirectory(atPath: hostDirectory.path).sorted() {
                result[name] = try Data(contentsOf: hostDirectory.appendingPathComponent(name))
            }
            return result
        }

        func verify(_ log: LogRecorder) -> Result<
            ClaudeSessionHomeScrub.VerifiedHome, ClaudeSessionHomeScrub.HomeRefusal
        > {
            ClaudeSessionHomeScrub.verifiedHome(
                transcriptPath: transcriptPath, sessionTag: ClaudeSessionHomeScrubTests.tag, log: log)
        }

        /// The verified home, or nil when the check refuses.
        func verified(_ log: LogRecorder) -> ClaudeSessionHomeScrub.VerifiedHome? {
            if case .success(let home) = verify(log) { return home }
            return nil
        }

        /// The refusal's reason, or nil when the check passes.
        func refusal(_ log: LogRecorder) -> ClaudeSessionHomeScrub.HomeRefusal? {
            if case .failure(let reason) = verify(log) { return reason }
            return nil
        }

        static func refusalLine(_ reason: ClaudeSessionHomeScrub.HomeRefusal) -> String {
            "Claude session home \(ClaudeSessionHomeScrubTests.tag): \(reason.rawValue); turn not started"
        }
    }


    @Test("Home check, the normal case: both directories are created when absent, the path is the canonical root plus the plain components, nothing is logged")
    func homeCheckNormalCase() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        let log = LogRecorder()

        let verified = try #require(fixture.verified(log))

        let canonicalRoot = GitWorktreeManager.canonical(fixture.sessions.path)
        #expect(verified.path == "\(canonicalRoot)/\(fixture.sessionID)/claude-home")
        #expect(verified.path == ClaudeSessionHomeScrub.homePath(transcriptPath: fixture.transcriptPath))
        #expect(ClaudeSessionHomeScrub.directoryState(atPath: verified.path) == .ownDirectory)
        #expect(ClaudeSessionHomeScrub.directoryState(
            atPath: verified.sessionDirectoryPath) == .ownDirectory)
        #expect(ClaudeSessionHomeScrub.stillVerified(verified))
        #expect(log.lines.isEmpty)
        // Idempotent: a second turn finds them as they are, with the same identities.
        #expect(fixture.verified(log) == verified)
        #expect(log.lines.isEmpty)
    }

    @Test("Home check: existing real directories pass, and their contents are untouched")
    func homeCheckExistingDirectories() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(at: fixture.home, withIntermediateDirectories: true)
        let existing = fixture.home.appendingPathComponent("projects.txt")
        try Data("state".utf8).write(to: existing)
        let log = LogRecorder()

        #expect(fixture.verified(log) != nil)

        #expect(try Data(contentsOf: existing) == Data("state".utf8))
        #expect(log.lines.isEmpty)
    }

    @Test("The refusal reasons are the closed set, and the step names are the closed set")
    func theClosedVocabulary() {
        #expect(ClaudeSessionHomeScrub.HomeRefusal.allCases.map(\.rawValue) == [
            "session directory is not a directory of this user",
            "home is not a directory of this user",
            "home changed during turn setup",
        ])
        #expect(ClaudeSessionHomeScrub.Step.allCases.map(\.rawValue) == [
            "seeding", "config seed", "hook passthrough", "login file", "settings",
            "settings re-seed", "config", "ssh config", "git credentials", "agent login",
            "agent seeding",
        ])
    }

    #if !os(Windows)
    @Test("Home check: a link at claude-home is unlinked, a fresh directory takes the name, one line says so, and the link's target is untouched")
    func homeCheckReplacesALinkAtClaudeHome() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            at: fixture.sessionDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.home.path, withDestinationPath: fixture.hostDirectory.path)
        let before = try fixture.hostSnapshot()
        let log = LogRecorder()

        let verified = try #require(fixture.verified(log))

        #expect(try fixture.hostSnapshot() == before)
        #expect(log.lines == ["Claude session home \(Self.tag): replaced a link at claude-home"])
        #expect(!log.mentions(fixture.root.path) && !log.mentions(fixture.sessionID))
        // A real, empty directory of this user now, not the link, and the target kept its files.
        #expect(ClaudeSessionHomeScrub.entryKind(atPath: fixture.home.path) == .other)
        #expect(ClaudeSessionHomeScrub.directoryState(atPath: fixture.home.path) == .ownDirectory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path).isEmpty)
        #expect(!Self.occupied(fixture.hostDirectory.appendingPathComponent("claude-home").path))
        #expect(ClaudeSessionHomeScrub.stillVerified(verified))

        // The turn goes on with it: the seeding fills the fresh home and the scrub runs on it.
        let hostHome = fixture.root.appendingPathComponent("host", isDirectory: true)
        let hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: hostClaude, withIntermediateDirectories: true)
        try Self.write(["model": "opus"], to: hostClaude.appendingPathComponent("settings.json"))
        SessionController.seedClaudeHomeTemplate(
            into: verified.path, external: [], hostHome: hostHome.path, loginProxied: true)
        #expect(Self.isRegularFile(fixture.home.appendingPathComponent("settings.json")))
        _ = try ClaudeSessionHomeScrub.scrubHome(
            verified, sessionTag: Self.tag, hostHome: hostHome.path, log: log)
        #expect(try fixture.hostSnapshot() == before)
    }

    @Test("Home check: a dangling link at claude-home is replaced the same way and nothing is created at its target")
    func homeCheckReplacesADanglingLink() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            at: fixture.sessionDirectory, withIntermediateDirectories: true)
        let target = fixture.hostDirectory.appendingPathComponent("not-created")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.home.path, withDestinationPath: target.path)
        let log = LogRecorder()

        #expect(fixture.verified(log) != nil)

        #expect(!Self.occupied(target.path))
        #expect(log.lines == ["Claude session home \(Self.tag): replaced a link at claude-home"])
        #expect(ClaudeSessionHomeScrub.directoryState(atPath: fixture.home.path) == .ownDirectory)
    }

    @Test("Home check: a link at the session directory is refused, naming the session directory, and nothing is created in its target")
    func homeCheckRefusesALinkAtTheSessionDirectory() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createSymbolicLink(
            atPath: fixture.sessionDirectory.path, withDestinationPath: fixture.hostDirectory.path)
        let before = try fixture.hostSnapshot()
        let log = LogRecorder()

        #expect(fixture.refusal(log) == .sessionDirectory)

        #expect(try fixture.hostSnapshot() == before)
        #expect(!Self.occupied(fixture.hostDirectory.appendingPathComponent("claude-home").path))
        #expect(log.lines == [HomeFixture.refusalLine(.sessionDirectory)])
        #expect(!log.mentions(fixture.root.path))
    }

    @Test("Home check: a link at the session directory whose own claude-home is also a link is refused and nothing is unlinked")
    func homeCheckDoesNotUnlinkBelowALinkedSessionDirectory() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        // The session directory is a link to a host directory that has a `claude-home` link.
        let elsewhere = fixture.hostDirectory.appendingPathComponent("sess", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let inner = elsewhere.appendingPathComponent("claude-home")
        try FileManager.default.createSymbolicLink(
            atPath: inner.path, withDestinationPath: fixture.root.path)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.sessionDirectory.path, withDestinationPath: elsewhere.path)
        let log = LogRecorder()

        #expect(fixture.refusal(log) == .sessionDirectory)

        #expect(ClaudeSessionHomeScrub.entryKind(atPath: inner.path) == .symlink)
        #expect(log.lines == [HomeFixture.refusalLine(.sessionDirectory)])
    }
    #endif

    @Test("Home check: a regular file at claude-home is refused as the home, and one at the session directory as the session directory; both stay as they were")
    func homeCheckRefusesARegularFile() throws {
        let atHome = try HomeFixture()
        defer { atHome.cleanup() }
        try FileManager.default.createDirectory(
            at: atHome.sessionDirectory, withIntermediateDirectories: true)
        try Data("file".utf8).write(to: atHome.home)
        let homeLog = LogRecorder()
        #expect(atHome.refusal(homeLog) == .home)
        #expect(try Data(contentsOf: atHome.home) == Data("file".utf8))
        #expect(homeLog.lines == [HomeFixture.refusalLine(.home)])

        let atSession = try HomeFixture()
        defer { atSession.cleanup() }
        try Data("file".utf8).write(to: atSession.sessionDirectory)
        let sessionLog = LogRecorder()
        #expect(atSession.refusal(sessionLog) == .sessionDirectory)
        #expect(try Data(contentsOf: atSession.sessionDirectory) == Data("file".utf8))
        #expect(sessionLog.lines == [HomeFixture.refusalLine(.sessionDirectory)])
    }

    #if !os(Windows)
    @Test("Home check: a FIFO at claude-home is refused as the home without being opened", .timeLimit(.minutes(1)))
    func homeCheckRefusesAFifo() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            at: fixture.sessionDirectory, withIntermediateDirectories: true)
        #expect(mkfifo(fixture.home.path, 0o600) == 0)
        let log = LogRecorder()

        #expect(fixture.refusal(log) == .home)
        #expect(log.lines == [HomeFixture.refusalLine(.home)])
    }
    #endif

    @Test("The home path appends the session directory and claude-home as plain components: a link planted at either is never resolved by the path")
    func homePathDoesNotResolveBelowTheRoot() throws {
        #if !os(Windows)
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            at: fixture.sessionDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: fixture.home.path, withDestinationPath: fixture.hostDirectory.path)

        let path = ClaudeSessionHomeScrub.homePath(transcriptPath: fixture.transcriptPath)

        let canonicalRoot = GitWorktreeManager.canonical(fixture.sessions.path)
        #expect(path == "\(canonicalRoot)/\(fixture.sessionID)/claude-home")
        #expect(path != GitWorktreeManager.canonical(fixture.hostDirectory.path))
        #endif
    }

    // MARK: - The identity re-check (W1)

    #if !os(Windows)
    /// A counter a test's `beforeCheck` closure bumps, safe across the scrub's synchronous calls.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var seen: [ClaudeSessionHomeScrub.Step] = []
        /// The index of this call (0-based), recording the step.
        func next(_ step: ClaudeSessionHomeScrub.Step) -> Int {
            lock.withLock {
                defer { value += 1 }
                seen.append(step)
                return value
            }
        }
        var count: Int { lock.withLock { value } }
        var steps: [ClaudeSessionHomeScrub.Step] { lock.withLock { seen } }
    }

    /// A session-shaped directory of "someone else's" with files a swapped name would lead a
    /// path-based step into: a login file, scrubbable settings, an unparseable settings file and a
    /// config with a key. Every file is a run-time sentinel.
    private static func makeSentinelSession(in root: URL) throws -> URL {
        let fm = FileManager.default
        let session = root.appendingPathComponent("sentinel-session", isDirectory: true)
        let home = session.appendingPathComponent("claude-home", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(sentinel("login").utf8).write(to: home.appendingPathComponent(".credentials.json"))
        try write(["env": ["ANTHROPIC_API_KEY": sentinel("key")], "apiKeyHelper": "echo"],
                  to: home.appendingPathComponent("settings.json"))
        try Data(sentinel("junk").utf8).write(to: home.appendingPathComponent("settings.local.json"))
        try write(["primaryApiKey": sentinel("primary")], to: home.appendingPathComponent(".claude.json"))
        try Data(sentinel("note").utf8).write(to: session.appendingPathComponent("transcript.jsonl"))
        return session
    }

    /// Every entry under `root` with its bytes (nil for a directory), keyed by the path below it.
    private static func snapshot(_ root: URL) throws -> [String: Data?] {
        let fm = FileManager.default
        var result: [String: Data?] = [:]
        let names = try #require(fm.enumerator(atPath: root.path)).allObjects.compactMap { $0 as? String }
        for name in names {
            let url = root.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            _ = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                result[name] = .some(nil)
            } else {
                let bytes: Data? = try Data(contentsOf: url)
                result[name] = .some(bytes)
            }
        }
        return result
    }

    /// The home the scrub is exercised on: every kind of work for it, so each fenced step runs.
    private static func populate(_ fixture: HomeFixture, hostHome: URL) throws {
        let fm = FileManager.default
        let hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: hostClaude, withIntermediateDirectories: true)
        try write(["model": "haiku"], to: hostClaude.appendingPathComponent("settings.local.json"))
        try fm.createDirectory(at: fixture.home, withIntermediateDirectories: true)
        try Data(sentinel("login").utf8).write(
            to: fixture.home.appendingPathComponent(".credentials.json"))
        try write(["env": ["ANTHROPIC_API_KEY": sentinel("key")], "apiKeyHelper": "echo"],
                  to: fixture.home.appendingPathComponent("settings.json"))
        try Data("junk".utf8).write(to: fixture.home.appendingPathComponent("settings.local.json"))
        try write(["primaryApiKey": sentinel("primary")],
                  to: fixture.home.appendingPathComponent(".claude.json"))
    }

    /// Replaces `name` by a link to `target`, keeping what was there under another name.
    private static func swap(_ name: URL, for target: URL) {
        let moved = URL(fileURLWithPath: name.path + "-moved")
        try? FileManager.default.moveItem(at: name, to: moved)
        try? FileManager.default.createSymbolicLink(
            atPath: name.path, withDestinationPath: target.path)
    }

    @Test("stillVerified: a session directory or claude-home swapped for a link, or for another directory, fails the re-check; the pure re-check reads nothing else")
    func stillVerifiedFailsWhenEitherNameIsSwapped() throws {
        for swapHome in [false, true] {
            for useLink in [true, false] {
                let fixture = try HomeFixture()
                defer { fixture.cleanup() }
                let sentinel = try Self.makeSentinelSession(in: fixture.root)
                let verified = try #require(fixture.verified(LogRecorder()))
                #expect(ClaudeSessionHomeScrub.stillVerified(verified))
                let name = swapHome ? fixture.home : fixture.sessionDirectory
                let target = swapHome
                    ? sentinel.appendingPathComponent("claude-home", isDirectory: true) : sentinel
                if useLink {
                    Self.swap(name, for: target)
                } else {
                    // Another real directory under the name (a new inode).
                    try FileManager.default.moveItem(
                        at: name, to: URL(fileURLWithPath: name.path + "-moved"))
                    try FileManager.default.createDirectory(at: name, withIntermediateDirectories: false)
                }
                #expect(!ClaudeSessionHomeScrub.stillVerified(verified), "home \(swapHome) link \(useLink)")
            }
        }
    }

    @Test("confirmed: after either name is swapped for a link, every step refuses with one closed line (the step's name, no path), and the sentinels are byte-identical",
          arguments: ClaudeSessionHomeScrub.Step.allCases)
    func confirmedRefusesEveryStepAfterASwap(step: ClaudeSessionHomeScrub.Step) throws {
        for swapHome in [false, true] {
            let fixture = try HomeFixture()
            defer { fixture.cleanup() }
            let sentinel = try Self.makeSentinelSession(in: fixture.root)
            let before = try Self.snapshot(sentinel)
            let verified = try #require(fixture.verified(LogRecorder()))
            if swapHome {
                Self.swap(fixture.home, for: sentinel.appendingPathComponent("claude-home"))
            } else {
                Self.swap(fixture.sessionDirectory, for: sentinel)
            }
            let log = LogRecorder()

            #expect(!ClaudeSessionHomeScrub.confirmed(
                verified, step: step, sessionTag: Self.tag, log: log))

            #expect(log.lines == [
                "Claude session home \(Self.tag): home changed during turn setup (\(step.rawValue)); turn not started"
            ])
            #expect(!log.mentions(fixture.root.path))
            #expect(try Self.snapshot(sentinel) == before)
        }
    }

    @Test("scrubHome with a verified value taken before the swap refuses at the first step, whichever name was swapped, and the sentinels are byte-identical")
    func scrubHomeRefusesAfterASwap() throws {
        for swapHome in [false, true] {
            let fixture = try HomeFixture()
            defer { fixture.cleanup() }
            let hostHome = fixture.root.appendingPathComponent("host", isDirectory: true)
            try Self.populate(fixture, hostHome: hostHome)
            let sentinel = try Self.makeSentinelSession(in: fixture.root)
            let before = try Self.snapshot(sentinel)
            let verified = try #require(fixture.verified(LogRecorder()))
            if swapHome {
                Self.swap(fixture.home, for: sentinel.appendingPathComponent("claude-home"))
            } else {
                Self.swap(fixture.sessionDirectory, for: sentinel)
            }
            let log = LogRecorder()

            #expect(throws: ClaudeSessionHomeScrub.HomeRefusal.changed) {
                try ClaudeSessionHomeScrub.scrubHome(
                    verified, sessionTag: Self.tag, hostHome: hostHome.path, log: log)
            }

            #expect(try Self.snapshot(sentinel) == before)
            #expect(log.lines == [
                "Claude session home \(Self.tag): home changed during turn setup (login file); turn not started"
            ])
        }
    }

    @Test("scrubHome re-checks before every read, write and removal: a swap at any one of its steps refuses, with one line, and the sentinels are byte-identical",
          .timeLimit(.minutes(2)))
    func scrubHomeRefusesAtEveryStep() throws {
        // A run with nothing swapped counts the re-checks and the steps they guard.
        let counting = try HomeFixture()
        defer { counting.cleanup() }
        let countingHost = counting.root.appendingPathComponent("host", isDirectory: true)
        try Self.populate(counting, hostHome: countingHost)
        let counter = Counter()
        _ = try ClaudeSessionHomeScrub.scrubHome(
            try #require(counting.verified(LogRecorder())), sessionTag: Self.tag,
            hostHome: countingHost.path, log: LogRecorder(),
            beforeCheck: { _ = counter.next($0) })
        let total = counter.count
        // The exact sequence of re-checks (so a removed re-check fails here, not only a missing
        // one at the end): the login file's two (look, remove); settings.json (look, read, write:
        // it is scrubbed in place); settings.local.json (look, read, remove of the unparseable
        // file, then its re-seed's look, write and the look at the name afterwards); the config
        // (look, read, write).
        let expectedSteps: [ClaudeSessionHomeScrub.Step] = [
            .loginFile, .loginFile,
            .settings, .settings, .settings,
            .settings, .settings, .settings,
            .settingsReseed, .settingsReseed, .settingsReseed,
            .config, .config, .config,
        ]
        #expect(counter.steps == expectedSteps)
        #expect(total == expectedSteps.count)

        for swapHome in [false, true] {
            for index in 0..<total {
                let fixture = try HomeFixture()
                defer { fixture.cleanup() }
                let hostHome = fixture.root.appendingPathComponent("host", isDirectory: true)
                try Self.populate(fixture, hostHome: hostHome)
                let sentinel = try Self.makeSentinelSession(in: fixture.root)
                let before = try Self.snapshot(sentinel)
                let verified = try #require(fixture.verified(LogRecorder()))
                let name = swapHome ? fixture.home : fixture.sessionDirectory
                let target = swapHome
                    ? sentinel.appendingPathComponent("claude-home", isDirectory: true) : sentinel
                let calls = Counter()
                let log = LogRecorder()

                var refused = false
                do {
                    try ClaudeSessionHomeScrub.scrubHome(
                        verified, sessionTag: Self.tag, hostHome: hostHome.path, log: log,
                        beforeCheck: { step in
                            if calls.next(step) == index { Self.swap(name, for: target) }
                        })
                } catch {
                    refused = (error as? ClaudeSessionHomeScrub.HomeRefusal) == .changed
                }

                #expect(refused, "swap before re-check \(index), home \(swapHome)")
                #expect(try Self.snapshot(sentinel) == before, "re-check \(index), home \(swapHome)")
                let changed = log.lines.filter { $0.contains("changed during turn setup") }
                #expect(changed.count == 1 && log.lines.last == changed.first)
                #expect(!log.mentions(fixture.root.path))
                // Nothing was done after the refusal: no re-check ran after the swap's.
                #expect(calls.count == index + 1)
            }
        }
    }

    @Test("A link re-planted at a settings name right after its re-seed is removed and logged from the closed vocabulary; its target is untouched")
    func aLinkReplantedAfterTheReseedIsRemoved() throws {
        let fixture = try HomeFixture()
        defer { fixture.cleanup() }
        let hostHome = fixture.root.appendingPathComponent("host", isDirectory: true)
        let hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: hostClaude, withIntermediateDirectories: true)
        try Self.write(["model": "opus"], to: hostClaude.appendingPathComponent("settings.json"))
        try FileManager.default.createDirectory(at: fixture.home, withIntermediateDirectories: true)
        let settings = fixture.home.appendingPathComponent("settings.json")
        try Data("junk".utf8).write(to: settings)
        let secret = Self.sentinel("replant")
        let target = fixture.hostDirectory.appendingPathComponent("replanted.json")
        try Self.write(["env": ["ANTHROPIC_BASE_URL": secret]], to: target)
        let targetBytes = try Data(contentsOf: target)
        let verified = try #require(fixture.verified(LogRecorder()))
        let reseedChecks = Counter()
        let log = LogRecorder()
        let settingsPath = settings.path
        let targetPath = target.path

        try ClaudeSessionHomeScrub.scrubHome(
            verified, sessionTag: Self.tag, hostHome: hostHome.path, log: log,
            beforeCheck: { step in
                // The third re-check of the re-seed is the one after the file was written.
                guard step == .settingsReseed, reseedChecks.next(step) == 2 else { return }
                try? FileManager.default.removeItem(atPath: settingsPath)
                try? FileManager.default.createSymbolicLink(
                    atPath: settingsPath, withDestinationPath: targetPath)
            })

        #expect(!Self.occupied(settingsPath))
        #expect(try Data(contentsOf: target) == targetBytes)
        #expect(log.lines == [
            "\(Self.prefix) settings.json replaced by a link or special file after the re-seed; removed",
            "\(Self.prefix) settings.json unparseable",
        ])
        #expect(!log.mentions(secret))
        #expect(!log.mentions(fixture.root.path))
    }

    @Test("The bounded no-follow read the other host-side steps use: a regular file within the limit is read; one over it, a link, a FIFO and a directory read nothing and never block",
          .timeLimit(.minutes(1)))
    func theBoundedReadFollowsNothingAndReadsNoSpecialFile() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(
            "nucleic-bounded-read-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let content = Data(Self.sentinel("read").utf8)
        let regular = root.appendingPathComponent("regular")
        try content.write(to: regular)

        #expect(ClaudeSessionHomeScrub.readRegularFile(atPath: regular.path, limit: content.count)
            == content)
        // One byte over the limit is too large, not a truncated read.
        #expect(ClaudeSessionHomeScrub.readRegularFile(atPath: regular.path, limit: content.count - 1)
            == nil)

        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: regular.path)
        #expect(ClaudeSessionHomeScrub.readRegularFile(atPath: link.path, limit: 1 << 20) == nil)

        let fifo = root.appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(ClaudeSessionHomeScrub.readRegularFile(atPath: fifo.path, limit: 1 << 20) == nil)

        let directory = root.appendingPathComponent("directory", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(ClaudeSessionHomeScrub.readRegularFile(atPath: directory.path, limit: 1 << 20) == nil)
    }
    #endif
}
