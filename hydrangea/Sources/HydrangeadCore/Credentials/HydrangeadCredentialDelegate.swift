import Foundation
import HydrangeaNode
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The node's credential delegate over the daemon's credential files (D1 §5, §6): what lets a paired
/// device seal a login or key to this host, and what this host tells the mesh it holds.
///
/// - **What it takes.** The kinds the port serves: the OAuth kinds of the linked plugins and the
///   static provider keys. A provision is opened with this daemon's sealing key, and a record is
///   written only when it is newer than what the daemon holds (an OAuth login is also checked by
///   its plugin's codec), so a stale device cannot roll a login back. Project keys and every other
///   kind are refused: the daemon has no store for them.
/// - **What it gives.** Nothing. Both seals answer nil and a sign-in stays `hydrangead login`
///   (§3.17); the manifest and the auth statuses carry no secret.
/// - **The sealing key.** A raw 32-byte X25519 private key at
///   ``HydrangeadCredentialStore/sealingKeyURL``, made on first use as a 0600 file. It is never
///   logged, and removing a credential leaves it, so a device's seal survives a deletion.
///
/// A landed OAuth login replaces every CLI copy of the previous one: the daemon's own home loses
/// its copy (it is written again when a run asks), and each session's home is rewritten in place,
/// so a running session container reads the new login without being recreated.
public actor HydrangeadCredentialDelegate: HydrangeaCredentialDelegate {
    public nonisolated let store: HydrangeadCredentialStore
    public nonisolated let oauth: HydrangeadOAuthCredentials
    /// This daemon's device id, the provenance of what its manifest describes.
    public nonisolated let deviceID: String
    private let log: @Sendable (String) -> Void
    private var sealingKey: Curve25519.KeyAgreement.PrivateKey?

    public init(
        store: HydrangeadCredentialStore, oauth: HydrangeadOAuthCredentials, deviceID: String,
        log: @escaping @Sendable (String) -> Void = { message in
            FileHandle.standardError.write(Data("hydrangead: credentials: \(message)\n".utf8))
        }
    ) {
        self.store = store
        self.oauth = oauth
        self.deviceID = deviceID
        self.log = log
    }

    /// The static key that outranks each OAuth kind's login, for the auth statuses.
    static let keyForLogin: [CredentialKind: CredentialKind] = [
        .claudeOAuth: .anthropicAPIKey, .codexAuth: .openAIAPIKey, .grokAuth: .xaiAPIKey,
    ]

    /// The kinds this daemon stores: the linked logins, then the static keys.
    nonisolated var kinds: [CredentialKind] {
        oauth.providers.map(\.kind) + HydrangeadCredentialReport.keyKinds
    }

    // MARK: Sealing key

    /// The sealing key, read from its file or made and stored on first use; nil when it cannot be
    /// stored (a key the daemon would lose on restart would strand every seal made to it).
    func sealingPrivateKey() -> Curve25519.KeyAgreement.PrivateKey? {
        if let sealingKey { return sealingKey }
        let url = store.sealingKeyURL
        if let data = try? Data(contentsOf: url), data.count == 32,
            let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
        {
            sealingKey = key
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        do {
            try HydrangeadCredentialStore.writeSecret(key.rawRepresentation, to: url)
        } catch {
            log("cannot store the credential sealing key: \(error)")
            return nil
        }
        sealingKey = key
        return key
    }

    /// The public half devices seal to.
    public func sealingPublicKey() -> Data? {
        sealingPrivateKey()?.publicKey.rawRepresentation
    }

    // MARK: What the daemon holds

    /// Whether the stored login of an OAuth kind is one only a new sign-in restores: not a login
    /// the codec reads, or rejected and not rewritten since (the rule the port and `--check` use).
    nonisolated func needsLogin(_ provider: HydrangeadLoginProvider, json: String) -> Bool {
        guard provider.flow.credentialFile.isValidLogin(json) else { return true }
        guard let status = store.status(provider.kind), status.state == .needsLogin else {
            return false
        }
        let written = store.modificationDate(provider.kind)?.timeIntervalSince1970 ?? 0
        return written <= (status.attemptedAt ?? 0)
    }

    /// Whether the daemon holds `kind` in a usable state.
    nonisolated func holds(_ kind: CredentialKind) -> Bool {
        guard let text = store.read(kind) else { return false }
        guard let provider = oauth.provider(for: kind) else { return true }
        return !needsLogin(provider, json: text)
    }

    // MARK: HydrangeaCredentialDelegate

    public func runnerPoolCredential() async -> WireRunnerPoolCredential? { nil }

    public func mergeRunnerPoolCredential(_ credential: WireRunnerPoolCredential) async {}

    /// Descriptors for the usable stored kinds, stamped with their files' times, and the sealing key.
    public func credentialManifest(tombstones: [CredentialTombstone]) async -> CredentialManifest? {
        let records = kinds.compactMap { kind -> CredentialRecordDescriptor? in
            guard holds(kind), let updatedAt = store.modificationDate(kind) else { return nil }
            return CredentialRecordDescriptor(kind: kind, updatedAt: updatedAt, provenanceDeviceID: deviceID)
        }
        return CredentialManifest(
            records: records, sealingPublicKey: sealingPublicKey(), tombstones: tombstones)
    }

    public func sealCredentials(
        for need: WireCredentialNeed, tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? { nil }

    public func sealCredentials(
        for need: WireCredentialNeed, requestedBy deviceID: String, kind: PeerKind,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? { nil }

    public func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope, tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        land(envelope, from: nil)
    }

    /// The same landing: the sender's identity adds nothing for the kinds the daemon takes, and it
    /// takes no project keys from anyone.
    public func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope, from deviceID: String, kind: PeerKind,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        land(envelope, from: deviceID)
    }

    public func credentialRevisionStamps(
        for kinds: [CredentialKind]
    ) async -> [HydrangeaCredentialRevisionStamp] {
        let stored = Set(self.kinds)
        return kinds.compactMap { kind in
            guard stored.contains(kind), let updatedAt = store.modificationDate(kind) else { return nil }
            return HydrangeaCredentialRevisionStamp(kind: kind, updatedAt: updatedAt)
        }
    }

    /// Remove each deleted kind's file, status and homes (a session's home goes with them).
    public func deleteCredentialMaterial(_ batch: HydrangeaCredentialDeletionBatch) async {
        let stored = Set(kinds)
        let deleted = Set(batch.tombstones.map(\.kind)).filter { stored.contains($0) }
        for kind in deleted { store.remove(kind) }
        if !deleted.isEmpty {
            log("deleted mesh-wide: \(deleted.map(\.rawValue).sorted().joined(separator: ", "))")
        }
    }

    /// The kinds the daemon lacks (absent, or a login that needs a new sign-in), less the deleted
    /// ones, and the key to seal them to. Sent with no kinds too: the key is how a device learns
    /// where to seal a key it wants to set.
    public func credentialNeed(tombstones: [CredentialTombstone]) async -> WireCredentialNeed? {
        guard let key = sealingPublicKey() else { return nil }
        let deleted = Set(tombstones.map(\.kind))
        // A provider's API key outranks its login, so one is asked for only while the provider has
        // no usable login: a provisioned key would otherwise switch a subscription to API billing.
        let loginForKey = Dictionary(uniqueKeysWithValues: Self.keyForLogin.map { ($1, $0) })
        let missing = kinds.filter {
            !deleted.contains($0) && !holds($0) && !(loginForKey[$0].map(holds) ?? false)
        }
        return WireCredentialNeed(kinds: missing, sealingPublicKey: key)
    }

    public func landCredentialProvision(
        _ envelope: SealedCredentialEnvelope, from deviceID: String,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        land(envelope, from: deviceID)
    }

    /// One status per linked login: signed in by its static key when one is stored (the key
    /// outranks the login), else by the login while it is usable. This host brokers no sign-in.
    public func providerAuthStatuses() async -> [WireProviderAuthStatus] {
        oauth.providers.map { provider in
            let keyStored = Self.keyForLogin[provider.kind].map { store.read($0) != nil } ?? false
            let method: String? = keyStored ? "apiKey" : (holds(provider.kind) ? "oauth" : nil)
            return WireProviderAuthStatus(
                provider: AgentLoginProvider(rawValue: provider.name), name: provider.name,
                installed: true, authenticated: method != nil, method: method,
                canBrokerLogin: false)
        }
    }

    /// Refused at once: signing in to a provider on this host is `hydrangead login`, by design.
    public func beginAgentLogin(
        _ request: WireAgentLoginBegin, from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent> {
        let result = WireAgentLoginResult(
            requestID: request.requestID,
            error: "this host signs in from its own shell: run `hydrangead login \(request.provider.rawValue)` there")
        return AsyncStream { continuation in
            continuation.yield(.result(result))
            continuation.finish()
        }
    }

    public func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async {}

    public func cancelAgentLogin(requestID: String) async {}

    // MARK: Landing

    /// Why a record was not landed. Never carries the material.
    enum Refusal: Error, Equatable {
        case unknownKind
        case unopenable
        case notText
        case notALogin
        case notNewer
        case unstorable
    }

    private func land(_ envelope: SealedCredentialEnvelope, from sender: String?)
        -> HydrangeaCredentialLandingResult
    {
        var landed: [CredentialKind] = []
        for record in envelope.records {
            switch land(record) {
            case .success:
                landed.append(record.kind)
            case .failure(let refusal):
                if refusal != .notNewer {
                    log("refused \(record.kind.rawValue)\(sender.map { " from \($0)" } ?? ""): \(refusal)")
                }
            }
        }
        if !landed.isEmpty {
            log("landed \(landed.map(\.rawValue).sorted().joined(separator: ", "))\(sender.map { " from \($0)" } ?? "")")
        }
        return HydrangeaCredentialLandingResult(landedKinds: landed)
    }

    func land(_ record: SealedCredentialRecord) -> Result<Void, Refusal> {
        let kind = record.kind
        guard kind != .hydrangeaProjectKeyBundle, kinds.contains(kind) else {
            return .failure(.unknownKind)
        }
        guard let key = sealingPrivateKey(),
            let plaintext = try? record.box.open(with: key, additionalData: record.additionalData)
        else { return .failure(.unopenable) }
        guard let text = String(data: plaintext, encoding: .utf8),
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .failure(.notText) }
        let current = store.read(kind)
        if current == text { return .failure(.notNewer) }
        let written = store.modificationDate(kind)
        // A lineage set after the file was written is a deliberate new sign-in or key elsewhere.
        let newerLineage = record.lineage.map { lineage in written.map { lineage > $0 } ?? true } ?? false

        guard let provider = oauth.provider(for: kind) else {
            if current != nil, !newerLineage, let written, record.updatedAt <= written {
                return .failure(.notNewer)
            }
            do { try store.write(text, kind: kind) } catch { return .failure(.unstorable) }
            return .success(())
        }

        let codec = provider.flow.credentialFile
        guard codec.isValidLogin(text) else { return .failure(.notALogin) }
        if let current, !needsLogin(provider, json: current), !newerLineage {
            // Newer than every copy the daemon holds: a CLI may have refreshed one not yet adopted.
            var newest = current
            for copy in cliCopies(provider).compactMap(HydrangeadCredentialStore.text(at:))
            where codec.shouldReplace(candidate: copy, current: newest) {
                newest = copy
            }
            guard codec.shouldReplace(candidate: text, current: newest) else {
                return .failure(.notNewer)
            }
        }
        do {
            try store.write(text, kind: kind)
            // Signed in, with no refresh claimed: the next pass counts from the file's time.
            try store.setStatus(.init(state: .signedIn), kind: kind)
        } catch {
            return .failure(.unstorable)
        }
        replaceCLICopies(provider, with: text)
        return .success(())
    }

    // MARK: CLI copies

    private nonisolated func homeFileName(_ provider: HydrangeadLoginProvider) -> String {
        (provider.flow.credentialFile.homeRelativePath as NSString).lastPathComponent
    }

    /// The daemon home's login file of the provider's kind.
    private nonisolated func homeFile(_ provider: HydrangeadLoginProvider) -> URL {
        store.homeDirectory(provider.kind).appendingPathComponent(homeFileName(provider))
    }

    /// The login files of every session home of the provider's kind.
    private nonisolated func sessionHomeFiles(_ provider: HydrangeadLoginProvider) -> [URL] {
        let homes = oauth.sessionHomesDirectory(provider.kind)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: homes.path)) ?? []
        return names.sorted().compactMap { name in
            var isDirectory: ObjCBool = false
            let directory = homes.appendingPathComponent(name, isDirectory: true)
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { return nil }
            return directory.appendingPathComponent(homeFileName(provider))
        }
    }

    private nonisolated func cliCopies(_ provider: HydrangeadLoginProvider) -> [URL] {
        [homeFile(provider)] + sessionHomeFiles(provider)
    }

    /// The previous login's CLI copies are stale: the daemon's own goes (only the file: the home
    /// keeps the CLI's other state and the session homes), and each session's is rewritten in place
    /// through its mount.
    private func replaceCLICopies(_ provider: HydrangeadLoginProvider, with text: String) {
        try? FileManager.default.removeItem(at: homeFile(provider))
        for file in sessionHomeFiles(provider) {
            do {
                try HydrangeadCredentialStore.writeSecret(Data(text.utf8), to: file)
            } catch {
                log("\(provider.name): cannot write the session's login: \(error)")
            }
        }
    }
}
