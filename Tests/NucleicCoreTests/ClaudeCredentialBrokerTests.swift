import Foundation
import HydrangeaCore
import HydrangeaPluginClaude
import HydrangeaRuntime
import Testing

@testable import NucleicCore

struct ClaudeCredentialBrokerTests {
    private static func login(
        expiresAt: Double,
        refreshToken: String = "refresh",
        scopesJSON: String = #"["user:profile","user:inference"]"#
    ) -> String {
        """
        {"claudeAiOauth":{"accessToken":"access","refreshToken":"\(refreshToken)",        "expiresAt":\(Int(expiresAt)),"scopes":\(scopesJSON)}}
        """
    }

    @Test func parsesRefreshTokenArrayScopesAndExpiry() {
        let json = Self.login(expiresAt: 1_700_000_000_000)
        #expect(ClaudeCredentialBroker.refreshMaterial(from: json) == .init(
            refreshToken: "refresh",
            scopes: ["user:profile", "user:inference"],
            expiresAt: 1_700_000_000_000))
    }

    @Test func parsesSpaceSeparatedScopes() {
        let json = Self.login(
            expiresAt: 1_700_000_000_000,
            scopesJSON: #""user:profile user:inference user:sessions:claude_code""#)
        #expect(ClaudeCredentialBroker.refreshMaterial(from: json)?.scopes == [
            "user:profile", "user:inference", "user:sessions:claude_code",
        ])
    }

    @Test func rejectsIncompleteRefreshMetadata() {
        #expect(ClaudeCredentialBroker.refreshMaterial(
            from: Self.login(expiresAt: 1_000, refreshToken: "")) == nil)
        #expect(ClaudeCredentialBroker.refreshMaterial(
            from: Self.login(expiresAt: 1_000, scopesJSON: "[]")) == nil)
        #expect(ClaudeCredentialBroker.refreshMaterial(
            from: #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","scopes":["s"]}}"#) == nil)
        #expect(ClaudeCredentialBroker.refreshMaterial(from: "not json") == nil)
    }

    @Test func refreshesAtThirtyMinuteBoundary() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let twentyNineMinutes = (now.timeIntervalSince1970 + 29 * 60) * 1_000
        let thirtyMinutes = (now.timeIntervalSince1970 + 30 * 60) * 1_000
        let thirtyOneMinutes = (now.timeIntervalSince1970 + 31 * 60) * 1_000

        #expect(ClaudeCredentialBroker.needsRefresh(expiresAt: twentyNineMinutes, now: now))
        #expect(ClaudeCredentialBroker.needsRefresh(expiresAt: thirtyMinutes, now: now))
        #expect(!ClaudeCredentialBroker.needsRefresh(expiresAt: thirtyOneMinutes, now: now))
    }

    @Test func customLeewayIsHonored() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = (now.timeIntervalSince1970 + 20) * 1_000
        #expect(!ClaudeCredentialBroker.needsRefresh(
            expiresAt: expiry, now: now, leeway: 10))
        #expect(ClaudeCredentialBroker.needsRefresh(
            expiresAt: expiry, now: now, leeway: 30))
    }
}

// MARK: - Companion item E1: no login file in a session home, none read back

