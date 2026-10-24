import Foundation
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces
import Testing

@testable import HydrangeadCore

@Suite struct HydrangeadCredentialDelegateTests {
    struct Harness {
        let directory: URL
        let store: HydrangeadCredentialStore
        let oauth: HydrangeadOAuthCredentials
        let delegate: HydrangeadCredentialDelegate

        init() {
            directory = CredentialFixtures.temporaryDirectory("hyd-cred-delegate")
            store = HydrangeadCredentialStore(directory: directory.appendingPathComponent("secrets"))
            oauth = HydrangeadOAuthCredentials(
                store: store, transport: ScriptedTransport().transport, log: { _ in })
            delegate = HydrangeadCredentialDelegate(
                store: store, oauth: oauth, deviceID: "daemon-1", log: { _ in })
        }

        /// A second delegate over the same files, as after a restart.
        func restarted() -> HydrangeadCredentialDelegate {
            HydrangeadCredentialDelegate(store: store, oauth: oauth, deviceID: "daemon-1", log: { _ in })
        }

        var port: HydrangeadCredentialPort {
            HydrangeadCredentialPort(directory: store.directory, oauth: oauth)
        }

        func need() async throws -> WireCredentialNeed {
            try #require(await delegate.credentialNeed(tombstones: []))
        }

        /// One record sealed to `key` the way a device's provider seals it: the kind is the AAD.
        func record(
            _ kind: CredentialKind, _ text: String, to key: Data, updatedAt: Date = Date(),
            lineage: Date? = nil, additionalData: Data? = nil
        ) throws -> SealedCredentialRecord {
            let box = try SealedCredentialBox.seal(
                Data(text.utf8), to: key, additionalData: additionalData ?? Data(kind.rawValue.utf8))
            return SealedCredentialRecord(kind: kind, updatedAt: updatedAt, box: box, lineage: lineage)
        }

        func provision(_ records: [SealedCredentialRecord]) async -> [CredentialKind] {
            await delegate.landCredentialProvision(
                SealedCredentialEnvelope(records: records), from: "mac-1", tombstones: []
            ).landedKinds
        }

