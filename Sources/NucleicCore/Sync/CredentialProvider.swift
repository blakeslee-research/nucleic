import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
/// The device half of the credential mesh (docs/HYDRANGEA_RUNNER.md §6, §0.2 item 5): the seam
/// a Mac (or any holding device) uses to answer a runner's `HostMsg.credentialNeeded` from the
/// credentials it already holds — the Keychain OAuth blob, the managed GitHub token — sealing
/// each directly to the runner's key so the relay and control plane only ever carry ciphertext.
///
/// Reads only; it never writes. The write direction (a runner's refreshed token flowing *back*)
/// is `credentialUpdate`, landed here through `ClaudeLoginKeychain.shouldWriteBack`'s
/// newest-wins rule. (A sandbox no longer writes a Claude login back: its container never holds one.)
///
/// `plaintext(for:)` is the one platform-specific point: on macOS the sources are the login
/// Keychain (`ClaudeLoginKeychain`) and `GitHubCredentialStore`; the `#else` leg lets a Linux
/// device (a spare-Mac-less self-host acting as a holder) read the same files. A kind this
/// device doesn't hold returns nil and is simply omitted from the manifest / provision.
public struct CredentialProvider: Sendable {
    /// The device id stamped as each descriptor's provenance (this device produced the capture).
    public let deviceID: String
    /// This device's credential-sealing X25519 private key bytes — the recipient key a runner
    /// seals a rotated credential (`credentialUpdate`) back to. Persisted in the secret store
    /// (Keychain / 0600 file), minted on first use. Kept as `Data` (`Curve25519.*.PrivateKey`
    /// isn't `Sendable` on Linux — the §11.2 gotcha).
    private let sealingKeyBytes: Data
    /// Mesh-wide deletions this device knows: every offer (manifest/provision) and every
    /// landing runs through it, so a deleted kind stays dead until a strictly newer login.
    private let tombstoneReader: @Sendable () -> [CredentialTombstone]
    private let tombstoneRecorder: @Sendable ([CredentialTombstone]) -> [CredentialTombstone]
    /// This Mac's canonical Hydrangea project-key bundle, read once from the durability-owned
    /// producer inventory *before* the provider is constructed (slice-4 §3.2). Immutable and
    /// injected rather than fetched here on purpose: the inventory lives behind the node's
    /// durability actor, and the provider is built inside a detached Keychain task that must not
    /// reach across actors. Nil on every phone, runner, test and legacy call site — which is
    /// exactly the set that must never advertise or seal a project key.
    private let projectKeyBundle: HydrangeaProjectKeyBundle?
    /// The sign-in clock for provider logins that converge between Macs (`CredentialLineageStore`).
    private let lineage: CredentialLineageStore

    public init(
        deviceID: String,
        tombstones: [CredentialTombstone] = [],
        projectKeyBundle: HydrangeaProjectKeyBundle? = nil,
        lineage: CredentialLineageStore = CredentialLineageStore()
    ) {
        self.deviceID = deviceID
        self.sealingKeyBytes = DeviceSealingKeyStore.loadOrCreate()
        self.tombstoneReader = { tombstones }
        self.tombstoneRecorder = { $0 }
        self.projectKeyBundle = projectKeyBundle
        self.lineage = lineage
    }

    public init(
        deviceID: String,
        tombstones: CredentialTombstoneStore,
        projectKeyBundle: HydrangeaProjectKeyBundle? = nil,
        lineage: CredentialLineageStore = CredentialLineageStore()
    ) {
        self.deviceID = deviceID
        self.sealingKeyBytes = DeviceSealingKeyStore.loadOrCreate()
        self.tombstoneReader = { tombstones.all() }
        self.tombstoneRecorder = { tombstones.record($0) }
        self.projectKeyBundle = projectKeyBundle
        self.lineage = lineage
    }

    /// The public half devices advertise in their manifest so a runner can seal updates back.
    public var sealingPublicKey: Data {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        else { return Data() }
        return key.publicKey.rawRepresentation
    }

    /// Open a project key another Mac sealed to this device for one materialization request
    /// (HYDRANGEA_MATERIALIZATION §5.1). `additionalData` binds it to that request, so nil means
    /// a wrong audience, a replay onto a different request, or tampering — never a key.
    public func openDeliveredProjectKey(
        _ box: SealedCredentialBox, additionalData: Data
    ) -> Data? {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        else { return nil }
        return try? box.open(with: key, additionalData: additionalData)
    }

