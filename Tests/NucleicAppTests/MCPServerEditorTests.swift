import Foundation
import Testing
@testable import NucleicApp
import NucleicCore

@Suite("MCP server editor")
struct MCPServerEditorTests {
    @Test func shellStyleArgumentsRoundTrip() throws {
        let arguments = try MCPServerEditorLogic.parseArguments("serve --root 'My Folder' \"quoted value\"")
        #expect(arguments == ["serve", "--root", "My Folder", "quoted value"])
        #expect(try MCPServerEditorLogic.parseArguments(MCPServerEditorLogic.formatArguments(arguments)) == arguments)
    }

    @Test func emptyAndEscapedArgumentsRoundTrip() throws {
        let values = ["", "plain", "has space", "a\\b", "say \"hi\""]
        #expect(try MCPServerEditorLogic.parseArguments(MCPServerEditorLogic.formatArguments(values)) == values)
    }

    @Test func malformedArgumentsAreRejected() {
        #expect(throws: MCPServerEditorError.unterminatedQuote) {
            try MCPServerEditorLogic.parseArguments("--name 'unfinished")
        }
    }

    @Test func draftBuildsOwnedStdioConfig() throws {
        var draft = MCPServerDraft()
        draft.name = "filesystem"
        draft.command = "npx"
        draft.arguments = "-y @modelcontextprotocol/server-filesystem /tmp"
        draft.cwd = "/tmp"
        draft.placement = .container
        draft.approvalMode = .autoAllow
        draft.values = [.init(key: "TOKEN", text: "literal")]
        let config = try draft.makeConfig()
        #expect(config.source == .nucleic)
        #expect(config.name == "filesystem")
        #expect(config.placement == .container)
        #expect(config.approvalMode == .autoAllow)
        if case .stdio(let command, let args, let env) = config.transport {
            #expect(command == "npx")
            #expect(args.last == "/tmp")
            #expect(env["TOKEN"] == .literal("literal"))
        } else { Issue.record("expected stdio transport") }
    }

    @Test func draftPreservesExistingSecretReference() throws {
        let ref = MCPSecretRef(id: "kept-secret")
        let config = MCPServerConfig(id: "api", name: "api", source: .nucleic,
            transport: .http(url: try #require(URL(string: "https://example.com/mcp")), headers: ["Authorization": .secret(ref)]))
        let rebuilt = try MCPServerDraft(config: config).makeConfig()
        if case .http(_, let headers) = rebuilt.transport {
            #expect(headers["Authorization"] == .secret(ref))
        } else { Issue.record("expected HTTP transport") }
    }

    /// Two rows with the same variable name used to trap building the env dictionary, so a typo in
    /// the editor crashed the settings window. Saving now fails validation instead.
    @Test func duplicateEnvironmentKeysAreRejected() {
        var draft = MCPServerDraft()
        draft.name = "filesystem"
        draft.command = "npx"
        draft.values = [
            .init(key: "TOKEN", text: "first"),
            .init(key: "TOKEN", text: "second"),
        ]
        #expect(throws: MCPServerEditorError.duplicateKey("TOKEN")) { try draft.makeConfig() }
        #expect(
            MCPServerEditorError.duplicateKey("TOKEN").errorDescription
                == "duplicate variable TOKEN")
    }

    /// Keys are compared after trimming, so rows that only differ by surrounding whitespace are the
    /// same variable and still collide.
    @Test func duplicateKeysAreDetectedAfterTrimming() {
        var draft = MCPServerDraft()
        draft.name = "api"
        draft.transport = .http
        draft.url = "https://example.com/mcp"
        draft.values = [
            .init(key: "Authorization", text: "one"),
            .init(key: "  Authorization  ", text: "two"),
        ]
        #expect(throws: MCPServerEditorError.duplicateKey("Authorization")) {
            try draft.makeConfig()
        }
    }

    @Test func duplicateHTTPHeaderKeysAreRejected() {
        var draft = MCPServerDraft()
        draft.name = "api"
        draft.transport = .http
        draft.url = "https://example.com/mcp"
        draft.values = [
            .init(key: "Authorization", text: "one"),
            .init(key: "Authorization", text: "two", isSecret: true),
        ]
        #expect(throws: MCPServerEditorError.duplicateKey("Authorization")) {
            try draft.makeConfig()
        }
    }

    /// Blank rows are how the editor starts a new variable, so several of them are not a conflict.
    @Test func blankRowsAreDroppedRatherThanColliding() throws {
        var draft = MCPServerDraft()
        draft.name = "filesystem"
        draft.command = "npx"
        draft.values = [
            .init(key: "", text: "ignored"),
            .init(key: "   ", text: "also ignored"),
            .init(key: " TOKEN ", text: "kept"),
        ]
        let config = try draft.makeConfig()
        if case .stdio(_, _, let env) = config.transport {
            #expect(env == ["TOKEN": .literal("kept")])
        } else { Issue.record("expected stdio transport") }
        #expect(MCPServerDraft.normalizedKey(.init(key: "  ", text: "x")) == nil)
        #expect(MCPServerDraft.normalizedKey(.init(key: " TOKEN ", text: "x")) == "TOKEN")
    }

    /// A Secret row with nothing in it would persist a reference to a secret that was never
    /// written, leaving the server broken at launch with no clue why.
    @Test func emptySecretRowsAreRejected() {
        var draft = MCPServerDraft()
        draft.name = "filesystem"
        draft.command = "npx"
        draft.values = [.init(key: "TOKEN", text: "", isSecret: true)]
        #expect(throws: MCPServerEditorError.emptySecret("TOKEN")) { try draft.makeConfig() }
    }

    /// M3 — the keychain is the one thing a failed save leaves behind, so the order matters: a
    /// draft that was never going to validate must not write a secret first and orphan it.
    @Test @MainActor func aDraftThatFailsValidationWritesNoSecret() async {
        let secrets = InMemoryEditorSecrets()
        var draft = MCPServerDraft()
        draft.name = "filesystem"
        draft.command = ""  // stdio with no command: validate() rejects it.
        draft.values = [.init(key: "TOKEN", text: "typed-secret", isSecret: true)]

        await #expect(throws: MCPServerNameError.emptyCommand) {
            try await MCPServerEditorLogic.save(draft: draft, secrets: secrets) { _ in
                Issue.record("commit must not run for a draft that failed validation")
            }
        }
        #expect(secrets.stored.isEmpty)
        #expect(secrets.written.isEmpty)
        #expect(secrets.removed.isEmpty)
    }

    /// …and a save that fails *after* the write — the registry rejecting the config, the keychain
    /// refusing the second row — takes its own writes back out rather than leaving items nothing
    /// references.
    @Test @MainActor func aFailedCommitRemovesTheSecretsItAlreadyWrote() async {
        let secrets = InMemoryEditorSecrets()
        var draft = MCPServerDraft()
        draft.name = "filesystem"
        draft.command = "npx"
        draft.values = [
            .init(key: "TOKEN", text: "typed-secret", isSecret: true),
            .init(key: "OTHER", text: "second-secret", isSecret: true),
        ]

        await #expect(throws: EditorTestError.self) {
            try await MCPServerEditorLogic.save(draft: draft, secrets: secrets) { _ in
                throw EditorTestError.commitFailed
            }
        }
        #expect(secrets.written.count == 2)
        #expect(Set(secrets.removed) == Set(secrets.written))
        #expect(secrets.stored.isEmpty)
    }

    /// The success path: each typed secret is written once, the config that reaches the registry
    /// points at the reference that was actually stored, and the value itself is not in the config.
    @Test @MainActor func aSuccessfulSaveStoresEachSecretAndReferencesIt() async throws {
        let secrets = InMemoryEditorSecrets()
        var draft = MCPServerDraft()
        draft.name = "api"
        draft.transport = .http
        draft.url = "https://example.com/mcp"
        draft.values = [
            .init(key: "Authorization", text: "bearer-value", isSecret: true),
            .init(key: "X-Plain", text: "visible"),
        ]

        var saved: MCPServerConfig?
        try await MCPServerEditorLogic.save(draft: draft, secrets: secrets) { saved = $0 }

        let config = try #require(saved)
        guard case .http(_, let headers) = config.transport else {
            Issue.record("expected HTTP transport")
            return
        }
        guard case .secret(let ref) = headers["Authorization"] else {
            Issue.record("expected a secret reference")
            return
        }
        #expect(secrets.stored[ref.id] == "bearer-value")
        #expect(secrets.removed.isEmpty)
        #expect(headers["X-Plain"] == .literal("visible"))
    }

    /// M7 — the registry drops a repo-supplied entry whose trusted hash is missing, so Settings
    /// reporting it as trusted told the user a server was live that would never start. `nil == nil`
    /// is "nothing was reviewed", not "reviewed and unchanged".
    @Test func repoSourcedTrustNeedsBothHashes() throws {
        func config(hash: String?) -> MCPServerConfig {
            MCPServerConfig(
                id: "repo", name: "repo", source: .mcpJSON,
                transport: .stdio(command: "/usr/bin/true", args: [], env: [:]),
                placement: .container, enabled: false, sourceContentHash: hash)
        }
        func override(enabled: Bool, hash: String?) -> MCPServerOverride {
            MCPServerOverride(serverID: "repo", enabled: enabled, trustedContentHash: hash)
        }

        #expect(MCPRepoSourced.trust(config: config(hash: "abc"), override: nil) == .notEnabled)
        #expect(MCPRepoSourced.trust(
            config: config(hash: "abc"), override: override(enabled: false, hash: "abc"))
            == .notEnabled)
        #expect(MCPRepoSourced.trust(
            config: config(hash: nil), override: override(enabled: true, hash: nil))
            == .needsReview)
        #expect(MCPRepoSourced.trust(
            config: config(hash: "abc"), override: override(enabled: true, hash: nil))
            == .needsReview)
        #expect(MCPRepoSourced.trust(
            config: config(hash: nil), override: override(enabled: true, hash: "abc"))
            == .needsReview)
        #expect(MCPRepoSourced.trust(
            config: config(hash: "abc"), override: override(enabled: true, hash: "abc"))
            == .trusted)
        #expect(MCPRepoSourced.trust(
            config: config(hash: "def"), override: override(enabled: true, hash: "abc"))
            == .changed)
    }

    @Test func secretRowWithAStoredReferenceNeedsNoTypedValue() throws {
        let ref = MCPSecretRef(id: "stored")
        var draft = MCPServerDraft()
        draft.name = "filesystem"
        draft.command = "npx"
        draft.values = [.init(key: "TOKEN", text: "", secretRef: ref, isSecret: true)]
        let config = try draft.makeConfig()
        if case .stdio(_, _, let env) = config.transport {
            #expect(env["TOKEN"] == .secret(ref))
        } else { Issue.record("expected stdio transport") }
    }
}

private enum EditorTestError: Error { case commitFailed }

/// Stands in for the keychain so the save path's ordering is observable: `written` is every
/// reference the save asked to store, in order, and `stored` is what is actually left behind.
private final class InMemoryEditorSecrets: MCPEditorSecretWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private var writes: [String] = []
    private var removals: [String] = []

    var stored: [String: String] { lock.withLock { storage } }
    var written: [String] { lock.withLock { writes } }
    var removed: [String] { lock.withLock { removals } }

    func set(_ value: String, for ref: MCPSecretRef) throws {
        lock.withLock { storage[ref.id] = value; writes.append(ref.id) }
    }

    func remove(_ ref: MCPSecretRef) throws {
        lock.withLock { storage[ref.id] = nil; removals.append(ref.id) }
    }
}
