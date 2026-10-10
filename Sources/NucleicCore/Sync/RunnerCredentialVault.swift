import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
/// The runner half of the credential mesh (docs/HYDRANGEA_RUNNER.md §6, §0.2 item 5): the
/// credential-**sealing** keypair a runner generates at provisioning (distinct from its Noise
/// identity, so credentials can be re-sealed across identity rotation), the
/// `credentialNeeded` inventory, and the landing of provisioned records as 0600 files exactly
/// where the local sandbox seeding puts them — so the existing per-turn seeding (and the CLIs
/// themselves) pick them up unchanged.
///
/// Landing map (`Landing` table below — the single source of truth):
///   • file-native rotating logins the CLI reads directly: `claude-oauth` →
///     `~/.claude/.credentials.json`, `codex-auth` → `~/.codex/auth.json`.
///   • the file-native Grok config: `grok-config` → `~/.grok/config.toml`.
///   • env-backed secrets — the GitHub token + the Anthropic/OpenAI/xAI API keys — land to a
///     0600 nucleic-owned file AND export their env var (`GITHUB_TOKEN`, `ANTHROPIC_API_KEY`,
///     `OPENAI_API_KEY`, `XAI_API_KEY`), re-exported at boot so spawned agents inherit them.
///
/// The device side (`CredentialProvider`) is the counterpart — it captures these from a Mac's
/// Keychain/stores and seals them here.
public struct RunnerCredentialVault: Sendable {
    /// Landing root — the daemon's `$HOME` (agents and CLIs resolve their dot-dirs from it).
    public let home: URL
    /// Raw X25519 private key bytes (kept as `Data` — `Curve25519.*.PrivateKey` isn't
    /// `Sendable` on Linux, the DeviceIdentity gotcha from §11.2).
    private let sealingKeyBytes: Data
    /// Mesh-wide deletions this runner knows: `land` refuses any record a recorded tombstone
    /// suppresses (a stale holder re-provisioning a deleted kind), and `remove` is the landing
    /// side of a deletion. Injectable so tests stay off the real defaults domain.
    private let tombstoneReader: @Sendable () -> [CredentialTombstone]

    private static let sealingAccount = "com.nucleic.runner.credential-sealing"