        func markNeedsLogin(_ kind: CredentialKind) throws {
            try store.setStatus(
                .init(
                    state: .needsLogin, attemptedAt: Date().timeIntervalSince1970 + 3600,
                    detail: "the provider rejected the refresh token"),
                kind: kind)
        }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    static func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? Int ?? 0) & 0o777
    }

    static func login(_ name: String, label: String, at moment: Date) throws -> String {
        try CredentialFixtures.login(
            try CredentialFixtures.provider(name), access: label, refresh: "refresh-\(label)", at: moment)
    }

    @Test("the need lists only absent and needs-login kinds, less deleted ones, with a sealing key stable across restarts in a 0600 file")
    func need() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let empty = try await h.need()
        #expect(Set(empty.kinds) == Set(h.oauth.providers.map(\.kind) + HydrangeadCredentialReport.keyKinds))
        #expect(empty.sealingPublicKey.count == 32)
        let keyFile = h.store.sealingKeyURL
        #expect(try Data(contentsOf: keyFile).count == 32)
        #expect(try Self.mode(keyFile) == 0o600)

        try CredentialFixtures.seed(h.store, try CredentialFixtures.provider("codex"))
        try CredentialFixtures.seed(h.store, try CredentialFixtures.provider("claude"))
        try h.markNeedsLogin(.claudeOAuth)
        try h.store.write("xai-key", kind: .xaiAPIKey)
        let restarted = try #require(await h.restarted().credentialNeed(tombstones: []))
        #expect(restarted.sealingPublicKey == empty.sealingPublicKey)
        // Codex's login is usable, so its key is not asked for; Claude's is not, so its key is.
        #expect(Set(restarted.kinds) == [.claudeOAuth, .grokAuth, .anthropicAPIKey])

        let stone = CredentialTombstone(kind: .grokAuth, deletedAt: Date(), originDeviceID: "mac-1")
        let lessDeleted = try #require(await h.delegate.credentialNeed(tombstones: [stone]))
        #expect(Set(lessDeleted.kinds) == [.claudeOAuth, .anthropicAPIKey])
    }

    @Test("a provision lands the login byte for byte, clears needs-login, replaces every CLI copy, and the port serves the home")
    func landsLogin() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let kind = CredentialKind.codexAuth
        let start = Date().addingTimeInterval(-7200)
        try h.store.write(try Self.login("codex", label: "old", at: start), kind: kind)
        try h.store.setStatus(.init(state: .signedIn, refreshedAt: Date().timeIntervalSince1970), kind: kind)
        // The CLI copies of the previous login: the daemon's own home and a running session's.
        let daemonHome = try #require(await h.oauth.home(for: kind))
        let session = SessionID(rawValue: "S-run")
        let sessionHome = try #require(await h.oauth.home(for: kind, session: session))
        try h.markNeedsLogin(kind)
        #expect(try await h.need().kinds.contains(kind))

        let fresh = try Self.login("codex", label: "new", at: Date())
        let landed = await h.provision([try h.record(kind, fresh, to: try await h.need().sealingPublicKey)])
        #expect(landed == [kind])
        #expect(try Data(contentsOf: h.store.credentialURL(kind)) == Data(fresh.utf8))
        #expect(h.store.status(kind)?.state == .signedIn)
        #expect(!(try await h.need().kinds.contains(kind)))
        // The daemon's copy is dropped (written again when a run asks); its home is kept.
        let homeFile = daemonHome.appendingPathComponent("auth.json")
        #expect(!FileManager.default.fileExists(atPath: homeFile.path))
        #expect(FileManager.default.fileExists(atPath: h.oauth.sessionHomesDirectory(kind).path))
        // A running session's copy is rewritten in place, through the directory its container mounts.
        #expect(HydrangeadCredentialStore.text(at: sessionHome.appendingPathComponent("auth.json")) == fresh)

        let host = try await h.port.agentEnvironment(for: .codexExec, placement: .host)
        #expect(host == ["CODEX_HOME": daemonHome.path])
        #expect(HydrangeadCredentialStore.text(at: homeFile) == fresh)
        let guest = HydrangeadSessionPlacement.credentialHomeGuestPath(kind)
        let container = ContainerSpec(
            name: "c", image: "i",
            mounts: [ContainerSpec.Mount(host: sessionHome.path, container: guest, readOnly: false)],
            workdir: "/", env: [:], idleTimeout: 1, agentHomeStaging: "/s", agentHomeWritable: "/h")
        let inContainer = try await h.port.agentEnvironment(for: .codex, placement: .container(container))
        #expect(inContainer == ["CODEX_HOME": guest])
    }

    @Test("each OAuth kind's provision is checked by its plugin's codec and lands as the provider's own file", arguments: ["claude", "codex", "grok"])
    func everyLogin(name: String) async throws {
        let h = Harness()
        defer { h.cleanup() }
        let provider = try CredentialFixtures.provider(name)
        let key = try await h.need().sealingPublicKey
        #expect(await h.provision([try h.record(provider.kind, "{\"not\":\"a login\"}", to: key)]).isEmpty)
        #expect(h.store.read(provider.kind) == nil)
        let json = try Self.login(name, label: "1", at: Date())
        #expect(await h.provision([try h.record(provider.kind, json, to: key)]) == [provider.kind])
        #expect(try Data(contentsOf: h.store.credentialURL(provider.kind)) == Data(json.utf8))
        #expect(try Self.mode(h.store.credentialURL(provider.kind)) == 0o600)
    }

    @Test("an older login is refused unless its lineage is newer than the stored file, and a fresher CLI copy wins too")
    func olderLogin() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let kind = CredentialKind.codexAuth
        let key = try await h.need().sealingPublicKey
        let now = Date()
        let current = try Self.login("codex", label: "current", at: now)
        try h.store.write(current, kind: kind)
        let older = try Self.login("codex", label: "older", at: now.addingTimeInterval(-3600))
        #expect(await h.provision([try h.record(kind, older, to: key, updatedAt: now.addingTimeInterval(-3600))]).isEmpty)
        #expect(h.store.read(kind) == current)

        // A session's CLI refreshed past the stored login: a provision between the two is stale.
        let session = try #require(await h.oauth.home(for: kind, session: SessionID(rawValue: "S-1")))
        let cli = try Self.login("codex", label: "cli", at: now.addingTimeInterval(7200))
        try HydrangeadCredentialStore.writeSecret(Data(cli.utf8), to: session.appendingPathComponent("auth.json"))
        let between = try Self.login("codex", label: "between", at: now.addingTimeInterval(3600))
        #expect(await h.provision([try h.record(kind, between, to: key)]).isEmpty)
        #expect(h.store.read(kind) == current)

        // A sign-in made elsewhere after the stored file was written replaces it whatever its stamps.
        let relogin = try h.record(kind, older, to: key, lineage: now.addingTimeInterval(60))
        #expect(await h.provision([relogin]) == [kind])
        #expect(h.store.read(kind) == older)
        #expect(HydrangeadCredentialStore.text(at: session.appendingPathComponent("auth.json")) == older)
    }

    @Test("a static key lands when newer than its file and is refused when older")
    func staticKey() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let key = try await h.need().sealingPublicKey
        #expect(await h.provision([try h.record(.openAIAPIKey, "sk-1", to: key)]) == [.openAIAPIKey])
        #expect(h.store.read(.openAIAPIKey) == "sk-1")
        let stale = try h.record(.openAIAPIKey, "sk-0", to: key, updatedAt: Date(timeIntervalSince1970: 1))
        #expect(await h.provision([stale]).isEmpty)
        #expect(h.store.read(.openAIAPIKey) == "sk-1")
        let newer = try h.record(.openAIAPIKey, "sk-2", to: key, updatedAt: Date().addingTimeInterval(60))
        #expect(await h.provision([newer]) == [.openAIAPIKey])
        #expect(try await h.port.agentEnvironment(for: .codex, placement: .host) == ["OPENAI_API_KEY": "sk-2"])
    }

    @Test("a box sealed to another key, re-labelled as another kind, a project-key bundle or an unknown kind writes nothing")
    func refusals() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let key = try await h.need().sealingPublicKey
        let other = Harness()
        defer { other.cleanup() }
        let otherKey = try #require(await other.delegate.sealingPublicKey())
        let json = try Self.login("codex", label: "1", at: Date())
        let refused = await h.provision([
            try h.record(.codexAuth, json, to: otherKey),
            try h.record(.codexAuth, json, to: key, additionalData: Data(CredentialKind.grokAuth.rawValue.utf8)),
            try h.record(.hydrangeaProjectKeyBundle, "{}", to: key),
            try h.record(.githubToken, "ghp-1", to: key),
            try h.record(.anthropicAPIKey, "   ", to: key),
        ])
        #expect(refused.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: h.store.directory.path)
        #expect(names == ["credential-sealing.key"])
        // The same refusals hold for a pushed update, from an authenticated sender or not.
        let bundle = SealedCredentialEnvelope(records: [try h.record(.hydrangeaProjectKeyBundle, "{}", to: key)])
        #expect(await h.delegate.landCredentialUpdate(bundle, tombstones: []).landedKinds.isEmpty)
        #expect(await h.delegate.landCredentialUpdate(bundle, from: "mac-1", kind: .mac, tombstones: []).landedKinds.isEmpty)
        let update = SealedCredentialEnvelope(records: [try h.record(.codexAuth, json, to: key)])
        #expect(await h.delegate.landCredentialUpdate(update, from: "mac-1", kind: .mac, tombstones: []).landedKinds == [.codexAuth])
    }

    @Test("a tombstone deletes the file, its status and every home, and leaves the sealing key")
    func tombstone() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let kind = CredentialKind.codexAuth
        let key = try await h.need().sealingPublicKey
        try CredentialFixtures.seed(h.store, try CredentialFixtures.provider("codex"))
        _ = try #require(await h.oauth.home(for: kind))
        _ = try #require(await h.oauth.home(for: kind, session: SessionID(rawValue: "S-1")))
        let stamps = await h.delegate.credentialRevisionStamps(for: [kind, .grokAuth])
        #expect(stamps.map(\.kind) == [kind])
        #expect(stamps.first?.updatedAt == h.store.modificationDate(kind))

        await h.delegate.deleteCredentialMaterial(HydrangeaCredentialDeletionBatch(tombstones: [
            CredentialTombstone(kind: kind, deletedAt: Date(), originDeviceID: "mac-1"),
            CredentialTombstone(kind: .hydrangeaProjectKeyBundle, deletedAt: Date(), originDeviceID: "mac-1"),
        ]))
        #expect(h.store.read(kind) == nil && h.store.status(kind) == nil)
        #expect(!FileManager.default.fileExists(atPath: h.store.homeDirectory(kind).path))
        #expect(try await h.need().sealingPublicKey == key)
    }

    @Test("the daemon seals nothing, holds no pool credential, and reports what it holds with no secret")
    func gives() async throws {
        let h = Harness()
        defer { h.cleanup() }
        try CredentialFixtures.seed(h.store, try CredentialFixtures.provider("codex"))
        try CredentialFixtures.seed(h.store, try CredentialFixtures.provider("claude"))
        try h.markNeedsLogin(.claudeOAuth)
        try h.store.write("xai-key", kind: .xaiAPIKey)
        let need = try await h.need()
        let asked = WireCredentialNeed(kinds: [.codexAuth, .xaiAPIKey], sealingPublicKey: need.sealingPublicKey)
        #expect(await h.delegate.sealCredentials(for: asked, tombstones: []) == nil)
        #expect(await h.delegate.sealCredentials(for: asked, requestedBy: "mac-1", kind: .cloud, tombstones: []) == nil)
        #expect(await h.delegate.runnerPoolCredential() == nil)

        let manifest = try #require(await h.delegate.credentialManifest(tombstones: []))
        #expect(manifest.sealingPublicKey == need.sealingPublicKey)
        #expect(manifest.records.map(\.kind) == [.codexAuth, .xaiAPIKey])
        #expect(manifest.records.allSatisfy { $0.provenanceDeviceID == "daemon-1" })
        #expect(manifest.records.first?.updatedAt == h.store.modificationDate(.codexAuth))

        let statuses = Dictionary(
            uniqueKeysWithValues: await h.delegate.providerAuthStatuses().map { ($0.provider.rawValue, $0) })
        #expect(statuses.count == 3)
        #expect(statuses["codex"]?.authenticated == true && statuses["codex"]?.method == "oauth")
        #expect(statuses["claude"]?.authenticated == false && statuses["claude"]?.method == nil)
        #expect(statuses["grok"]?.authenticated == true && statuses["grok"]?.method == "apiKey")
        #expect(statuses.values.allSatisfy { !$0.canBrokerLogin })
    }

    @Test("a sign-in asked of this host finishes at once, pointing at hydrangead login")
    func agentLogin() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let stream = await h.delegate.beginAgentLogin(
            WireAgentLoginBegin(requestID: "r-1", provider: .codex), from: "mac-1")
        var events: [HydrangeaAgentLoginEvent] = []
        for await event in stream { events.append(event) }
        guard events.count == 1, case .result(let result) = events[0] else {
            Issue.record("expected one result, got \(events)")
            return
        }
        #expect(result.requestID == "r-1" && !result.succeeded)
        #expect(result.error?.contains("hydrangead login codex") == true)
        await h.delegate.deliverAgentLoginCallback(
            WireAgentLoginCallback(requestID: "r-1", code: "c"))
        await h.delegate.cancelAgentLogin(requestID: "r-1")
    }
}

