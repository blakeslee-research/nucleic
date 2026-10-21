import Foundation
import HydrangeaPluginGrok
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The persistence half of Grok sign-in (LOGIN SYNC): the newest-wins rule that keeps a
/// containerized login coherent with `~/.grok/auth.json`, the merge that must never drop a user's
/// other scope, and the validity gate that stops a signed-out-looking file propagating across the
/// mesh. The pure comparators live in NucleicProtocol so the phone reconciles identically — they're
/// exercised here through the `GrokAuthFile` facade the Mac and the runner call.
///
/// The file writes go to a temp directory, never `~/.grok`.
struct GrokAuthFileTests {
    // MARK: - Fixtures

    /// An entry shaped exactly like the one Nucleic writes and the CLI (v0.2.117) accepts.
    private static func entry(
        key: String = "xai-access-token", refresh: String = "xai-refresh-token",
        expiresAt: String = "2026-08-09T12:00:00Z", authMode: String = "oidc",
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var entry: [String: Any] = [
            "key": key,
            "access_token": key,
            "refresh_token": refresh,
            "expires_at": expiresAt,
            "create_time": "2026-08-09T11:00:00Z",
            "issuer": GrokOAuth.issuer,
            "token_type": "Bearer",
            "client_id": GrokOAuth.clientID,
            "user_id": "user-1",
            "scopes": GrokOAuth.scopes,
            "auth_mode": authMode,
            "principal_type": "user",
            "principal_id": "user-1",
            "oidc_issuer": GrokOAuth.issuer,
            "oidc_client_id": GrokOAuth.clientID,
        ]
        for (k, v) in extra { entry[k] = v }
        return entry
    }

    private static func json(_ scopes: [String: [String: Any]]) -> String {
        String(
            data: try! JSONSerialization.data(withJSONObject: scopes, options: [.sortedKeys]),
            encoding: .utf8)!
    }

    /// A whole `auth.json` carrying just Nucleic's x.ai scope.
    private static func login(
        key: String = "xai-access-token", expiresAt: String = "2026-08-09T12:00:00Z",
        authMode: String = "oidc", extra: [String: Any] = [:]
    ) -> String {
        json([GrokOAuth.scopeID: entry(
            key: key, expiresAt: expiresAt, authMode: authMode, extra: extra)])
    }

    private func object(_ json: String) throws -> [String: Any] {
        try #require(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func tempAuthFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-auth-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("auth.json")
    }

    // MARK: - Validity

