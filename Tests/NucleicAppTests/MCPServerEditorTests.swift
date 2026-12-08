import Foundation
import Testing
@testable import NucleicApp
import NucleicCore

@Suite("MCP server editor")
struct MCPServerEditorTests {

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