    /// The credential kinds this device can currently serve, with their freshness — the
    /// `CredentialManifest` a device gossips so a runner (and peers) know what it can provide.
    /// Carries this device's sealing key so a runner can mirror a rotated credential back.
    /// `updatedAt` is best-effort: the OAuth blob's own `expiresAt` when present (so a fresher
    /// login sorts newer across devices), else now.
    public func manifest(leases: [CredentialRefreshLease] = []) -> CredentialManifest {
        let tombstones = tombstoneReader()
        var records: [CredentialRecordDescriptor] = []
        // `.hydrangeaProjectKeyBundle` rides this loop like any other kind: `plaintext` is nil
        // unless an injected producer bundle validates, so only a Mac that actually holds one
        // advertises it, and the descriptor carries `bundle.revisedAt` — a stamp, never a key.
        for kind in Self.allKinds where plaintext(for: kind) != nil {
            let updatedAt = freshness(of: kind)
            // A deleted kind must not be advertised, even if a local copy lingers (this device
            // was offline when the deletion landed) — a stale holder's manifest is exactly the
            // resurrection path tombstones exist to close.
            guard !tombstones.suppresses(kind: kind, updatedAt: updatedAt) else { continue }
            records.append(CredentialRecordDescriptor(
                kind: kind, updatedAt: updatedAt, provenanceDeviceID: deviceID))
        }
        let key = sealingPublicKey
        return CredentialManifest(
            records: records, leases: leases,
            sealingPublicKey: key.isEmpty ? nil : key,
            tombstones: tombstones)
    }