/// The broker with the in-memory `LoginStore`, a scripted token endpoint and a temp home. The
/// credentials are sentinels built at run time; no assertion prints one (each is reduced to a
/// `Bool` first), and the home scrub's log is captured through an injected sink.
@Suite("Claude broker: no login file in a session home (E1)", .serialized, .isolatedContainerSettings)
struct ClaudeCredentialBrokerNoLoginFileTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var now: Date { lock.withLock { date } }
    }

    /// The in-memory login store; `onRead` runs on every read, i.e. between the broker's store read
    /// and its return, which is where a home file would have been exported before E1.
    private final class MemoryStore: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        private let onRead: @Sendable () -> Void
        init(_ value: String?, onRead: @escaping @Sendable () -> Void = {}) {
            self.value = value
            self.onRead = onRead
        }
        func read() -> String? {
            onRead()
            return lock.withLock { value }
        }
        func write(_ json: String) -> Bool { lock.withLock { value = json; return true } }
        /// The stored value without running the hook.
        var current: String? { lock.withLock { value } }
        var loginStore: ClaudeCredentialBroker.LoginStore {
            .init(read: { self.read() }, write: { self.write($0) })
        }
    }

    private final class Endpoint: @unchecked Sendable {
        private let lock = NSLock()
        private let status: Int
        private let body: Data
        private var requests = 0
        init(status: Int, body: Data) { self.status = status; self.body = body }
        var calls: Int { lock.withLock { requests } }
        func oauth(_ clock: Clock) -> ClaudeOAuth {
            ClaudeOAuth(transport: { request in
                self.lock.withLock { self.requests += 1 }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: self.status, httpVersion: nil, headerFields: nil)!
                return (self.body, response)
            }, now: { clock.now })
        }
        static func refreshed(access: String, refresh: String) -> Endpoint {
            let object: [String: Any] = [
                "access_token": access, "refresh_token": refresh, "expires_in": 8 * 3600,
                "scope": "user:profile user:inference",
            ]
            return Endpoint(status: 200, body: try! JSONSerialization.data(withJSONObject: object))
        }
        static func transient() -> Endpoint { Endpoint(status: 500, body: Data("{}".utf8)) }
        static func rejecting() -> Endpoint { Endpoint(status: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8)) }
    }

    /// Records that a login file existed in the home when the store was read.
    private final class Sighting: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = false
        func note() { lock.withLock { seen = true } }
        var value: Bool { lock.withLock { seen } }
    }

    private final class LogRecorder: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var lines: [String] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) { lock.withLock { stored.append(message) } }
        func mentions(_ text: String) -> Bool { lines.contains { $0.contains(text) } }
    }

    private static func login(
        access: String, refresh: String, expiresAtMillis: Int
    ) -> String {
        """
        {"claudeAiOauth":{"accessToken":"\(access)","refreshToken":"\(refresh)",\
        "expiresAt":\(expiresAtMillis),"scopes":["user:profile","user:inference"]}}
        """
    }

    private static func expiry(_ seconds: TimeInterval) -> Int {
        Int((start.timeIntervalSince1970 + seconds) * 1_000)
    }

    private static func sentinel(_ label: String) -> String { "SENT-\(label)-\(UUID().uuidString)" }

    /// `home` is `<root>/sess/claude-home`, a real session-shaped home, so the scrub can run on a
    /// genuinely verified value (`verified()`).
    private struct Rig {
        let root: String
        let home: String
        let spec: ContainerSpec
        let sighting: Sighting
        var loginFile: String { (home as NSString).appendingPathComponent(".credentials.json") }
        var loginFileExists: Bool { FileManager.default.fileExists(atPath: loginFile) }
        func cleanup() { try? FileManager.default.removeItem(atPath: root) }

        /// The home as turn setup's check verifies it.
        func verified() throws -> ClaudeSessionHomeScrub.VerifiedHome {
            let transcript = ((root as NSString).appendingPathComponent("sess") as NSString)
                .appendingPathComponent("transcript.jsonl")
            return try ClaudeSessionHomeScrub.verifiedHome(
                transcriptPath: transcript, sessionTag: "abcd1234",
                log: HydrangeaDiscardingLogSink()
            ).get()
        }
    }

    private static func makeRig() throws -> Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("broker-no-login-file-\(UUID().uuidString)").path
        let home = ((root as NSString).appendingPathComponent("sess") as NSString)
            .appendingPathComponent("claude-home")
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let spec = ContainerSpec(
            name: "broker-no-login-file", image: "test", mounts: [], workdir: home,
            env: ["CLAUDE_CONFIG_DIR": home], idleTimeout: 60, agentHomeStaging: home,
            agentHomeWritable: home)
        return Rig(root: root, home: home, spec: spec, sighting: Sighting())
    }

    private static func store(
        _ login: String?, watching rig: Rig
    ) -> MemoryStore {
        let path = rig.loginFile
        let sighting = rig.sighting
        return MemoryStore(login) {
            if FileManager.default.fileExists(atPath: path) { sighting.note() }
        }
    }

    private static func broker(
        store: MemoryStore, endpoint: Endpoint, clock: Clock,
        localRefreshPermitted: ClaudeCredentialBroker.RefreshPolicy? = nil
    ) -> ClaudeCredentialBroker {
        ClaudeCredentialBroker(
            containerManager: nil, oauth: endpoint.oauth(clock), now: { clock.now },
            localRefreshPermitted: localRefreshPermitted, loginStore: store.loginStore)
    }

    // MARK: Preparation never writes a login file

    @Test("E1 broker: far from expiry, no .credentials.json is created and the token returned is the store's")
    func farFromExpiryWritesNoLoginFile() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let access = Self.sentinel("access")
        let original = Self.login(access: access, refresh: Self.sentinel("refresh"),
                                  expiresAtMillis: Self.expiry(8 * 3600))
        let store = Self.store(original, watching: rig)
        let endpoint = Endpoint.rejecting()
        let broker = Self.broker(store: store, endpoint: endpoint, clock: Clock(Self.start))

        let preparation = await broker.prepare(container: rig.spec)

        let tokenIsTheStores = preparation == .ready(accessToken: access)
        #expect(tokenIsTheStores)
        #expect(!rig.loginFileExists)
        #expect(!rig.sighting.value)
        #expect(endpoint.calls == 0)
        #expect(store.current == original)
    }

    @Test("E1 broker: near expiry with a refresh, no .credentials.json at any point and the refreshed token is returned")
    func refreshWritesNoLoginFile() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let refreshedAccess = Self.sentinel("access-new")
        let refreshedRefresh = Self.sentinel("refresh-new")
        let store = Self.store(
            Self.login(access: Self.sentinel("access-old"), refresh: Self.sentinel("refresh-old"),
                       expiresAtMillis: Self.expiry(600)),
            watching: rig)
        let endpoint = Endpoint.refreshed(access: refreshedAccess, refresh: refreshedRefresh)
        let broker = Self.broker(store: store, endpoint: endpoint, clock: Clock(Self.start))

        let preparation = await broker.prepare(container: rig.spec)

        let tokenIsTheRefreshed = preparation == .refreshed(accessToken: refreshedAccess)
        #expect(tokenIsTheRefreshed)
        #expect(endpoint.calls == 1)
        let storeHoldsTheRefresh = store.current?.contains(refreshedRefresh) == true
        #expect(storeHoldsTheRefresh)
        #expect(!rig.loginFileExists)
        #expect(!rig.sighting.value)
    }

    @Test("E1 broker: invalid_grant, no .credentials.json at any point; the unexpired token is still served")
    func invalidGrantWritesNoLoginFile() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let access = Self.sentinel("access")
        let store = Self.store(
            Self.login(access: access, refresh: Self.sentinel("refresh"),
                       expiresAtMillis: Self.expiry(600)),
            watching: rig)
        let endpoint = Endpoint.rejecting()
        let broker = Self.broker(store: store, endpoint: endpoint, clock: Clock(Self.start))

        let preparation = await broker.prepare(container: rig.spec)

        let tokenIsTheStores = preparation == .ready(accessToken: access)
        #expect(tokenIsTheStores)
        #expect(endpoint.calls == 1)
        #expect(!rig.loginFileExists)
        #expect(!rig.sighting.value)
    }

    @Test("E1 broker: a transient refresh failure, no .credentials.json at any point; the unexpired token is served")
    func transientFailureWritesNoLoginFile() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let access = Self.sentinel("access")
        let store = Self.store(
            Self.login(access: access, refresh: Self.sentinel("refresh"),
                       expiresAtMillis: Self.expiry(600)),
            watching: rig)
        let endpoint = Endpoint.transient()
        let broker = Self.broker(store: store, endpoint: endpoint, clock: Clock(Self.start))

        let preparation = await broker.prepare(container: rig.spec)

        let tokenIsTheStores = preparation == .ready(accessToken: access)
        #expect(tokenIsTheStores)
        #expect(endpoint.calls == 1)
        #expect(!rig.loginFileExists)
        #expect(!rig.sighting.value)
    }

    @Test("E1 broker: with the mesh refresh lease held elsewhere, no .credentials.json at any point and no refresh is attempted")
    func leaseHeldElsewhereWritesNoLoginFile() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let access = Self.sentinel("access")
        let store = Self.store(
            Self.login(access: access, refresh: Self.sentinel("refresh"),
                       expiresAtMillis: Self.expiry(600)),
            watching: rig)
        let endpoint = Endpoint.rejecting()
        let broker = Self.broker(
            store: store, endpoint: endpoint, clock: Clock(Self.start),
            localRefreshPermitted: { false })

        let preparation = await broker.prepare(container: rig.spec)

        let tokenIsTheStores = preparation == .ready(accessToken: access)
        #expect(tokenIsTheStores)
        #expect(endpoint.calls == 0)
        #expect(!rig.loginFileExists)
        #expect(!rig.sighting.value)
    }

    // MARK: Injection: a planted login is never read back

    @Test("E1 injection (EH1, EA2): a planted login with a later expiry is removed unread; the store keeps the original byte for byte")
    func aPlantedLoginIsNeverAdopted() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let hostHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("broker-injection-host-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: hostHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: hostHome) }

        let access = Self.sentinel("access")
        let original = Self.login(access: access, refresh: Self.sentinel("refresh"),
                                  expiresAtMillis: Self.expiry(8 * 3600))
        let plantedAccess = Self.sentinel("planted-access")
        let plantedRefresh = Self.sentinel("planted-refresh")
        let planted = Self.login(access: plantedAccess, refresh: plantedRefresh,
                                 expiresAtMillis: Self.expiry(400 * 24 * 3600))
        try Data(planted.utf8).write(to: URL(fileURLWithPath: rig.loginFile))
        let store = MemoryStore(original)
        let broker = Self.broker(store: store, endpoint: Endpoint.rejecting(), clock: Clock(Self.start))
        let log = LogRecorder()

        // Turn setup, then the broker's preparation.
        try ClaudeSessionHomeScrub.scrubHome(
            try rig.verified(), sessionTag: "abcd1234", hostHome: hostHome, log: log)
        let afterScrub = rig.loginFileExists
        let preparation = await broker.prepare(container: rig.spec)

        #expect(!afterScrub)
        #expect(!rig.loginFileExists)
        #expect(store.current == original)
        let tokenIsTheStores = preparation == .ready(accessToken: access)
        #expect(tokenIsTheStores)
        #expect(log.lines == ["Claude session home abcd1234: removed a login file without reading it"])
        #expect(!log.mentions(plantedAccess))
        #expect(!log.mentions(plantedRefresh))
        #expect(!log.mentions(access))
    }

    @Test("E1 (W1): the broker removes nothing from a home: a file planted at the login file's name survives prepare(container:) byte for byte, the store is untouched, and the scrub is what removes it",
          arguments: [0, 600, 8 * 3600])
    func preparationNeitherReadsNorRemovesAPlantedLogin(expiresIn seconds: Int) async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let hostHome = rig.root + "-host"
        try FileManager.default.createDirectory(atPath: hostHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: hostHome) }
        let access = Self.sentinel("access")
        let original = Self.login(access: access, refresh: Self.sentinel("refresh"),
                                  expiresAtMillis: Self.expiry(TimeInterval(seconds)))
        let planted = Self.login(access: Self.sentinel("planted-access"),
                                 refresh: Self.sentinel("planted-refresh"),
                                 expiresAtMillis: Self.expiry(400 * 24 * 3600))
        let plantedBytes = Data(planted.utf8)
        try plantedBytes.write(to: URL(fileURLWithPath: rig.loginFile))
        let store = MemoryStore(original)
        // Far from expiry the token is served as is; nearer, the refresh is attempted and
        // rejected; at 0 it is expired: the preparation's paths are walked.
        let broker = Self.broker(store: store, endpoint: Endpoint.rejecting(), clock: Clock(Self.start))

        _ = await broker.prepare(container: rig.spec)

        #expect(rig.loginFileExists)
        #expect(try Data(contentsOf: URL(fileURLWithPath: rig.loginFile)) == plantedBytes)
        #expect(store.current == original)

        // Also with an API key configured (the early return).
        let keyed = rig.spec.mergingEnvironment(["ANTHROPIC_API_KEY": Self.sentinel("api-key")])
        _ = await broker.prepare(container: keyed)
        #expect(try Data(contentsOf: URL(fileURLWithPath: rig.loginFile)) == plantedBytes)

        // The scrub, at turn setup, is what removes it, unread.
        let log = LogRecorder()
        try ClaudeSessionHomeScrub.scrubHome(
            try rig.verified(), sessionTag: "abcd1234", hostHome: hostHome, log: log)
        #expect(!rig.loginFileExists)
        #expect(log.lines == ["Claude session home abcd1234: removed a login file without reading it"])
    }

    #if !os(Windows)
    @Test("E1 (W1): claude-home swapped for a link after turn setup is not reached by the broker: preparation touches nothing under the link's target")
    func preparationNeverReachesThroughASwappedHome() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let access = Self.sentinel("access")
        let original = Self.login(access: access, refresh: Self.sentinel("refresh"),
                                  expiresAtMillis: Self.expiry(8 * 3600))
        // The host directory a sibling session would point the swapped home at, holding a login.
        let target = rig.root + "-target"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: target) }
        let targetLogin = (target as NSString).appendingPathComponent(".credentials.json")
        let targetBytes = Data(Self.sentinel("host-login").utf8)
        try targetBytes.write(to: URL(fileURLWithPath: targetLogin))
        // The swap: claude-home becomes a link to the directory holding the host's login.
        try FileManager.default.removeItem(atPath: rig.home)
        try FileManager.default.createSymbolicLink(atPath: rig.home, withDestinationPath: target)
        let store = MemoryStore(original)
        let broker = Self.broker(store: store, endpoint: Endpoint.rejecting(), clock: Clock(Self.start))

        _ = await broker.prepare(container: rig.spec)

        #expect(try Data(contentsOf: URL(fileURLWithPath: targetLogin)) == targetBytes)
        #expect(store.current == original)
    }
    #endif

    @Test("E1 (W1): the broker's source removes nothing from a home and nothing under Sources calls removeExportedCredential")
    func theBrokerHasNoRemovalOfAnExportedCredential() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let broker = try String(
            contentsOf: root.appendingPathComponent("Sources/NucleicCore/Claude/ClaudeCredentialBroker.swift"),
            encoding: .utf8)
        let code = broker.components(separatedBy: "\n").filter {
            !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
        }.joined(separator: "\n")
        #expect(!code.contains("removeExportedCredential"))
        // No production caller anywhere in the app target.
        let base = root.appendingPathComponent("Sources", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let callers = text.components(separatedBy: "\n").filter {
                !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") && $0.contains("removeExportedCredential(")
            }
            // Only the function's own declaration may mention it.
            #expect(callers.allSatisfy { $0.contains("func removeExportedCredential(") }, "\(url.lastPathComponent)")
        }
    }

    // MARK: The gate: a fast path for a good token, and a refresh the caller cannot cancel

    /// A flag a test sets and a task polls (every wait in these tests is a condition with a deadline).
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        func set() { lock.withLock { stored = true } }
        var isSet: Bool { lock.withLock { stored } }
    }

    /// Polls `condition` until it holds or `seconds` pass; true when it held.
    private static func eventually(
        seconds: Double = 10, _ condition: @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    /// Holds the broker's operation gate for as long as the test wants: a remote sign-in whose
    /// capture waits for `release`. `started` is set once the gate is held.
    private static func holdTheGate(
        _ broker: ClaudeCredentialBroker, started: Flag, release: Flag
    ) -> Task<ClaudeCredentialBroker.LoginResult, Never> {
        Task {
            await broker.loginRemotely(boundLoopbackPort: nil) { _ in
                started.set()
                // Bounded by the test's own release; a cancelled sleep ends the capture too.
                while !release.isSet { try await Task.sleep(nanoseconds: 5_000_000) }
                throw CancellationError()
            }
        }
    }

    /// A broker over `store` whose token endpoint is `transport`.
    private static func broker(
        store: MemoryStore, clock: Clock, transport: @escaping ClaudeOAuth.Transport
    ) -> ClaudeCredentialBroker {
        ClaudeCredentialBroker(
            containerManager: nil, oauth: ClaudeOAuth(transport: transport, now: { clock.now }),
            now: { clock.now }, loginStore: store.loginStore)
    }

    @Test("Fast path: with the gate held by a long sign-in, a stored valid token outside the refresh window is returned at once", .timeLimit(.minutes(1)))
    func aGoodTokenIsReturnedWhileTheGateIsHeld() async throws {
        let access = Self.sentinel("access")
        let store = MemoryStore(
            Self.login(access: access, refresh: Self.sentinel("refresh"),
                       expiresAtMillis: Self.expiry(8 * 3600)))
        let endpoint = Endpoint.rejecting()
        let broker = Self.broker(store: store, endpoint: endpoint, clock: Clock(Self.start))
        let started = Flag()
        let release = Flag()
        let watchdogFired = Flag()
        let holder = Self.holdTheGate(broker, started: started, release: release)
        defer { release.set() }
        #expect(await Self.eventually { started.isSet })
        // If the fast path were missing the call below would wait for the sign-in: release it
        // after a deadline so a regression fails the assertion instead of hanging the suite.
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            watchdogFired.set()
            release.set()
        }

        let token = await broker.freshAccessToken()
        watchdog.cancel()

        let returnedTheStoredToken = token == access
        #expect(returnedTheStoredToken)
        #expect(!watchdogFired.isSet)
        #expect(endpoint.calls == 0)
        release.set()
        _ = await holder.value
    }

    @Test("Fast path: near expiry the call still waits for the gate, as before, then refreshes", .timeLimit(.minutes(1)))
    func aTokenNearExpiryWaitsForTheGate() async throws {
        let store = MemoryStore(
            Self.login(access: Self.sentinel("access-old"), refresh: Self.sentinel("refresh-old"),
                       expiresAtMillis: Self.expiry(600)))
        let refreshedAccess = Self.sentinel("access-new")
        let endpoint = Endpoint.refreshed(access: refreshedAccess, refresh: Self.sentinel("refresh-new"))
        let broker = Self.broker(store: store, endpoint: endpoint, clock: Clock(Self.start))
        let started = Flag()
        let release = Flag()
        let holder = Self.holdTheGate(broker, started: started, release: release)
        defer { release.set() }
        #expect(await Self.eventually { started.isSet })
        let finished = Flag()
        let call = Task { () -> String? in
            let token = await broker.freshAccessToken()
            finished.set()
            return token
        }

        // Still waiting while the gate is held (a bounded negative check), no refresh yet.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!finished.isSet)
        #expect(endpoint.calls == 0)

        release.set()
        _ = await holder.value
        let token = await call.value
        let refreshed = token == refreshedAccess
        #expect(refreshed)
        #expect(endpoint.calls == 1)
    }

    @Test("Shield: a caller cancelled during a refresh leaves a completed refresh, and the stored login is the new one", .timeLimit(.minutes(1)))
    func aCancelledCallerDoesNotLoseARotation() async throws {
        let oldRefresh = Self.sentinel("refresh-old")
        let newRefresh = Self.sentinel("refresh-new")
        let newAccess = Self.sentinel("access-new")
        let store = MemoryStore(
            Self.login(access: Self.sentinel("access-old"), refresh: oldRefresh,
                       expiresAtMillis: Self.expiry(600)))
        let body = try JSONSerialization.data(withJSONObject: [
            "access_token": newAccess, "refresh_token": newRefresh, "expires_in": 8 * 3600,
            "scope": "user:profile user:inference",
        ] as [String: Any])
        let inFlight = Flag()
        let release = Flag()
        let completed = Flag()
        // A token endpoint that, like a transport which observes cancellation, fails the request
        // when its task is cancelled: without the shield the rotation would never be stored.
        let broker = Self.broker(store: store, clock: Clock(Self.start)) { request in
            inFlight.set()
            while !release.isSet { try await Task.sleep(nanoseconds: 5_000_000) }
            completed.set()
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }
        let call = Task { await broker.freshAccessToken() }
        #expect(await Self.eventually { inFlight.isSet })

        call.cancel()
        // Give the cancellation time to land, then let the endpoint answer.
        try await Task.sleep(nanoseconds: 100_000_000)
        release.set()
        let token = await call.value

        #expect(completed.isSet)
        let storeHoldsTheRotation = store.current?.contains(newRefresh) == true
        #expect(storeHoldsTheRotation)
        let storeStillHoldsTheOld = store.current?.contains(oldRefresh) == true
        #expect(!storeStillHoldsTheOld)
        let returnedTheNewToken = token == newAccess
        #expect(returnedTheNewToken)
    }

    @Test("Shield: the same holds for a turn preparation cancelled during its refresh", .timeLimit(.minutes(1)))
    func aCancelledPreparationDoesNotLoseARotation() async throws {
        let rig = try Self.makeRig()
        defer { rig.cleanup() }
        let newRefresh = Self.sentinel("refresh-new")
        let store = MemoryStore(
            Self.login(access: Self.sentinel("access-old"), refresh: Self.sentinel("refresh-old"),
                       expiresAtMillis: Self.expiry(600)))
        let body = try JSONSerialization.data(withJSONObject: [
            "access_token": Self.sentinel("access-new"), "refresh_token": newRefresh,
            "expires_in": 8 * 3600, "scope": "user:profile user:inference",
        ] as [String: Any])
        let inFlight = Flag()
        let release = Flag()
        let broker = Self.broker(store: store, clock: Clock(Self.start)) { request in
            inFlight.set()
            while !release.isSet { try await Task.sleep(nanoseconds: 5_000_000) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }
        let spec = rig.spec
        let call = Task { await broker.prepare(container: spec) }
        #expect(await Self.eventually { inFlight.isSet })

        call.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)
        release.set()
        let preparation = await call.value

        let storeHoldsTheRotation = store.current?.contains(newRefresh) == true
        #expect(storeHoldsTheRotation)
        if case .refreshed = preparation {} else { Issue.record("expected a refreshed preparation") }
    }
}