    /// The daemon's effective `$HOME` — the environment first (what spawned CLIs resolve their
    /// dot-dirs from; on Linux `homeDirectoryForCurrentUser` reads passwd and IGNORES an
    /// overridden `HOME`, which would land credentials where the CLIs never look).
    public static func processHome() -> URL {
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Load the persisted sealing key or mint one (first boot). The private key never leaves
    /// this machine's secret store (Keychain on a self-hosted Mac, the 0600-file store on
    /// Linux); only the public half rides `HostMsg.credentialNeeded`.
    public static func loadOrCreate(
        home: URL = RunnerCredentialVault.processHome()
    ) -> RunnerCredentialVault {
        if let data = SealingKeyStore.load(), data.count == 32 {
            return RunnerCredentialVault(home: home, sealingKeyBytes: data)
        }
        let fresh = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        SealingKeyStore.save(fresh)
        return RunnerCredentialVault(home: home, sealingKeyBytes: fresh)
    }

    init(
        home: URL, sealingKeyBytes: Data,
        tombstones: [CredentialTombstone] = []
    ) {
        self.home = home
        self.sealingKeyBytes = sealingKeyBytes
        self.tombstoneReader = { tombstones }
    }

    init(
        home: URL, sealingKeyBytes: Data,
        tombstones: CredentialTombstoneStore
    ) {
        self.home = home
        self.sealingKeyBytes = sealingKeyBytes
        self.tombstoneReader = { tombstones.all() }
    }

    /// The public key devices seal credentials to (rides in `credentialNeeded`).
    public var sealingPublicKey: Data {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        else { return Data() }
        return key.publicKey.rawRepresentation
    }

    // MARK: - Landing map

    /// Where one credential kind lands on the runner and how it reaches spawned agents. The
    /// table is the single source of truth for the inventory, landing, and mirror-back — add a
    /// row (and a `CredentialProvider` source) to support a new kind; nothing else changes.
    struct Landing {
        let kind: CredentialKind
        /// Path under the daemon's HOME (dot-dir where the CLI reads it, or a nucleic-owned file
        /// for env-only secrets).
        let relativePath: String
        /// The env var to export so spawned agents inherit it (API keys / the GitHub token);
        /// nil for file-native credentials the CLI reads directly.
        let envVar: String?
        /// Whether the runner's session CLI *refreshes* this in place, so a rotation is mirrored
        /// back to devices. True for the two rotating OAuth logins; false for static keys.
        let mirrorable: Bool
    }

    /// The kinds the runner knows how to land. Claude/Codex/Grok are file-native rotating
    /// logins; the GitHub token + the three API keys land to a nucleic-owned file AND an env var
    /// (the value spawned agents read); `grokConfig` is Grok's non-secret model config, which
    /// rides alongside its credential but can't authenticate anything on its own.
    static let landings: [Landing] = [
        Landing(kind: .claudeOAuth, relativePath: ".claude/.credentials.json", envVar: nil, mirrorable: true),
        Landing(kind: .codexAuth, relativePath: ".codex/auth.json", envVar: nil, mirrorable: true),
        Landing(kind: .grokAuth, relativePath: ".grok/auth.json", envVar: nil, mirrorable: true),
        Landing(kind: .grokConfig, relativePath: ".grok/config.toml", envVar: nil, mirrorable: false),
        Landing(kind: .githubToken, relativePath: ".nucleic/github-token", envVar: "GITHUB_TOKEN", mirrorable: false),
        Landing(kind: .anthropicAPIKey, relativePath: ".nucleic/anthropic-api-key", envVar: "ANTHROPIC_API_KEY", mirrorable: false),
        Landing(kind: .openAIAPIKey, relativePath: ".nucleic/openai-api-key", envVar: "OPENAI_API_KEY", mirrorable: false),
        Landing(kind: .xaiAPIKey, relativePath: ".nucleic/xai-api-key", envVar: "XAI_API_KEY", mirrorable: false),
    ]

    /// Every kind the runner can ingest — the file-native `landings` plus the two store-backed
    /// bundles (the Git identity, which lands into `UserDefaults`/`GitHubCredentialStore`, and the
    /// Hydrangea project keys, which land into the owner-only aggregate below); neither has a
    /// `Landing` row. Kept in lockstep with `CredentialProvider.allKinds`.
    public static let supportedKinds: [CredentialKind] =
        landings.map(\.kind) + [.gitCredentialBundle, .hydrangeaProjectKeyBundle]

    private func landing(for kind: CredentialKind) -> Landing? {
        Self.landings.first { $0.kind == kind }
    }
    private func path(for kind: CredentialKind) -> URL? {
        landing(for: kind).map { home.appendingPathComponent($0.relativePath) }
    }

    /// The runner's durable project-key custody (`~/.nucleic/hydrangea-project-keys.json`, 0600
    /// under a 0700 `.nucleic`). A fresh handle per call: the store keeps no in-memory state and
    /// serializes every access on a shared process lock, so this stays a value type.
    private var projectKeyStore: HydrangeaRunnerProjectKeyStore {
        HydrangeaRunnerProjectKeyStore(home: home)
    }

    /// The kinds this runner is missing — what `credentialNeeded` asks connected devices for.
    /// A device only seals the subset it actually holds, so asking for the whole missing set is
    /// safe (over-asking costs nothing).
    public func missingKinds() -> [CredentialKind] {
        let fm = FileManager.default
        var missing: [CredentialKind] = Self.landings.compactMap { landing in
            if let env = landing.envVar, ProcessInfo.processInfo.environment[env] != nil { return nil }
            let path = home.appendingPathComponent(landing.relativePath).path
            return fm.fileExists(atPath: path) ? nil : landing.kind
        }
        // The Git identity is store-backed, not a file: it's "missing" until an applied bundle makes
        // `GitHubCredentialConfig.current()` active, so a fresh runner asks a holding device for it.
        if !GitHubCredentialConfig.current().isActive {
            missing.append(.gitCredentialBundle)
        }
        // Project keys are "missing" whenever no unsuppressed generation is readable — which
        // covers an absent file, a corrupt or future-version one (the store's read is fail-closed
        // and returns nothing rather than repairing), and a file whose every entry has been
        // revoked. Asking again is free: a Mac only ever answers with its own current bundle, and
        // a duplicate merge is a no-op.
        if projectKeyGenerations().isEmpty {
            missing.append(.hydrangeaProjectKeyBundle)
        }
        return missing
    }

    // MARK: - Landing

    public struct UnsupportedKind: Error, CustomStringConvertible {
        public let description: String
    }

    /// The record's kind was deleted mesh-wide and this revision doesn't post-date the
    /// deletion — refused so a stale holder can't resurrect it.
    public struct SuppressedByTombstone: Error, CustomStringConvertible {
        public let description: String
    }

    /// Open one sealed record (the kind string is the AAD — a box can't be replayed as a
    /// different kind) and land the plaintext at its path, 0600 under a 0700 parent, exporting
    /// its env var when it has one. Returns the landed path for logging.
    @discardableResult
    public func land(
        _ record: SealedCredentialRecord,
        tombstones: [CredentialTombstone]? = nil
    ) throws -> String {
        guard !(tombstones ?? tombstoneReader()).suppresses(
            kind: record.kind, updatedAt: record.updatedAt) else {
            throw SuppressedByTombstone(
                description: "credential kind \(record.kind.rawValue) was deleted mesh-wide; "
                    + "revision \(record.updatedAt) does not post-date the deletion")
        }
        // Project keys never land through the generic path: the merge is only safe against an
        // *authenticated* producer device ID, which this call has no way to supply. Refused
        // rather than silently falling through to "no landing path", so a caller that forgets
        // `landProjectKeyBundle(_:from:)` fails loudly instead of quietly dropping keys.
        guard record.kind != .hydrangeaProjectKeyBundle else {
            throw UnsupportedKind(
                description: "credential kind \(record.kind.rawValue) must be landed through "
                    + "landProjectKeyBundle(_:from:) with an authenticated producer device id")
        }
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        let plaintext = try record.box.open(with: key, additionalData: record.additionalData)

        // The Git identity bundle lands into the runner's credential store + defaults (not a file),
        // so `GitHubCredentialConfig.current()` resolves it and every git op behaves like the Mac's.
        if record.kind == .gitCredentialBundle {
            let bundle = try GitCredentialBundle.decode(plaintext)
            // Newest-revision-wins rather than an unconditional apply: two Macs with different
            // Managed Git configurations both provision this runner on every connect, and whoever
            // spoke last used to win. The bundle carries the producing device's own clock, so the
            // runner now settles on the same revision the user's Macs converge on.
            guard bundle.applyIfNewer() else {
                return "git credential bundle (no newer revision to adopt)"
            }
            return "git credential bundle (mode \(bundle.authMode))"
        }

        guard let landing = landing(for: record.kind) else {
            throw UnsupportedKind(description: "no landing path for credential kind \(record.kind.rawValue)")
        }
        let destination = home.appendingPathComponent(landing.relativePath)

        try SecretFile.createDirectory(at: destination.deletingLastPathComponent())
        try SecretFile.write(plaintext, to: destination)

        if let env = landing.envVar, let value = Self.envValue(from: plaintext) {
            setenv(env, value, 1)
        }
        return destination.path
    }

    /// The landing side of a mesh-wide deletion: remove the landed file for `kind` and unset
    /// its env var so spawned agents stop inheriting the deleted secret. Returns whether a
    /// file was actually removed (for logging). The store-owned Git identity has no `Landing`
    /// row and isn't deletable here.
    @discardableResult
    public func remove(_ kind: CredentialKind) throws -> Bool {
        // A project-key removal is a two-store security transition: the recipient aggregate and
        // every recovered custody copy must both be verified absent. This generic file-landing
        // primitive cannot provide that proof, so refuse the kind outright instead of reducing a
        // failed verified purge to `false`. Lifecycle and whole-kind revocation callers must use
        // `purgeProjectKeys()` as one half of `AppStore.purgeAllProjectKeyMaterial()`.
        guard kind != .hydrangeaProjectKeyBundle else {
            throw UnsupportedKind(
                description: "credential kind \(kind.rawValue) must be removed through "
                    + "purgeProjectKeys() and the recovered-custody purge")
        }
        guard let landing = landing(for: kind) else { return false }
        if let env = landing.envVar { unsetenv(env) }
        // A deleted github token also tears down the token-mode Managed Git config it was
        // adopted into (`adoptGitHubTokenFallback`) — matched on the stored value, so a token
        // the user configured independently of the landed file is left alone.
        if kind == .githubToken, GitHubCredentialSettings.authMode == .token,
           let data = currentPlaintext(for: .githubToken),
           let token = Self.envValue(from: data), GitHubCredentialStore.loadToken() == token {
            GitHubCredentialStore.deleteToken()
            UserDefaults.standard.removeObject(forKey: GitHubCredentialSettings.authModeKey)
        }
        let destination = home.appendingPathComponent(landing.relativePath)
        guard FileManager.default.fileExists(atPath: destination.path) else { return false }
        try FileManager.default.removeItem(at: destination)
        return true
    }

    /// The env-var string for an env-backed credential: the trimmed contents (a token / key is a
    /// single line). Nil when blank.
    private static func envValue(from plaintext: Data) -> String? {
        guard let s = String(data: plaintext, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// Boot-time re-export: env-backed credentials landed on a previous boot live in files; put
    /// each back into the daemon's environment so spawned agents inherit it (the value's still on
    /// disk from the last boot, but the env var is fresh each process).
    ///
    /// Iterating `landings` is also what keeps project keys out of the process environment: the
    /// aggregate has no `Landing` row and no env var, and slice-4 §6.5 forbids ever placing it in
    /// the environment, a sandbox seed map, or a mirror-back.
    public func exportPersistedTokens() {
        for landing in Self.landings {
            guard let env = landing.envVar,
                  ProcessInfo.processInfo.environment[env] == nil,
                  let data = try? Data(contentsOf: home.appendingPathComponent(landing.relativePath)),
                  let value = Self.envValue(from: data)
            else { continue }
            setenv(env, value, 1)
        }
    }

    /// Adopt a landed `github-token` as the runner's Managed Git credential (token mode) when no
    /// git credential is configured — so a remote `createProject` clone, and every later
    /// push/PR, can authenticate even before (or without) the device's `gitCredentialBundle`.
    /// Writes the same stores `GitCredentialBundle.apply()` does, so
    /// `GitHubCredentialConfig.current()` resolves it and every provisioning path picks it up
    /// unchanged; a bundle that lands later overwrites it wholesale (its apply is total), so the
    /// fallback never shadows the user's real choice. No-op when a credential is already active
    /// or no token has landed. Returns whether it adopted (for logging).
    @discardableResult
    public func adoptGitHubTokenFallback() -> Bool {
        guard !GitHubCredentialConfig.current().isActive,
              let data = currentPlaintext(for: .githubToken),
              let token = Self.envValue(from: data)
        else { return false }
        UserDefaults.standard.set(
            GitHubAuthMode.token.rawValue, forKey: GitHubCredentialSettings.authModeKey)
        GitHubCredentialStore.saveToken(token)
        return true
    }

    // MARK: - Mirror-back (runner → device, the syncClaudeLoginBack analogue)

    /// The kinds whose in-place refresh the runner mirrors back to devices — the rotating OAuth
    /// logins (Claude ~daily, Codex and Grok on their own cadence). Static keys and file configs don't
    /// rotate, so a change there flows the other way (device→runner). Derived from the table, which
    /// is why neither store-backed bundle appears: a runner is a sink for both, and mirroring
    /// project keys back would hand a Mac a *recipient aggregate* it must never treat as authority.
    public static let mirrorableKinds: [CredentialKind] =
        landings.filter(\.mirrorable).map(\.kind)

    /// The current on-disk plaintext for a kind the runner holds — what a session's CLI may have
    /// *refreshed* in place during a turn. Nil when absent.
    public func currentPlaintext(for kind: CredentialKind) -> Data? {
        // The project-key aggregate is not a landed file: it's the canonical persisted recipient
        // state, which the store alone knows how to read (and refuses to read when corrupt).
        if kind == .hydrangeaProjectKeyBundle { return projectKeyStore.currentPlaintext() }
        guard let path = path(for: kind) else { return nil }
        return try? Data(contentsOf: path)
    }

    /// A content digest of the credential the runner holds for `kind` — the change signal that
    /// gates a mirror-back push (only rotated credentials propagate, so a device's Keychain isn't
    /// re-written every sweep). Nil when the runner holds none. For the project-key aggregate this
    /// hashes the same canonical bytes `HydrangeaRunnerProjectKeyStore.digest()` does, so the two
    /// agree — but it gates nothing, because the kind is not mirrorable.
    public func digest(for kind: CredentialKind) -> String? {
        guard let data = currentPlaintext(for: kind) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Seal the runner's current credentials for `kinds` to a device's sealing key — the
    /// `credentialUpdate` envelope mirrored back after a refresh. Kind string is the AAD.
    /// Nil when nothing is held for any requested kind.
    public func mirrorBackEnvelope(
        for kinds: [CredentialKind], toSealingKey deviceKey: Data
    ) -> SealedCredentialEnvelope? {
        var records: [SealedCredentialRecord] = []
        for kind in kinds {
            // A runner is a sink for project keys. Even asked directly, never seal the recipient
            // aggregate back to a device: it is not a producer bundle, and a Mac that landed one
            // would be adopting its own keys back through an unauthenticated path (§6.3).
            guard kind != .hydrangeaProjectKeyBundle else { continue }
            guard let plaintext = currentPlaintext(for: kind) else { continue }
            let updatedAt = Date()
            let stub = SealedCredentialRecord(
                kind: kind, updatedAt: updatedAt,
                box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
            guard let box = try? SealedCredentialBox.seal(
                plaintext, to: deviceKey, additionalData: stub.additionalData) else { continue }
            records.append(SealedCredentialRecord(kind: kind, updatedAt: updatedAt, box: box))
        }
        return records.isEmpty ? nil : SealedCredentialEnvelope(records: records)
    }

    // MARK: - Hydrangea project keys (device → runner only)

    /// Land a project-key bundle a Mac sealed to this runner (slice-4 §4.1). Opens the box with
    /// the runner's own sealing key and the kind as AAD, then hands the plaintext to the durable
    /// entry-wise merge, which itself re-checks that `outerUpdatedAt == bundle.revisedAt` and that
    /// the bundle names `authenticatedProducerDeviceID` — so a record replayed under a different
    /// kind, sealed to another recipient, or claiming a producer the transport did not
    /// authenticate cannot merge.
    ///
    /// `authenticatedProducerDeviceID` must come from the authenticated connection, never from the
    /// payload. Throws on every failure (decode, permission, revision fork, same-generation
    /// conflict); the caller treats a throw as "nothing changed".
    ///
    /// `tombstones` is the same mesh-wide deletion set `land(_:tombstones:)` consults, and it is
    /// applied here for the same reason and with the same algebra (slice-4 §17). Without it a
    /// whole-kind project-key tombstone bound only the *generic* landing path: a producer that had
    /// been authenticated before the deletion could push a bundle covered by the stone — including
    /// one naming a generation this runner had never censused — straight into the aggregate, past a
    /// purge that had already emptied it. The check precedes the box open, so a suppressed bundle is
    /// refused without its plaintext ever existing, and nothing is suppressed, merged, or stamped.
    public func landProjectKeyBundle(
        _ record: SealedCredentialRecord,
        from authenticatedProducerDeviceID: String,
        tombstones: [CredentialTombstone]? = nil,
        beforeMerge: ([HydrangeaDecryptableProjectKey]) throws -> Void = { _ in }
    ) throws -> HydrangeaProjectKeyMergeOutcome {
        guard record.kind == .hydrangeaProjectKeyBundle else {
            throw UnsupportedKind(
                description: "credential kind \(record.kind.rawValue) is not a project-key bundle")
        }
        guard !(tombstones ?? tombstoneReader()).suppresses(
            kind: record.kind, updatedAt: record.updatedAt) else {
            throw SuppressedByTombstone(
                description: "credential kind \(record.kind.rawValue) was deleted mesh-wide; "
                    + "revision \(record.updatedAt) does not post-date the deletion")
        }
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        let plaintext = try record.box.open(with: key, additionalData: record.additionalData)
        let bundle = try HydrangeaProjectKeyBundle.decode(plaintext)
        guard record.updatedAt == bundle.revisedAt else {
            throw HydrangeaProjectKeyStoreError.outerUpdatedAtMismatch
        }
        guard !authenticatedProducerDeviceID.isEmpty,
              bundle.producerDeviceID == authenticatedProducerDeviceID
        else {
            throw HydrangeaProjectKeyStoreError.authenticatedProducerMismatch
        }

        // Validate the complete candidate before custody changes. `preflightMerge` uses the same
        // merge algebra as commit, so a malformed bundle, generation conflict or revision fork
        // suppresses nothing. The digest-bearing plan is the commit token: if another producer
        // advances the aggregate between suppression and commit, re-preflight rather than applying
        // the old plan to new state. Three attempts bound an adversarial writer without falling back
        // to the token-less compatibility merge.
        for attempt in 1...3 {
            let plan = try projectKeyStore.preflightMerge(
                bundle, authenticatedProducerDeviceID: authenticatedProducerDeviceID)
            // Invoke this even for an empty/replay plan. The caller uses the latest callback as the
            // committed-plan projection and can therefore retain any slot suppressed by an earlier
            // attempt as explicit unresolved over-suppression.
            try beforeMerge(plan.tombstoned)
            do {
                return try projectKeyStore.merge(
                    bundle,
                    outerUpdatedAt: record.updatedAt,
                    authenticatedProducerDeviceID: authenticatedProducerDeviceID,
                    preflight: plan)
            } catch HydrangeaProjectKeyStoreError.aggregateChangedSincePreflight {
                guard attempt < 3 else { throw HydrangeaProjectKeyStoreError.aggregateChangedSincePreflight }
            }
        }
        throw HydrangeaProjectKeyStoreError.aggregateChangedSincePreflight
    }

    /// The only production read boundary for aggregate key bytes. This closure is internal so it
    /// can be bound straight into `HydrangeaKeyCustody` recovery but cannot become an alternate
    /// public custody API. The aggregate supplies a recovery candidate; custody remains the
    /// authority that checks process/durable suppression before it invokes this closure.
    ///
    /// Generation `0` means "the legacy, pre-generation call" and is normalized to `1` at this
    /// binding boundary; stored entries are always explicitly numbered. Recovery never mints,
    /// repairs, substitutes an active generation, or resurrects an aggregate-revoked slot.
    var custodyRecoveryGeneration:
        @Sendable (UUID, UInt64) -> HydrangeaCrypto.ProjectKey?
    {
        { [self] projectUUID, generation in
            let resolved = generation == 0 ? 1 : generation
            guard let bytes = projectKeyStore.keyBytes(
                projectUUID: projectUUID, generation: resolved)
            else { return nil }
            return try? HydrangeaCrypto.ProjectKey(bytes: bytes)
        }
    }

    /// Every exact pair this runner holds an unsuppressed key for — the *candidates* for
    /// presence. Evidence of a successful custody read is still required before any of these is
    /// advertised; this list only says what is worth probing.
    public func projectKeyGenerations() -> [HydrangeaDecryptableProjectKey] {
        projectKeyStore.availableKeyGenerations()
    }

    /// The non-secret manifest descriptor for what this runner holds: kind, this runner's own
    /// device id as provenance, and the persisted aggregate stamp. No project id, generation,
    /// digest, or byte ever appears. Nil when nothing is held (or the file is unreadable), so an
    /// unchanged file always produces an unchanged descriptor and reconnects cannot ping-pong.
    public func projectKeyDescriptor(deviceID: String) -> CredentialRecordDescriptor? {
        guard let stamp = projectKeyStore.aggregateRevisedAt() else { return nil }
        return CredentialRecordDescriptor(
            kind: .hydrangeaProjectKeyBundle, updatedAt: stamp, provenanceDeviceID: deviceID)
    }

    /// Per-producer acknowledgement carried by this runner's credential manifest. Each value is
    /// read from the same durable producer clock that rejects stale/forked bundle replays.
    public func landedProjectKeyRevisions() -> [String: UInt64] {
        projectKeyStore.landedProducerRevisions()
    }

    /// Generations covered by the aggregate's durable per-project tombstones. The merge removes
    /// their key bytes but retains generation digests, which are enough to reconstruct the exact
    /// identity-only suppression set after a crash.
    public func tombstonedProjectKeyGenerations() throws
        -> [HydrangeaDecryptableProjectKey]
    {
        struct Snapshot: Decodable {
            struct Project: Decodable {
                struct Seen: Decodable { let generation: UInt64 }
                let projectUUID: UUID
                let revokedThroughGeneration: UInt64?
                let seenGenerationDigests: [Seen]
            }
            let projects: [Project]
        }
        let aggregate = home.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        guard FileManager.default.fileExists(atPath: aggregate.path) else { return [] }
        guard let plaintext = projectKeyStore.currentPlaintext() else {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        let snapshot = try ProtocolJSON.decode(Snapshot.self, from: plaintext)
        return snapshot.projects.flatMap { project in
            let threshold = project.revokedThroughGeneration ?? 0
            return project.seenGenerationDigests.compactMap { seen in
                seen.generation <= threshold
                    ? HydrangeaDecryptableProjectKey(
                        projectUUID: project.projectUUID, generation: seen.generation)
                    : nil
            }
        }.sorted { lhs, rhs in
            let left = lhs.projectUUID.uuidString.uppercased()
            let right = rhs.projectUUID.uuidString.uppercased()
            return left == right ? lhs.generation < rhs.generation : left < right
        }
    }

    /// Delete the whole project-key aggregate — leaving the mesh, resetting the Hydrangea config,
    /// or a fail-safe response to a legacy whole-kind tombstone. Returns whether a file was
    /// actually removed. Custody cache/file purging is the caller's, immediately after.
    ///
    /// Throws rather than reporting `false` when the aggregate is still on disk afterwards. The
    /// difference matters: `false` is "there was nothing to delete", while a failed delete leaves
    /// keys readable under an identity that is being abandoned, and the caller must be able to tell
    /// those apart before it republishes presence (slice-4 §4.3).
    @discardableResult
    public func purgeProjectKeys() throws -> Bool {
        try projectKeyStore.removeAll()
    }
}

private extension Array where Element == CredentialTombstone {
    func suppresses(kind: CredentialKind, updatedAt: Date) -> Bool {
        first { $0.kind == kind }?.suppresses(recordUpdatedAt: updatedAt) ?? false
    }
}

/// Sealing-key persistence: Keychain on Darwin (a self-hosted Mac runner), the 0600-file
/// secret store on Linux (the runner container).
private enum SealingKeyStore {
    private static let account = "com.nucleic.runner.credential-sealing"

    static func load() -> Data? {
        SecretStores.default.get(service: nil, account: account)
    }

    static func save(_ data: Data) {
        SecretStores.default.set(service: nil, account: account, data: data)
    }
}