    /// Land a credential a runner mirrored back (`HostMsg.credentialUpdate`) — the cloud
    /// counterpart of a runner's own refresh. Opens each box with this device's sealing key (AAD =
    /// the kind) and reconciles it into the local source of truth, newest-wins, never
    /// downgrading or fabricating. A box that fails to open (stale key, tampered) is skipped;
    /// returns the kinds actually written.
    ///
    /// `unstampedKeysAreDeliberate` says whether an API key arriving without a lineage is the user
    /// setting it (a phone, the default) or a peer Mac offering one it holds (see
    /// `landingDecision`).
    @discardableResult
    public func landUpdate(
        _ envelope: SealedCredentialEnvelope, unstampedKeysAreDeliberate: Bool = true
    ) -> [CredentialKind] {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: sealingKeyBytes)
        else { return [] }
        let tombstones = tombstoneReader()
        var landed: [CredentialKind] = []
        for record in envelope.records {
            // Project keys flow one way only (slice-4 §3.2, §6.3): a Mac is the sole producer and
            // a runner is a sink, so a mirror-back for this kind can never add, replace, delete,
            // or revoke a project key here. Skipped before the box is opened, so a runner cannot
            // even make this device decrypt key bytes it did not ask for.
            guard record.kind != .hydrangeaProjectKeyBundle else { continue }
            guard let plaintext = try? record.box.open(
                with: key, additionalData: record.additionalData) else { continue }
            // A revision at or before a recorded deletion stays dead — only a strictly newer
            // login resurrects the kind (mesh-wide key deletion). Judged on the credential's
            // OWN clock where it has one (Claude `expiresAt`, Codex `last_refresh`) — the
            // clock tombstone bumps absorb — because a mirror-back's wire stamp is just
            // "now", which a Claude tombstone (bumped past the deleted token's future
            // expiry) would wrongly suppress for the rest of that token's lifetime.
            guard !tombstones.suppresses(
                kind: record.kind, updatedAt: Self.intrinsicStamp(of: record.kind, plaintext)
                    ?? record.updatedAt)
            else { continue }
            let synced = CredentialLineageStore.macSyncedKinds.contains(record.kind)
            let held = synced ? self.plaintext(for: record.kind) : nil
            let decision = Self.landingDecision(
                for: record.kind, incoming: record.lineage,
                local: synced ? lineage.revision(of: record.kind) : nil,
                holdsMaterial: held != nil, holdsIdenticalMaterial: held == plaintext,
                unstampedIsDeliberate: unstampedKeysAreDeliberate)
            let supersedes: Bool
            let establishes: Bool
            switch decision {
            case .refuse, .unchanged:
                continue
            case .adoptLineage(let incoming):
                lineage.record(incoming, for: record.kind)
                continue
            case .land(let newerLineage, let deliberate):
                supersedes = newerLineage
                establishes = deliberate
            }
            let landedBefore = landed.count
            switch record.kind {
            case .claudeOAuth:
                // Newest-wins into the Keychain/credentials hub — same reconciliation the
                // sandbox write-back uses, so a runner's refreshed token converges every copy.
                if let json = String(data: plaintext, encoding: .utf8),
                   supersedes || ClaudeLoginKeychain.shouldWriteBack(
                       candidate: json, current: ClaudeLoginKeychain.read()) {
                    _ = ClaudeLoginKeychain.write(json)
                    landed.append(.claudeOAuth)
                }
            case .codexAuth:
                // The Codex login rotates too (last_refresh) — reconcile newest-wins into the
                // host's ~/.codex/auth.json, the same hub the sandbox write-back uses.
                let hostAuth = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".codex/auth.json").path
                if let json = String(data: plaintext, encoding: .utf8),
                   supersedes || CodexAuthFile.shouldReplace(
                       candidate: json, current: try? String(contentsOfFile: hostAuth, encoding: .utf8)) {
                    try? FileManager.default.createDirectory(
                        atPath: (hostAuth as NSString).deletingLastPathComponent,
                        withIntermediateDirectories: true)
                    if (try? json.write(toFile: hostAuth, atomically: true, encoding: .utf8)) != nil {
                        try? SecretFile.restrictToOwner(path: hostAuth, isDirectory: false)
                        landed.append(.codexAuth)
                    }
                }
            case .grokAuth:
                // Grok rotates its access token in place and pushes `expires_at` forward, so it
                // mirrors back like the other two. `GrokAuthFile.write` merges rather than
                // replaces (a user's separate enterprise-OIDC scope survives) and takes the
                // CLI's own `auth.json.lock` — a runner's refresh must not clobber a `grok`
                // process refreshing here at the same moment.
                if let json = String(data: plaintext, encoding: .utf8),
                   GrokAuthFile.write(json, to: GrokAuthFile.hostAuthFileURL) {
                    landed.append(.grokAuth)
                }
            case .anthropicAPIKey:
                // An API key sealed to this device: a phone setting the Console-key fallback on a
                // Mac (REMOTE_AGENT_LOGIN §8), or a peer Mac's key. `landingDecision` has already
                // ordered it by lineage, so landing here overwrites like typing it into Settings.
                if let key = nonBlankString(plaintext), ControlAPIKeyStore.save(key) {
                    landed.append(.anthropicAPIKey)
                }
            case .openAIAPIKey:
                if let key = nonBlankString(plaintext), CodexControlAPIKeyStore.save(key) {
                    landed.append(.openAIAPIKey)
                }
            case .xaiAPIKey:
                if let key = nonBlankString(plaintext), XAIControlAPIKeyStore.save(key) {
                    landed.append(.xaiAPIKey)
                }
            case .gitCredentialBundle:
                // The user's Managed Git identity converging across their own Macs (Settings ▸
                // Git, carrying the Nucleic-managed key when there is one). Strictly-newest-wins
                // on the bundle's own revision, and landing records the SENDER's stamp — so the
                // two devices end up on the same revision instead of each insisting it's newer.
                if let bundle = try? GitCredentialBundle.decode(plaintext), bundle.applyIfNewer() {
                    landed.append(.gitCredentialBundle)
                }
            default:
                // Everything else (github-token, grok config) doesn't land here: rotating
                // runner credentials mirror back through the OAuth cases above, and the device
                // is the source of truth for the rest.
                break
            }
            guard landed.count > landedBefore else { continue }
            if establishes {
                // A deliberate set from a device that doesn't stamp lineage (a phone): establish
                // it here so it reaches the other Macs as the newest key.
                lineage.markEstablished(record.kind)
            } else if supersedes, let incoming = record.lineage {
                // Adopt the sender's lineage, so the two Macs agree on which sign-in this is.
                lineage.record(incoming, for: record.kind)
            }
        }
        return landed
    }

    /// What `landUpdate` does with one opened record, before touching any store.
    enum LandingDecision: Equatable {
        /// An older sign-in than the one held here, or an unstamped key offered by a peer when this
        /// device already holds one: never land it.
        case refuse
        /// Exactly the bytes already held, from the same (or no) lineage: nothing to write, and
        /// reporting a landing would bounce the next push straight back between two Macs.
        case unchanged
        /// Exactly the bytes already held, under a newer lineage: record the lineage only, so both
        /// Macs agree on which sign-in this is.
        case adoptLineage(Date)
        /// Land it. `supersedes` lets a newer sign-in replace the local copy even when an older
        /// account's token was refreshed more recently; otherwise the kind's own rule decides.
        /// `establishes` mints a fresh lineage here once it lands (a deliberate set from a device
        /// that doesn't stamp one), so the other Macs receive it as the newest.
        case land(supersedes: Bool, establishes: Bool)
    }

    /// Lineage first (`CredentialLineageStore`): an older sign-in never lands, and a newer one
    /// replaces the local copy whatever the token clocks say. Kinds that don't sync between Macs
    /// keep their own rule, and so do unstamped rotating logins (a runner's mirror-back, a phone).
    ///
    /// An unstamped static key has no order at all. From a phone it is a deliberate set
    /// (`unstampedIsDeliberate`, REMOTE_AGENT_LOGIN §8) and lands as the newest. From a Mac it is a
    /// key set before lineage existed (or on an older build), so it only fills an empty slot:
    /// otherwise a stale key on one Mac would overwrite the current key on every other.
    static func landingDecision(
        for kind: CredentialKind, incoming: Date?, local: Date?,
        holdsMaterial: Bool, holdsIdenticalMaterial: Bool, unstampedIsDeliberate: Bool
    ) -> LandingDecision {
        guard CredentialLineageStore.macSyncedKinds.contains(kind) else {
            return .land(supersedes: false, establishes: false)
        }
        let ordering = CredentialLineageStore.order(incoming: incoming, local: local)
        if ordering == .older { return .refuse }
        if holdsIdenticalMaterial {
            if ordering == .newer, let incoming { return .adoptLineage(incoming) }
            return .unchanged
        }
        if ordering == .unstamped, !CredentialLineageStore.rotatingKinds.contains(kind) {
            if unstampedIsDeliberate { return .land(supersedes: true, establishes: true) }
            return holdsMaterial ? .refuse : .land(supersedes: false, establishes: false)
        }
        return .land(supersedes: ordering == .newer, establishes: false)
    }

    /// Land mesh-wide credential deletions (`ClientMsg.credentialRevoke` /
    /// `HostMsg.credentialRevoked` / manifest gossip). Records each stone
    /// (`deletedAt`-monotonic — a replay returns empty), clears the matching local store, and
    /// returns the stones that carried new information, each *absorbing* the local copy's
    /// freshness stamp first: Claude stamps `updatedAt` as the token's future `expiresAt`, so a
    /// deletion minted "now" wouldn't otherwise cover the very copy it deletes — the bump is
    /// what keeps every other stale holder from resurrecting it. Callers propagate the
    /// returned (possibly bumped) stones onward.
    @discardableResult
    public func applyTombstones(_ incoming: [CredentialTombstone]) -> [CredentialTombstone] {
        let fresh = tombstoneRecorder(incoming)
        guard !fresh.isEmpty else { return [] }
        var applied: [CredentialTombstone] = []
        for stone in fresh {
            var effective = stone
            if plaintext(for: stone.kind) != nil {
                effective = stone.absorbing(freshness: freshness(of: stone.kind))
                if effective != stone { _ = tombstoneRecorder([effective]) }
            }
            clearLocalStore(for: stone.kind)
            applied.append(effective)
        }
        return applied
    }

    /// Every tombstone this device has recorded — pushed post-hello to connecting clients and
    /// gossiped inside the manifest so late joiners converge.
    public func recordedTombstones() -> [CredentialTombstone] {
        tombstoneReader()
    }

    /// The deletion half of `applyTombstones` on its own: clear this device's local copy of each
    /// tombstoned kind, without recording, absorbing, or gossiping anything.
    ///
    /// `applyTombstones` fuses "merge into the tombstone store" with "delete the material", which
    /// is right when this provider owns the merge. Under the HydrangeaNode client checkpoint the
    /// node owns the merge (it records into its own tombstone store and gossips the fresh stones
    /// itself) and asks the app for material deletion only — calling `applyTombstones` there would
    /// return empty on the already-recorded stones and delete nothing. `applyTombstones` itself is
    /// unchanged, so the legacy/server paths behave exactly as before.
    public func deleteLocalMaterial(for tombstones: [CredentialTombstone]) {
        for kind in Set(tombstones.map(\.kind)) {
            clearLocalStore(for: kind)
        }
    }

    /// The freshness stamp of a credential this device actually holds, for the kinds that carry
    /// one — the same value `applyTombstones` absorbs into an incoming stone. Nil when nothing is
    /// held locally (nothing to absorb) or the kind is stampless.
    public func heldFreshness(of kind: CredentialKind) -> Date? {
        guard plaintext(for: kind) != nil else { return nil }
        return freshness(of: kind)
    }

    /// Clear this device's own copy of a deleted kind. Only the kinds with a deletable local
    /// hub. A key held only in the process environment can't be deleted — the tombstone still
    /// records the deletion, so the kind stops being offered to the mesh.
    private func clearLocalStore(for kind: CredentialKind) {
        switch kind {
        case .claudeOAuth:
            ClaudeLoginKeychain.removeLogin()
        case .codexAuth:
            try? FileManager.default.removeItem(
                at: FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".codex/auth.json"))
        case .grokAuth:
            GrokAuthFile.clear()
        case .anthropicAPIKey:
            _ = ControlAPIKeyStore.clear()
        case .openAIAPIKey:
            _ = CodexControlAPIKeyStore.clear()
        case .xaiAPIKey:
            _ = XAIControlAPIKeyStore.clear()
        case .gitCredentialBundle:
            // The whole Managed Git identity — every default and every secret slot, including the
            // Nucleic-managed key. Nothing mints a tombstone for this kind today (Settings has no
            // "delete Git credentials everywhere" button); the case exists so the kind behaves
            // coherently if one ever arrives from the mesh.
            GitCredentialBundle.clearLocal()
        case .hydrangeaProjectKeyBundle:
            // Explicitly nothing. This provider holds no project-key store to clear — its bundle
            // is a read-only projection of the durability-owned producer inventory, and the
            // escrowed keys behind it are the project's only copy on this Mac. A whole-kind
            // `CredentialTombstone` for project keys is refused upstream; the ordinary revoke is
            // the per-project encrypted tombstone inside the bundle itself (slice-4 §3.2, §5.1).
            break
        default:
            break
        }
    }

    /// The credential's own freshness stamp parsed from `plaintext`, for the kinds that carry one
    /// (Claude `expiresAt` ms, Codex `last_refresh` s, Grok `expires_at` s) — the clock tombstones
    /// and descriptor merges run on. Nil for stampless kinds (API keys) and unparseable payloads.
    static func intrinsicStamp(of kind: CredentialKind, _ plaintext: Data) -> Date? {
        guard let json = String(data: plaintext, encoding: .utf8) else { return nil }
        switch kind {
        case .claudeOAuth:
            return ClaudeCredentialFormat.expiresAt(json)
                .map { Date(timeIntervalSince1970: $0 / 1000) }
        case .codexAuth:
            return CodexCredentialFormat.lastRefresh(json)
                .map(Date.init(timeIntervalSince1970:))
        case .grokAuth:
            return GrokCredentialFormat.expiresAt(json)
                .map(Date.init(timeIntervalSince1970:))
        case .gitCredentialBundle:
            // The Managed Git revision the producing device stamped. Nil on a bundle from before
            // the field existed, which then falls back to the wire stamp like any stampless kind.
            return (try? GitCredentialBundle.decode(plaintext))?.updatedAt
        case .hydrangeaProjectKeyBundle:
            // Decode validates, so a malformed payload has no stamp at all rather than a
            // plausible-looking one. The stamp is the producer's `revisedAt` — the same value
            // `freshness` reports and the outer descriptor must carry.
            return (try? HydrangeaProjectKeyBundle.decode(plaintext))?.revisedAt
        default:
            return nil
        }
    }

    /// A non-blank UTF-8 string from sealed plaintext (a key is a single trimmed line), or nil.
    private func nonBlankString(_ plaintext: Data) -> String? {
        guard let s = String(data: plaintext, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// Seal every kind in `need` this device holds to the runner's sealing key. The kind string
    /// is the AAD (a box can't be replayed as a different kind — `SealedCredentialRecord`'s
    /// contract). Kinds not held are skipped; an empty result means "nothing to offer".
    ///
    /// - Precondition: the caller has already authorized every kind in `need` for whoever will
    ///   receive it, and `need.sealingPublicKey` is a key it learned for that recipient rather
    ///   than one the recipient chose. That holds for the proactive push, which *builds* the need
    ///   from a pinned kind and a learned key. A need that arrived over the wire satisfies
    ///   neither — answer those through `sealedEnvelope(answering:requestedBy:)` (slice-4 §3.3).
    ///
    /// `forMacPeer` drops API keys this device holds only in its process environment. A peer Mac
    /// would persist such a key in its own Keychain store, where no mesh-wide deletion can reach
    /// the environment it came from. Runners still receive them, as before.
    public func sealedEnvelope(
        for need: WireCredentialNeed, forMacPeer: Bool = false
    ) -> SealedCredentialEnvelope? {
        let tombstones = tombstoneReader()
        var records: [SealedCredentialRecord] = []
        // Iterating `need.kinds` is also what keeps `.hydrangeaProjectKeyBundle` out of every
        // envelope the recipient did not name (slice-4 §3.2). Its `updatedAt` is the producer's
        // `revisedAt`, which the runner merge requires the outer record to match exactly.
        for kind in need.kinds {
            guard let plaintext = plaintext(for: kind) else { continue }
            if forMacPeer, isEnvironmentOnly(kind) { continue }
            let updatedAt = freshness(of: kind)
            // Never provision a deleted kind from a lingering local copy (see `manifest`).
            guard !tombstones.suppresses(kind: kind, updatedAt: updatedAt) else { continue }
            let stub = SealedCredentialRecord(
                kind: kind, updatedAt: updatedAt,
                box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
            guard let box = try? SealedCredentialBox.seal(
                plaintext, to: need.sealingPublicKey, additionalData: stub.additionalData)
            else { continue }
            let revision = CredentialLineageStore.macSyncedKinds.contains(kind)
                ? lineage.revision(of: kind) : nil
            records.append(SealedCredentialRecord(
                kind: kind, updatedAt: updatedAt, box: box, lineage: revision))
        }
        return records.isEmpty ? nil : SealedCredentialEnvelope(records: records)
    }

    /// Whether this device holds `kind` only through its process environment, with nothing in the
    /// store a mesh-wide deletion could clear. Only the API-key kinds have an environment source.
    private func isEnvironmentOnly(_ kind: CredentialKind) -> Bool {
        switch kind {
        case .anthropicAPIKey: return nonBlank(ControlAPIKeyStore.load()) == nil
        case .openAIAPIKey: return nonBlank(CodexControlAPIKeyStore.load()) == nil
        case .xaiAPIKey: return nonBlank(XAIControlAPIKeyStore.load()) == nil
        default: return false
        }
    }

    /// One authenticated requester as the *holding* device knows it — never as its need claims.
    /// Built from local state only (the pinned pairing record and the manifest this device
    /// received), which is what makes it usable as an authorization fact (slice-4 §3.3).
    public struct ProjectKeyRecipient: Sendable, Equatable {
        /// The pin-verified device whose connection carried the `credentialNeeded`.
        public let deviceID: String
        /// The kind pinned locally for that device (`PairedDevice.kind`), not its self-declaration.
        public let kind: PeerKind
        /// The sealing key this device learned for that peer from the peer's own manifest. Nil
        /// when none has been learned — which authorizes nothing.
        public let learnedSealingPublicKey: Data?
        /// The pin is a guest: no project key is sealed to it, whatever its kind (per-dispatch
        /// delivery to guest runners is T7). Tenancy plan §7.1.3.
        public let isGuest: Bool

        public init(
            deviceID: String, kind: PeerKind, learnedSealingPublicKey: Data?,
            isGuest: Bool = false
        ) {
            self.deviceID = deviceID
            self.kind = kind
            self.learnedSealingPublicKey = learnedSealingPublicKey
            self.isGuest = isGuest
        }

        /// Project keys go to headless runners only: exact `.cloud`. Deliberately not
        /// `PeerKind.canOwnSessions`, which groups `.mac` with `.cloud` — a peer Mac is a producer
        /// in this protocol, never a recipient (slice-4 §3.3). A guest never is, whatever kind it
        /// declares: guest status overrides kind at every recipient site (tenancy plan §7.1).
        public var mayReceiveProjectKeys: Bool { !isGuest && kind == .cloud }

        /// Whether project keys may be sealed *to this key* for this recipient: an exact `.cloud`
        /// peer, and the requested key byte-for-byte the 32-byte X25519 key this device learned
        /// for it. An unlearned key, a wrong length, or any mismatch authorizes nothing — that
        /// mismatch is precisely the "seal to a key the requester chose" exfiltration.
        public func authorizesProjectKeys(sealingTo sealingPublicKey: Data) -> Bool {
            guard mayReceiveProjectKeys,
                  let learned = learnedSealingPublicKey,
                  learned.count == 32,
                  sealingPublicKey.count == 32
            else { return false }
            return learned == sealingPublicKey
        }
    }

    /// Answer a `credentialNeeded` that arrived over the wire from `recipient` — the reactive,
    /// authorization-bearing counterpart to `sealedEnvelope(for:)`. Every field of `need` is
    /// peer-supplied, so a kind restricted to one class of recipient survives only when this
    /// device's *own* knowledge says so; the rest are answered exactly as before, and a need that
    /// asks for nothing else yields no envelope at all.
    ///
    /// A nil `recipient` is the transport saying it cannot attribute this need to an authenticated
    /// peer — indistinguishable, here, from an unauthorized one: the restricted kind is dropped.
    public func sealedEnvelope(
        answering need: WireCredentialNeed,
        requestedBy recipient: ProjectKeyRecipient?
    ) -> SealedCredentialEnvelope? {
        // T3 (tenancy plan §7.1.2 table F, G8): a guest is sealed nothing, project keys and provider
        // logins alike. The other kinds below are answered "exactly as before" for any attributed
        // requester, so the guest test has to come before the filter, not inside it.
        if recipient?.isGuest == true { return nil }
        let authorized = need.kinds.filter { kind in
            kind == .hydrangeaProjectKeyBundle
                ? recipient?.authorizesProjectKeys(sealingTo: need.sealingPublicKey) ?? false
                : true
        }
        let forMacPeer = recipient?.kind == .mac
        guard authorized.count != need.kinds.count else {
            return sealedEnvelope(for: need, forMacPeer: forMacPeer)
        }
        guard !authorized.isEmpty else { return nil }
        return sealedEnvelope(
            for: WireCredentialNeed(kinds: authorized, sealingPublicKey: need.sealingPublicKey),
            forMacPeer: forMacPeer)
    }

    // MARK: - Local sources

    /// Every kind this provider knows how to read — the full set the runner can land
    /// (`RunnerCredentialVault.landings`); kept in lockstep with that table.
    public static let allKinds: [CredentialKind] = [
        .claudeOAuth, .codexAuth, .grokAuth, .grokConfig,
        .githubToken, .anthropicAPIKey, .openAIAPIKey, .xaiAPIKey,
        .gitCredentialBundle, .hydrangeaProjectKeyBundle,
    ]

    /// The plaintext bytes for a kind, or nil when this device doesn't hold it.
    public func plaintext(for kind: CredentialKind) -> Data? {
        switch kind {
        case .claudeOAuth:
            // The login blob in the exact `.credentials.json` shape the CLI reads — Keychain
            // stores it as the bare OAuth object, so wrap it under `claudeAiOauth` if needed.
            guard let raw = ClaudeLoginKeychain.read() else { return nil }
            return Self.claudeCredentialsFileBytes(fromKeychainBlob: raw)
        case .codexAuth:
            // The Codex ChatGPT login is a plain file the host shares with its containers.
            return fileBytes(atHomePath: ".codex/auth.json")
        case .grokAuth:
            // The x.ai subscription login. Read through `GrokAuthFile` rather than the raw path
            // so `GROK_HOME` is honored and a file holding only the legacy web-login scope —
            // which the CLI ignores, so provisioning it would sign the mesh *out* — reads as
            // "not held" instead of as a credential.
            guard let json = GrokAuthFile.hostLoginJSON() else { return nil }
            return Data(json.utf8)
        case .grokConfig:
            return fileBytes(atHomePath: ".grok/config.toml")
        case .githubToken:
            return nonBlank(GitHubCredentialStore.loadToken())
        case .anthropicAPIKey:
            // The user-supplied Control API key (Keychain), else the process env.
            return nonBlank(ControlAPIKeyStore.load()) ?? envBytes("ANTHROPIC_API_KEY")
        case .openAIAPIKey:
            return nonBlank(CodexControlAPIKeyStore.load()) ?? envBytes("OPENAI_API_KEY")
        case .xaiAPIKey:
            return nonBlank(XAIControlAPIKeyStore.load()) ?? envBytes("XAI_API_KEY")
        case .gitCredentialBundle:
            // The whole Managed Git identity (mode + secret + flags), JSON-encoded. Nil when the
            // device has no usable git credential to forward (mode `.none` / empty slot).
            return try? GitCredentialBundle.capture()?.encoded()
        case .hydrangeaProjectKeyBundle:
            // The injected producer bundle in its one permitted encoding (slice-4 §3.2). Never
            // read from a store here: this provider is built inside a detached task, and the
            // inventory that owns these keys lives behind the durability actor. `encoded()`
            // re-validates, so an inconsistent bundle reads as "not held" rather than being
            // sealed to a runner. An empty bundle carries no key and no tombstone, so it is
            // nothing to offer either.
            guard let bundle = projectKeyBundle, !bundle.projects.isEmpty else { return nil }
            return try? bundle.encoded()
        default:
            return nil
        }
    }

    /// Bytes of a file under the user's home, or nil if absent.
    private func fileBytes(atHomePath path: String) -> Data? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path)
        return try? Data(contentsOf: url)
    }

    /// A non-blank string as UTF-8 bytes, or nil.
    private func nonBlank(_ value: String?) -> Data? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return Data(value.utf8)
    }

    /// A non-blank env var as bytes, or nil.
    private func envBytes(_ name: String) -> Data? {
        nonBlank(ProcessInfo.processInfo.environment[name])
    }

    /// Wrap the raw Keychain OAuth value into the `{ "claudeAiOauth": { … } }` file shape the
    /// `claude` CLI reads. The Keychain item is already that object (or already wrapped, on some
    /// versions) — detect and normalize so the landed file is always CLI-valid.
    static func claudeCredentialsFileBytes(fromKeychainBlob raw: String) -> Data? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if obj["claudeAiOauth"] != nil {
            return data  // already file-shaped
        }
        let wrapped = ["claudeAiOauth": obj]
        return try? JSONSerialization.data(withJSONObject: wrapped)
    }

    /// Best-effort freshness for a kind: the rotating logins' own timestamps (Claude `expiresAt`
    /// ms, Codex `last_refresh` s, Grok `expires_at` s) when readable, so cross-device merge picks
    /// the newest; else now (a static key has no lineage — the newest capture wins trivially).
    private func freshness(of kind: CredentialKind) -> Date {
        switch kind {
        case .claudeOAuth:
            if let raw = ClaudeLoginKeychain.read(), let expiresMs = ClaudeLoginKeychain.expiresAt(raw) {
                return Date(timeIntervalSince1970: expiresMs / 1000)
            }
        case .codexAuth:
            if let bytes = plaintext(for: .codexAuth), let json = String(data: bytes, encoding: .utf8),
               let last = CodexAuthFile.lastRefresh(json) {
                return Date(timeIntervalSince1970: last)
            }
        case .grokAuth:
            if let json = GrokAuthFile.hostLoginJSON(), let expires = GrokAuthFile.expiresAt(json) {
                return Date(timeIntervalSince1970: expires)
            }
        case .gitCredentialBundle:
            // The Managed Git config has a real revision clock of its own, so report it rather
            // than "now" — otherwise every manifest and every seal would claim to be the freshest
            // and cross-device merge would degenerate into last-to-speak-wins.
            return GitHubCredentialSettings.ensureManagedGitStamp()
        case .hydrangeaProjectKeyBundle:
            // The producer's own persisted revision clock, never now: the runner merge requires
            // the outer `updatedAt` to equal `bundle.revisedAt` exactly, so a "now" stamp would
            // reject every provision. With no bundle held there is nothing to stamp, and
            // `.distantPast` fails closed (any tombstone suppresses it).
            return projectKeyBundle?.revisedAt ?? .distantPast
        default:
            break
        }
        return Date()
    }
}

private extension Array where Element == CredentialTombstone {
    func suppresses(kind: CredentialKind, updatedAt: Date) -> Bool {
        first { $0.kind == kind }?.suppresses(recordUpdatedAt: updatedAt) ?? false
    }
}

/// The device's credential-sealing keypair persistence — the recipient key a runner seals a
/// mirrored-back credential to (`credentialUpdate`). Keychain on macOS, the 0600-file store on
/// Linux. Distinct account from the runner's own sealing key (a device is never a runner).
private enum DeviceSealingKeyStore {
    private static let account = "com.nucleic.device.credential-sealing"

    static func loadOrCreate() -> Data {
        if let data = load(), data.count == 32 { return data }
        let fresh = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        save(fresh)
        return fresh
    }

    private static func load() -> Data? { SecretStores.default.get(service: nil, account: account) }
    private static func save(_ data: Data) {
        SecretStores.default.set(service: nil, account: account, data: data)
    }
}