extension HydrangeadCredentialDelegateTests {
    @Test("an API key is asked for only while its provider has no usable login; the login kinds are asked for as before")
    func needSkipsKeysOfSignedInProviders() async throws {
        let h = Harness()
        defer { h.cleanup() }
        let codex = try CredentialFixtures.provider("codex")
        let claude = try CredentialFixtures.provider("claude")
        let grok = try CredentialFixtures.provider("grok")
        // Nothing stored: every kind.
        #expect(Set(try await h.need().kinds).isSuperset(of: [.openAIAPIKey, .anthropicAPIKey, .xaiAPIKey]))

        try CredentialFixtures.seed(h.store, codex)
        #expect(!(try await h.need().kinds.contains(.openAIAPIKey)))
        #expect(try await h.need().kinds.contains(.anthropicAPIKey))
        #expect(try await h.need().kinds.contains(.xaiAPIKey))

        // A login that needs a new sign-in is no login: its key is asked for again.
        try CredentialFixtures.seed(h.store, claude)
        #expect(!(try await h.need().kinds.contains(.anthropicAPIKey)))
        try h.markNeedsLogin(.claudeOAuth)
        let need = try await h.need().kinds
        #expect(need.contains(.claudeOAuth) && need.contains(.anthropicAPIKey))

        try CredentialFixtures.seed(h.store, grok)
        let all = try await h.need().kinds
        #expect(!all.contains(.grokAuth) && !all.contains(.xaiAPIKey) && !all.contains(.openAIAPIKey))
    }

    @Test("the daemon's node advertises that it ingests sealed credentials")
    func advertisesSealedCredentials() async {
        let observation = HydrangeadNodeObservation(
            hostInfo: HostInfo(hostID: "h", hostName: "x"), kind: .cloud, controller: nil)
        let capabilities = await observation.hostSnapshot().capabilities
        #expect(capabilities.canReceiveSealedCredentials)
    }
}