    /// The CLI deserializes an entry into a struct with four required fields, then *filters* by
    /// `auth_mode`. Both halves matter: a file that fails either reads as signed out, so
    /// propagating it to a runner would sign that runner out.
    @Test func validLoginNeedsTheRequiredFields() {
        #expect(GrokAuthFile.isValidLogin(Self.login()))
        for missing in ["key", "create_time", "user_id", "auth_mode"] {
            var entry = Self.entry()
            entry.removeValue(forKey: missing)
            #expect(!GrokAuthFile.isValidLogin(Self.json([GrokOAuth.scopeID: entry])),
                "an entry with no \(missing) must not read as a login")
        }
        #expect(!GrokAuthFile.isValidLogin(Self.login(key: "")))
        #expect(!GrokAuthFile.isValidLogin("not json"))
        #expect(!GrokAuthFile.isValidLogin("{}"))
    }

    /// `grok` and `web_login` deserialize but are then skipped as the legacy grok.com web session —
    /// the CLI reports `found: false` and behaves as signed out. Only the selectable modes count.
    @Test func authModeMustBeOneTheCLIWillSelect() {
        #expect(GrokAuthFile.isValidLogin(Self.login(authMode: "oidc")))
        #expect(GrokAuthFile.isValidLogin(Self.login(authMode: "external")))
        #expect(GrokAuthFile.isValidLogin(Self.login(authMode: "api_key")))
        #expect(!GrokAuthFile.isValidLogin(Self.login(authMode: "web_login")))
        #expect(!GrokAuthFile.isValidLogin(Self.login(authMode: "grok")))
    }

    /// A file whose ONLY entry is the legacy web-login scope reads as signed out, even though it
    /// parses — this is what stops `hostLoginJSON` offering it to the mesh as a credential.
    @Test func legacyWebLoginScopeAloneIsNotALogin() throws {
        let legacy = Self.json([
            "https://accounts.x.ai/sign-in": Self.entry(authMode: "web_login"),
        ])
        #expect(!GrokAuthFile.isValidLogin(legacy))

        let file = tempAuthFile()
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try legacy.write(to: file, atomically: true, encoding: .utf8)
        #expect(GrokAuthFile.hostLoginJSON(at: file) == nil)
        #expect(!GrokAuthFile.hasHostLogin(at: file))
    }

    @Test func accountLabelPrefersEmail() {
        #expect(GrokAuthFile.accountLabel(
            Self.login(extra: ["email": "pilot@x.ai"])) == "pilot@x.ai")
        #expect(GrokAuthFile.accountLabel(
            Self.login(extra: ["principal_display_name": "Pilot"])) == "Pilot")
        #expect(GrokAuthFile.accountLabel(Self.login()) == nil)
    }

    // MARK: - Freshness / newest-wins

    @Test func expiresAtIsTheFreshnessStamp() {
        let stamp = GrokAuthFile.expiresAt(Self.login(expiresAt: "2026-08-09T12:00:00Z"))
        #expect(stamp == 1_786_276_800)
        // Fractional seconds (what a future CLI might emit) parse too, and sort strictly later.
        let fractional = GrokAuthFile.expiresAt(Self.login(expiresAt: "2026-08-09T12:00:00.500Z"))
        #expect(fractional != nil && fractional! > stamp!)
        #expect(GrokAuthFile.expiresAt("not json") == nil)
    }

    @Test func replacesOnlyWhenStrictlyNewer() {
        let current = Self.login(key: "old", expiresAt: "2026-08-09T12:00:00Z")
        #expect(GrokAuthFile.shouldReplace(
            candidate: Self.login(key: "rotated", expiresAt: "2026-08-09T13:00:00Z"),
            current: current))
        #expect(!GrokAuthFile.shouldReplace(
            candidate: Self.login(key: "stale", expiresAt: "2026-08-09T11:00:00Z"),
            current: current))
        // Same expiry is not newer — re-seeding an unchanged login must not thrash the file.
        #expect(!GrokAuthFile.shouldReplace(
            candidate: Self.login(key: "sibling", expiresAt: "2026-08-09T12:00:00Z"),
            current: current))
        #expect(!GrokAuthFile.shouldReplace(candidate: current, current: current))
    }

    @Test func seedsAMissingOrUnreadableDestination() {
        // This is what pushes the host login into a fresh container home at turn start.
        let candidate = Self.login()
        #expect(GrokAuthFile.shouldReplace(candidate: candidate, current: nil))
        #expect(GrokAuthFile.shouldReplace(candidate: candidate, current: "not json"))
        // …but a truncated or signed-out candidate never wins, however stale the destination.
        #expect(!GrokAuthFile.shouldReplace(candidate: "not json", current: candidate))
        #expect(!GrokAuthFile.shouldReplace(
            candidate: Self.login(authMode: "web_login"), current: candidate))
    }

    // MARK: - Merge

    /// A Nucleic sign-in must never drop a user's separate enterprise-OIDC scope, and must preserve
    /// fields inside the entry it replaces that this build doesn't know about.
    @Test func mergePreservesForeignScopesAndUnknownFields() throws {
        let foreignScope = "https://sso.acme.example::acme-client"
        let current = Self.json([
            foreignScope: Self.entry(key: "acme-token"),
            GrokOAuth.scopeID: Self.entry(key: "old", extra: ["future_field": "keep-me?"]),
        ])
        let candidate = Self.login(key: "new", expiresAt: "2026-08-09T13:00:00Z")

        let merged = try #require(GrokCredentialFormat.merge(candidate: candidate, into: current))
        let root = try object(merged)
        // The other issuer's entry survives untouched.
        let foreign = try #require(root[foreignScope] as? [String: Any])
        #expect(foreign["key"] as? String == "acme-token")
        // Ours is replaced wholesale by the fresh credential (the entry is one credential, not a
        // patch target — a stale sibling field would be worse than dropping it).
        let ours = try #require(root[GrokOAuth.scopeID] as? [String: Any])
        #expect(ours["key"] as? String == "new")
        #expect(ours["future_field"] == nil)
    }

    /// Unknown fields the *candidate* carries ride through the merge — the writer never re-derives
    /// the entry, so a field a newer CLI adds is preserved as-is.
    @Test func mergeKeepsUnknownFieldsOnTheIncomingEntry() throws {
        let candidate = Self.login(extra: ["workspace_id": "ws-9", "future_flag": true])
        let merged = try #require(
            GrokCredentialFormat.merge(candidate: candidate, into: Self.login(key: "old")))
        let ours = try #require(try object(merged)[GrokOAuth.scopeID] as? [String: Any])
        #expect(ours["workspace_id"] as? String == "ws-9")
        #expect(ours["future_flag"] as? Bool == true)
    }

    @Test func mergeToleratesAMissingOrGarbledDestination() {
        let candidate = Self.login()
        #expect(GrokCredentialFormat.merge(candidate: candidate, into: nil) == candidate)
        #expect(GrokCredentialFormat.merge(candidate: candidate, into: "half-written{") == candidate)
        #expect(GrokCredentialFormat.merge(candidate: "not json", into: candidate) == nil)
    }

    // MARK: - Writing

    @Test func writeLandsMergedAt0600AndHonorsNewestWins() throws {
        let file = tempAuthFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        #expect(GrokAuthFile.write(Self.login(key: "first"), to: file))
        let mode = try FileManager.default.attributesOfItem(
            atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.uint16Value == 0o600)
        #expect(GrokAuthFile.hostLoginJSON(at: file).map(GrokAuthFile.isValidLogin) == true)

        // A stale candidate is refused…
        #expect(!GrokAuthFile.write(
            Self.login(key: "stale", expiresAt: "2026-08-09T11:00:00Z"), to: file))
        #expect(try object(String(contentsOf: file, encoding: .utf8))[GrokOAuth.scopeID]
            .flatMap { ($0 as? [String: Any])?["key"] as? String } == "first")

        // …a genuinely newer one lands.
        #expect(GrokAuthFile.write(
            Self.login(key: "rotated", expiresAt: "2026-08-09T13:00:00Z"), to: file))
        #expect(try object(String(contentsOf: file, encoding: .utf8))[GrokOAuth.scopeID]
            .flatMap { ($0 as? [String: Any])?["key"] as? String } == "rotated")
    }

    /// An explicit sign-in is authoritative: the user may be switching accounts, so a
    /// later-expiring token for the *previous* account must not win. Only the broker passes `force`.
    @Test func forceOverridesNewestWinsForAnExplicitSignIn() throws {
        let file = tempAuthFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(GrokAuthFile.write(Self.login(key: "account-a", expiresAt: "2026-08-09T20:00:00Z"), to: file))
        #expect(GrokAuthFile.write(
            Self.login(key: "account-b", expiresAt: "2026-08-09T12:00:00Z"), to: file, force: true))
        #expect(try object(String(contentsOf: file, encoding: .utf8))[GrokOAuth.scopeID]
            .flatMap { ($0 as? [String: Any])?["key"] as? String } == "account-b")
    }

    @Test func copyIfNewerMovesOnlyAFresherValidLogin() throws {
        let source = tempAuthFile()
        let destination = tempAuthFile()
        defer {
            try? FileManager.default.removeItem(at: source.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
        }
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Container→host after a turn's in-place refresh: the fresher token wins.
        try Self.login(key: "refreshed", expiresAt: "2026-08-09T13:00:00Z")
            .write(to: source, atomically: true, encoding: .utf8)
        #expect(GrokAuthFile.write(Self.login(key: "host", expiresAt: "2026-08-09T12:00:00Z"), to: destination))
        GrokAuthFile.copyIfNewer(from: source.path, to: destination.path)
        #expect(try object(String(contentsOf: destination, encoding: .utf8))[GrokOAuth.scopeID]
            .flatMap { ($0 as? [String: Any])?["key"] as? String } == "refreshed")

        // A signed-out source never overwrites a good destination.
        try Self.login(key: "legacy", expiresAt: "2026-08-09T23:00:00Z", authMode: "web_login")
            .write(to: source, atomically: true, encoding: .utf8)
        GrokAuthFile.copyIfNewer(from: source.path, to: destination.path)
        #expect(try object(String(contentsOf: destination, encoding: .utf8))[GrokOAuth.scopeID]
            .flatMap { ($0 as? [String: Any])?["key"] as? String } == "refreshed")

        // A missing source is a no-op, not a wipe.
        GrokAuthFile.copyIfNewer(from: tempAuthFile().path, to: destination.path)
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    /// The local half of a mesh-wide "sign out everywhere": the whole file goes, not one scope — a
    /// revocation the user asked for should not leave a stale sibling entry behind.
    @Test func clearRemovesTheWholeFile() throws {
        let file = tempAuthFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(GrokAuthFile.write(Self.login(), to: file))
        GrokAuthFile.clear(at: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(!GrokAuthFile.hasHostLogin(at: file))
        // Idempotent.
        GrokAuthFile.clear(at: file)
    }
}
