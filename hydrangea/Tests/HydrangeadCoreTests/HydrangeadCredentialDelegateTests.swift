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

}

extension HydrangeadCredentialDelegateTests {
}
