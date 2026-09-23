# Hydrangea project materialization — slice 4 implementation contract

This is the binding implementation contract for slice 4: sealed project-key distribution to headless runners, durable runner key custody, exact-generation presence, and Linux materialization enablement. Slices 1–3 are frozen at commits `ac7c0075`, `b70393f6b`, and `73df0b663`. Slice 4 does not redesign project capture or materialization; it makes the already-landed receiver usable by a `nucleicd`/`.cloud` host after a restart.

Line numbers below were re-verified in the shared worktree on 2026-09-13. Declaration and function names, not shifted line numbers, are the ownership boundaries. Every file governed by `tools/hydrangea-convergence/check.py` must change with its standalone twin in the same worker. `CredentialProvider`, `RunnerCredentialVault`, `GitHubCredentials`, AppStore, `NucleicHeadless`, and `nucleicd` are monorepo-only.

The acceptance invariant is: a runner becomes a Hydrangea materializer for `(projectUUID, generation)` only after an authenticated Mac has sealed that exact key generation to the runner, the runner has atomically merged and durably stored it, a real `HydrangeaKeyCustody.key(for:generation:)` read has succeeded, and the resulting exact pair has been published in `RunnerPresence`. Merely pairing, receiving a manifest, holding ciphertext, or advertising the Welcome capability is never enough.

## 1. Frozen inputs, boundaries, and literals

### 1.1 Frozen slice-3 surface

All slice-1 through slice-3 contracts are inputs. In particular:

- `RunnerPresence.canMaterializeProjects` and `decryptableProjectKeyGenerations` keep their default-false/default-empty, omit-default, canonical ordering contract at `Sources/NucleicProtocol/Sync/MeshCastChannels.swift:305-404` and its protocol twin. The exact-pair list remains evidence, not a secret or an inventory promise (`SCRATCH-slice3-spec.md:356-385`).
- `AppStore.canMaterializeProjectsHere` remains the one predicate behind Welcome and presence; its node, durability-port, sync, running-state, and producer-generation conjuncts already apply to a full headless AppStore (`Sources/NucleicCore/AppStore.swift:21388-21411`).
- `HydrangeaKeyCustody.key(for:generation:)` remains read/recover-only, while `ensureKey(for:)` remains the generation-1 local-enrollment mint path (`Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift:71-124` and its Core twin).
- Mac generation-aware escrow retains the exact services `"nucleic.carbon.projectKey"` and `"nucleic.hydrangea.projectKey"`, the bare UUID account for generation 1, and `<UUID>#<n>` for later generations (`Sources/NucleicCore/Hydrangea/HydrangeaCrypto.swift:530-654` and its Core twin).
- The project capture pin, mutation fence, materialization journal, tenancy/retention rules, scorer arms, and exact dirty-checkout behavior landed by slice 3 do not change here. Review finding 14 requires the complete provider/vault/custody treatment, and finding 20 requires an exact generation rather than UUID-only presence (`SCRATCH-hydrangea-materialize-design.md:578-584`).

Open risk 6 remains binding: rotation is a fleet transaction and an old key cannot be discarded while a current or retained chain refers to it. Open risk 11 also remains binding: revocation cannot make plaintext already learned by an offline or compromised runner unknown again (`SCRATCH-hydrangea-materialize-design.md:548-560`). Slice 4 must not weaken the writer-safe GC/retention work or the project mutation fence introduced to close review findings 6 and 11 (`SCRATCH-hydrangea-materialize-design.md:570-575`).

### 1.2 New frozen literals

Slice 4 introduces exactly these externally meaningful literals:

```text
hydrangea-project-key-bundle
.nucleic/hydrangea-project-keys.json
```

Add the kind exactly as:

```swift
public static let hydrangeaProjectKeyBundle =
    CredentialKind(rawValue: "hydrangea-project-key-bundle")
```

The declaration is beside `gitCredentialBundle` in `CredentialKind` (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:269-298` and `hydrangea/Sources/HydrangeaProtocol/Sync/RunnerMessages.swift`). Because `SealedCredentialRecord.additionalData` is exactly `Data(kind.rawValue.utf8)`, the sealed-box AAD is also the exact UTF-8 bytes of `"hydrangea-project-key-bundle"`; there is no prefix, UUID suffix, NUL, or version byte (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:489-506` and its twin).

The runner path is resolved only as:

```swift
home.appendingPathComponent(".nucleic/hydrangea-project-keys.json")
```

where `home` is the daemon home selected by `RunnerCredentialVault.processHome()` (`Sources/NucleicCore/Sync/RunnerCredentialVault.swift:26-47`). `.nucleic` is owner-only `0700`; the file is atomically replaced and owner-only `0600`. Use `SecretFile.createDirectory` and `SecretFile.write`, whose POSIX contracts are exactly those modes (`Sources/NucleicCore/SecretFile.swift:18-54`), and re-apply owner-only permissions when either path already exists rather than trusting a widened ancestor.

No dynamic credential kind per project is permitted. All project entries travel as one credential record, as required by design C.1 (`SCRATCH-hydrangea-materialize-design.md:197-223`).

## 2. Frozen v2 plaintext DTO, codec, and merge algebra

### 2.1 Plaintext bundle DTO

Add public `Sendable`, `Codable`, `Equatable` declarations to both copies of `RunnerMessages.swift`, after `CredentialKind` and before the credential descriptor types (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:269-314`). The plaintext shape is verbatim:

```text
HydrangeaProjectKeyBundle {
  v: 1
  producerDeviceID: String
  producerRevision: UInt64
  revisedAt: Date
  projects: [{
    projectUUID,
    generations: [{ generation, keyBytes }],
    activeGeneration,
    revisedAt,
    revokedThroughGeneration?,
    revokedAt?
  }]
}
```

The concrete nested public names are `HydrangeaProjectKeyBundle.Project` and `HydrangeaProjectKeyBundle.Generation`. Their fields and coding keys are exactly the spellings above. `v` is an `Int` that must equal `1`; `producerRevision`, every `generation`, and `activeGeneration` are `UInt64`; every generation is normalized to at least 1; and `keyBytes` must be exactly 32 bytes, matching `HydrangeaCrypto.ProjectKey` (`Sources/NucleicCore/Hydrangea/HydrangeaCrypto.swift:73-88` and its Core twin). Empty `producerDeviceID`, duplicate project UUIDs, duplicate generation numbers within one project, generation 0, malformed keys, `revokedAt` without `revokedThroughGeneration`, and a live `activeGeneration` absent from `generations` are invalid. An active generation at or below `revokedThroughGeneration` is allowed only when the project has no unsuppressed generation: that is the encrypted tombstone-only state.

Before encoding, sort `projects` by uppercased `projectUUID.uuidString` and each `generations` array by ascending generation. Encoding uses the same deterministic JSON decisions as `ProtocolJSON`: default key names, deferred-to-`Date` seconds, base64 `Data`, and `.sortedKeys` plus `.withoutEscapingSlashes` (`Sources/NucleicProtocol/Sync/ProtocolJSON.swift:31-67` and its twin). Expose one canonical `encoded()` and one validating `decode(_:)`; callers may not instantiate a fresh, differently configured `JSONEncoder`. Canonical encode → decode → encode must be byte-identical.

### 2.2 One sealed record and stable outer revision

The entire canonical JSON is the plaintext of exactly one `SealedCredentialRecord(kind: .hydrangeaProjectKeyBundle, ...)`. The record's `updatedAt` must equal the bundle's durable `revisedAt` exactly. It is never `Date()` evaluated while building a manifest or envelope. `producerRevision` is the monotonic integer clock; `revisedAt` is its persisted, strictly advancing wire/descriptor stamp. Re-reading unchanged state returns the same revision, stamp, bytes, descriptor, and digest.

`CredentialProvider.sealedEnvelope(for:)` continues to seal only kinds actually named by the `WireCredentialNeed`; a project bundle is never opportunistically appended to an unrelated need (`Sources/NucleicCore/Sync/CredentialProvider.swift:290-309`). The existing sealed channel remains `credentialManifest`/`credentialProvision`, through `ConnectionHandler` and the node bridge (`Sources/NucleicCore/Sync/ConnectionHandler.swift:855-870`; `Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift:390-405`). No new message case, shard payload, cast, or create-project field is added.

### 2.3 Entry-wise merge, independent of arrival order

The outer record is a retransmission/revision envelope, not a whole-state last-writer-wins value. The runner merges valid plaintext atomically by `(projectUUID, generation)`:

1. Authenticate the supplying connection and require `bundle.producerDeviceID == fromDeviceID`. The sender must be a currently paired `.mac`. A `.phone`, `.cloud`, unpaired source, or mismatched producer ID is rejected before mutation.
2. Track `producerRevision`, `revisedAt`, and canonical plaintext digest per producer. A lower revision is a stale no-op after conflict validation. An equal revision with a different digest is a producer-fork security conflict. A higher revision must have `revisedAt` strictly later than that producer's prior stamp. Different producers' clocks are never compared.
3. Merge the highest `revokedThroughGeneration` per project first. A larger value suppresses and removes all stored key bytes `<= n`; retain non-secret digests for already-seen generations so a later conflicting spelling can still be diagnosed. Equal thresholds are idempotent. `revokedAt` accompanies the winning threshold and is diagnostic only.
4. Add every unsuppressed unseen generation. A higher generation adds; it does not remove an older unsuppressed generation. The same `(UUID, generation)` with identical bytes is a no-op. Different bytes for the same pair are a security conflict, regardless of outer date, producer, or arrival order; reject the complete incoming record and leave the file, aggregate revision, custody, and presence unchanged.
5. Omission never deletes a project, generation, tombstone, producer clock, or active marker. Entry and outer `revisedAt` values never arbitrate key bytes.
6. Merge `activeGeneration` monotonically to the greatest asserted value that is either present and unsuppressed or represents the tombstone-only state. It is routing/rotation metadata; decryption always uses the generation named by the pinned head.

The merge must be associative, commutative across distinct producer updates, and idempotent for replay. The only non-merge result is a fail-closed security conflict. Do not catch that conflict and continue with other entries from the same bundle.

### 2.4 Portable durable state helper

Put canonical validation and both durable stores in a new twinned Core file:

```text
Sources/NucleicCore/Hydrangea/HydrangeaProjectKeyBundleStore.swift
hydrangea/Sources/HydrangeaCore/HydrangeaProjectKeyBundleStore.swift
```

Add `HydrangeaProjectKeyBundleStore.swift` to `CORE_FILES` beside `HydrangeaKeyCustody.swift` in the convergence allowlist (`tools/hydrangea-convergence/check.py:136-157`). This helper is Foundation/Core-only, uses the existing twinned `SecretFile`, and is the Linux-testable authority; `RunnerCredentialVault` owns sealed-box opening and delegates plaintext merge to it.

The fix-round-6 review versions the frozen interface as **v2**. The complete current v2 surface is:

```swift
public struct HydrangeaProjectKeyMergeOutcome: Sendable, Equatable {
    public let changed: Bool
    public let added: [HydrangeaDecryptableProjectKey]
    public let removed: [HydrangeaDecryptableProjectKey]
    public let available: [HydrangeaDecryptableProjectKey]
    public let aggregateRevisedAt: Date?
}

public struct HydrangeaProjectKeyMergePlan: Sendable, Equatable {
    public let changed: Bool
    public let tombstoned: [HydrangeaDecryptableProjectKey]
    public let stateDigest: String
}

public final class HydrangeaRunnerProjectKeyStore: @unchecked Sendable {
    public init(home: URL, now: @escaping @Sendable () -> Date = Date.init)
    public func preflightMerge(
        _ bundle: HydrangeaProjectKeyBundle,
        authenticatedProducerDeviceID: String
    ) throws -> HydrangeaProjectKeyMergePlan
    public func merge(
        _ bundle: HydrangeaProjectKeyBundle,
        outerUpdatedAt: Date,
        authenticatedProducerDeviceID: String,
        preflight plan: HydrangeaProjectKeyMergePlan
    ) throws -> HydrangeaProjectKeyMergeOutcome
    public func merge(
        _ bundle: HydrangeaProjectKeyBundle,
        outerUpdatedAt: Date,
        authenticatedProducerDeviceID: String
    ) throws -> HydrangeaProjectKeyMergeOutcome
    public func keyBytes(projectUUID: UUID, generation: UInt64) -> Data?
    public func availableKeyGenerations() -> [HydrangeaDecryptableProjectKey]
    public func currentPlaintext() -> Data?
    public func digest() -> String?
    @discardableResult public func removeAll() throws -> Bool
}
```

The v2 plan/digest and token-bearing merge close the preflight-to-commit race; the token-less merge
remains only for source-compatible one-shot store callers. `removeAll` is throwing so an absent file
(`false`) cannot be confused with an unlink or parent-directory durability failure. All other shapes
remain unchanged from v1.

The runner file has a private version-1 canonical schema containing a persisted aggregate revision/stamp, per-producer revision/stamp/digest, merged project entries, and retained seen-generation digests. It is guarded by one process lock around read/validate/merge/atomic-write so simultaneous provisions cannot lose updates. `aggregateRevisedAt` advances monotonically only on an actual merged-state change and is stable on reads/replays; it is the runner's recipient-revision descriptor, never authority to produce a project-key bundle.

The same file defines a `HydrangeaProjectKeyProducerInventory` rooted in the durability store. It persists metadata and SHA-256 key fingerprints, not duplicate key bytes. It exposes content-gated `recordAvailable`, `recordRecovered`, `recordRevoked`, `recordRotationProvisioned`, `markActive`, and `bundle(producerDeviceID:keyProvider:)`. Each producer has a durable `UInt64` revision and monotonic `revisedAt`; the first nonempty bundle is revision 1. Enrollment, actual escrow recovery, generation provisioning, active-generation change, and revoke each bump once; replay or an unchanged read does not. A same-slot fingerprint change is the same security conflict as the runner merge. The `keyProvider` is `HydrangeaKeyCustody.key(for:generation:)`, so export is a read-only view of custody rather than a second source of key truth.

## 3. Mac producer and credential-mesh routing

### 3.1 Durability-owned inventory

`HydrangeaService` owns the producer inventory beside its custody/keyring and exposes it through two new defaulted `HydrangeaDurabilityRuntime` methods: `projectKeyBundle(producerDeviceID:) async -> HydrangeaProjectKeyBundle?` and `purgeProjectKeys(projectUUID:throughGeneration:) async`; test doubles default to nil/no-op (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:109-251` and its Node twin). The live factory constructs the inventory beneath the resolved durability root and binds it to the service at `HydrangeaDurabilityRuntimeFactory.live` (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:254-290` and its twin). The resolved root is `storageLocations.hydrangeaStore`, not daemon HOME or `UserDefaults` (`Sources/NucleicCore/AppStore.swift:19496-19512`).

The producer metadata file is `project-key-bundle-inventory.json` beneath that durability root, written owner-only. This file is the chosen durable location for the per-producer clock. Key bytes remain only in custody files/Keychain until a canonical bundle is built. `HydrangeaService.custodyKeyEnsured` records generation-1 enrollment after `ensureKey` succeeds (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:1749-1753` and its Core twin). The generation-aware recovery path records a recovery only when the recover callback, rather than cache/disk, returned a key (`Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift:83-109` and its twin). Rotation/revoke call the explicit inventory methods; merely observing a head never invents an inventory entry.

For each mutation, the affected project's `revisedAt` and the producer bundle's `revisedAt` advance to the same persisted monotonic event stamp, `producerRevision` increments once, and `revokedAt` is that event stamp when a revoke advances the threshold. Reads and content-identical replays change none of those values.

A producer bundle contains every unsuppressed generation the inventory says this device is authorized to distribute and whose custody read succeeds, plus every retained per-project tombstone even when no key remains. A failed custody read omits the key and does not call `ensureKey`. It also does not erase the inventory entry: omission is not deletion. Removal of one local `Project` does not create a revoke or delete an old generation; retention/tenancy decides when a generation can eventually leave custody.

### 3.2 `CredentialProvider`

Extend `CredentialProvider.init` with an immutable, optional `projectKeyBundle` value. AppStore obtains that value asynchronously from the durability runtime before entering its detached Keychain work; the provider itself must not reach across actors. A default nil preserves every phone, runner, test, and legacy call site (`Sources/NucleicCore/Sync/CredentialProvider.swift:22-50`; `Sources/NucleicCore/AppStore+HydrangeaNode.swift:1090-1111`).

The new kind is added to all of these provider regions:

- `manifest`, which advertises it only when the injected bundle validates and is not suppressed (`Sources/NucleicCore/Sync/CredentialProvider.swift:59-80`);
- `plaintext`, which returns only the bundle's canonical encoding (`Sources/NucleicCore/Sync/CredentialProvider.swift:322-358`);
- `freshness` and `heldFreshness`, which return the persisted `bundle.revisedAt`, never now (`Sources/NucleicCore/Sync/CredentialProvider.swift:221-227,392-419`);
- `intrinsicStamp`, which validates/decodes and returns that same `revisedAt` (`Sources/NucleicCore/Sync/CredentialProvider.swift:259-281`);
- `sealedEnvelope`, which includes it only when the need names it and uses the same stamp (`Sources/NucleicCore/Sync/CredentialProvider.swift:290-309`); and
- `allKinds`, which stays equal to `RunnerCredentialVault.supportedKinds` (`Sources/NucleicCore/Sync/CredentialProvider.swift:312-320`).

`landUpdate` and `clearLocalStore` must explicitly no-op for `.hydrangeaProjectKeyBundle` (`Sources/NucleicCore/Sync/CredentialProvider.swift:83-173,229-257`). A runner's descriptor or mirror-back can never authorize a Mac to add, replace, delete, or revoke project keys. There is no `CredentialTombstone` production entry point for this kind: per-project encrypted tombstones are the only ordinary revoke representation.

### 3.3 Recipient selection and triggers

Rename/refactor `AppStore.syncManagedGitToPeers` into `syncManagedCredentialsToPeers(only:)` at `Sources/NucleicCore/AppStore.swift:20120-20188`. Preserve `managedGitDidChange`/`commitManagedGitChange` behavior and the Git content-fingerprint anti-ping-pong gate (`Sources/NucleicCore/AppStore.swift:20122-20149`). For each connected device that is still paired and has a nonempty manifest sealing key:

- `.mac`: request/seal only `.gitCredentialBundle`;
- `.cloud`: request/seal both `.gitCredentialBundle` and `.hydrangeaProjectKeyBundle`;
- every non-session-owning kind, including phones: neither secret bundle.

`PeerKind.canOwnSessions` currently groups `.mac` and `.cloud` (`Sources/NucleicProtocol/Sync/PeerTypes.swift:15`), so the implementation must branch on exact kind rather than reuse that broad predicate for project keys. A self-hosted/headless runner identifies as `.cloud`; `nucleicd` sets that before startup (`Sources/nucleicd/Nucleicd.swift:77-108`).

Project bundles go only to paired runners. Other Macs already recover from synchronizable iCloud Keychain (`Sources/NucleicCore/Hydrangea/HydrangeaCrypto.swift:533-545` and its Core twin); sending them a second copy through the credential mesh would create competing producer authority, broaden secret exposure, and add no recovery capability. Git bundles continue converging Mac↔Mac and Mac→runner unchanged.

Call `syncManagedCredentialsToPeers`:

1. when a manifest/sealing key first arrives from a connected peer;
2. when a connected `.cloud` peer's persisted project-bundle descriptor stamp changes;
3. after local enrollment, actual key recovery, rotation provisioning/activation, or revoke advances the producer inventory revision; and
4. from the existing managed-Git change hook.

The trigger wiring is explicit. `foldHydrangeaNode(event:)` schedules the sync from its `.headAdvanced` arm after enrollment/local production (`Sources/NucleicCore/AppStore+HydrangeaNode.swift:167-237`). `localRunnerPresence` compares the producer inventory revision before and after each successful Mac custody probe and schedules the sync when iCloud recovery advanced it (`Sources/NucleicCore/AppStore.swift:24011-24057`). The explicit rotation and revoke entry points call the sync after their durable inventory mutation commits. Coalesce concurrent triggers, but do not debounce away the final revision.

`DeviceCredentialRecord` must retain canonical descriptor stamps as well as the sealing key/leases, compare before replacement, and treat a sealing-key change as a resend trigger (`Sources/NucleicCore/AppStore.swift:19965-19998`). A runner manifest appends a non-secret held descriptor for `.hydrangeaProjectKeyBundle` whose `updatedAt` is the persisted runner aggregate stamp. It never exposes project IDs, generations, or bytes. An unchanged file produces an unchanged descriptor, so reconnect/replay cannot ping-pong.

Runner `credentialNeed()` adds the kind when the file is absent, corrupt, unsupported, or contains no unsuppressed key; the proactive Mac push still runs for every connected paired runner even when it is not missing (`Sources/NucleicCore/AppStore.swift:19869-19898`). `CredentialManifest` remains descriptors/leases/sealing key/tombstones only (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:434-471` and its twin).

## 4. Runner vault and Linux custody

### 4.1 `RunnerCredentialVault` frozen v2 API

Treat the bundle as a store-backed special case beside `gitCredentialBundle`, never as a generic `Landing` row (`Sources/NucleicCore/Sync/RunnerCredentialVault.swift:88-149,151-206`). Add it to `supportedKinds`; make `missingKinds`, `land`, `remove`, `currentPlaintext`, and `digest` delegate to `HydrangeaRunnerProjectKeyStore` (`Sources/NucleicCore/Sync/RunnerCredentialVault.swift:121-149,163-228,280-293`). Fix round 6 supersedes the fail-open v1 shapes and freezes this v2 surface:

```swift
public func landProjectKeyBundle(
    _ record: SealedCredentialRecord,
    from authenticatedProducerDeviceID: String,
    beforeMerge: ([HydrangeaDecryptableProjectKey]) throws -> Void = { _ in }
) throws -> HydrangeaProjectKeyMergeOutcome

public func projectKeyGenerations() -> [HydrangeaDecryptableProjectKey]
public func projectKeyDescriptor(deviceID: String) -> CredentialRecordDescriptor?
public func landedProjectKeyRevisions() -> [String: UInt64]
public func tombstonedProjectKeyGenerations() throws
    -> [HydrangeaDecryptableProjectKey]
@discardableResult public func remove(_ kind: CredentialKind) throws -> Bool
@discardableResult public func purgeProjectKeys() throws -> Bool
```

The `beforeMerge` hook is the write-ahead suppression boundary between tokenized preflight and
commit. Raw project-key lookup is no longer public; the internal generation-recovery closure is the
only aggregate-to-custody byte path. `remove` throws and refuses the project-key kind so callers
cannot collapse a two-store transition into generic deletion. `purgeProjectKeys` throws so physical
absence is distinguishable from failed verified deletion. Revision/tombstone accessors are
identity/clock-only reconstruction APIs and expose no key bytes.

`landProjectKeyBundle` checks the exact kind, opens with the vault's private X25519 key and `record.additionalData`, validates `record.updatedAt == bundle.revisedAt`, validates the authenticated producer ID, and then performs the tokenized atomic entry merge. The internal custody recovery closure normalizes generation 0 to 1 only at the custody boundary, returns nil for missing/corrupt/suppressed/malformed keys, and constructs a 32-byte `HydrangeaCrypto.ProjectKey`; it never generates, repairs, or substitutes an active generation. File decode failure is fail-closed and makes the kind missing; do not overwrite a corrupt file with empty state during a read.

`remove(.hydrangeaProjectKeyBundle)` refuses the kind; only `purgeProjectKeys()` deletes the entire
runner file, as one half of AppStore's verified aggregate-plus-custody purge. `currentPlaintext`
returns the canonical persisted aggregate bytes, and `digest` hashes those bytes. The kind is
omitted from `mirrorableKinds`: only the rotating OAuth login rows are mirrored
(`Sources/NucleicCore/Sync/RunnerCredentialVault.swift:272-313`). It is not a `Landing`, has no
environment variable, and `exportPersistedTokens()` must never read or export it
(`Sources/NucleicCore/Sync/RunnerCredentialVault.swift:238-250`).

### 4.2 Linux recovery binding

Add `HydrangeaDurabilityEscrowSeam.runner(recoverGeneration:)`, which sets both escrow closures nil, maps legacy recovery to generation 1, and installs the supplied generation-aware recovery. Extend `makeLive` with an optional injected runner generation-recover closure. Preserve the Darwin branch byte-for-byte in behavior; in the `#else` branch, return `.runner(recoverGeneration:)` rather than unconditional `.none` (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:4-53` and its Node twin). Receiving a key never turns a runner into an escrow/producer.

At node construction, a host with `runnerCredentialVault != nil` supplies:

```swift
{ projectUUID, generation in
    vault.projectKey(projectUUID: projectUUID, generation: generation)
}
```

Normal cockpit Macs supply no runner closure and keep `HydrangeaKeyEscrow`; the binding point is `AppStore.hydrangeaNodeForStart` (`Sources/NucleicCore/AppStore+HydrangeaNode.swift:73-116`). `HydrangeaDurabilityRuntimeFactory.live` continues to bind the selected `escrowGeneration`/`recoverGeneration` onto custody after creating the service (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:272-289` and its twin). Thus Linux executes the `#else` runner closure, while Darwin uses iCloud unless a test explicitly selects the same runner seam.

No missing-key path may call `ensureKey`. `HydrangeaKeyCustody.key(for:generation:)` first checks cache/disk and only then the generation-aware recover callback (`Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift:83-109` and its Core twin); a successful vault recovery may be cached to the durability-root custody file under the existing generation-qualified filename (`Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift:136-163` and its Core twin).

### 4.3 Presence and redrain ordering

On a runner, `AppStore.localRunnerPresence` gets candidate pairs from `vault.projectKeyGenerations()`, not from a manifest, peer claim, project row, or guessed generation 1. It still advertises only candidates for which `service.custody.key(for:generation:)` succeeds, sorted UUID then generation. Cockpit Macs retain the existing project/head candidate discovery and the same successful-read filter (`Sources/NucleicCore/AppStore.swift:24006-24075`).

After an actual bundle merge change, `receiveCredentialProvision` must perform this order on the runner:

1. purge every removed/suppressed slot from the custody in-memory cache and generation-qualified custody file;
2. make the new vault state visible to the runtime;
3. `await hydrangeaNode.publishPresenceNow()` so the exact successful pairs are folded locally and cast to peers; then
4. call `hydrangeaNode.requestDispatchDrain()`.

The existing immediate publication and local fold are `HydrangeaNode.publishPresenceNow` (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift:4-32` and its Node twin); the single-flight drain is `requestDispatchDrain` (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift:109-120` and its Node twin). A duplicate/no-op bundle does neither. A conflict does neither. A revoke publishes the reduced list before draining. `samePresenceContent` already includes both materialization fields, so an exact-pair change is observable (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift:169-186` and its Node twin).

The provisioning path's first drain remains after the runner Welcome (`Sources/NucleicCore/AppStore.swift:24902-24936`). At that moment a new runner has no exact key pair and therefore ranks only in the existing clone arm. The bundle landing causes the required second drain. This ordering closes design E.6 and review finding 15 (`SCRATCH-hydrangea-materialize-design.md:396-409,579-580`).

### 4.4 Linux build gate

Keep `HydrangeaProjectMaterializationBuildGate.isEnabled` false on Linux until every required test in §8 passes. The final worker then changes only its platform condition to:

```swift
#if os(macOS) || os(Linux)
static let isEnabled = true
#else
static let isEnabled = false
#endif
```

in both `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterializationBuildGate.swift:1-7` and its Core twin. Do not special-case `nucleicd` in `canMaterializeProjectsHere`: `NucleicHeadless.makeStore` constructs the full AppStore/runtime (`Sources/NucleicCore/NucleicHeadless.swift:63-177`), and `nucleicd` loads persistent state and starts that store (`Sources/nucleicd/Nucleicd.swift:63-158`). Its existing runtime conjuncts are the intended fail-closed gate.

## 5. Revocation, rotation, and lifecycle

### 5.1 Per-project revoke now

Slice 4 implements the encrypted per-project `revokedThroughGeneration`/`revokedAt` representation, producer revision bump, runner merge, stale-entry suppression, local key-byte removal, custody cache/file purge, presence removal, and redrain. The producer must retain the tombstone in every later bundle; omission never clears it. A later generation `> revokedThroughGeneration` can re-enroll normally.

The generic `CredentialTombstone` remains whole-kind and is insufficient for this operation because it merges only by `CredentialKind` (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:360-432` and its twin). Production code must refuse `revokeCredentialMeshWide(.hydrangeaProjectKeyBundle)` rather than accidentally suppressing every project's future update (`Sources/NucleicCore/AppStore.swift:20011-20059`; `Sources/NucleicCore/Node/Client/HydrangeaClientHandlers.swift:151-160`). A legacy whole-kind stone received from the wire is fail-safe: purge the runner file/custody and suppress the kind, but never translate it into a per-project claim.

On a runner, local `leaveMesh` and `resetHydrangeaMeshConfig` purge the project-key vault and all recovered custody generations before the fresh identity can advertise (`Sources/NucleicCore/AppStore.swift:20764-20845`). Daemon/container deprovision removes the daemon HOME and durability root. Revoking some other paired Mac must not purge this runner's own keys. When a runner itself learns that its membership was revoked, it performs the same purge before stopping; if it is offline, no erasure is guaranteed.

### 5.2 Rotation surface now; fleet transaction later

The DTO, multi-generation stores, generation-aware custody, explicit `recordRotationProvisioned`/`markActive` APIs, tombstones, and tests for generation `n+1` land in slice 4. The production rotation transaction does not.

The later transaction is fixed as:

1. mint and provision generation `n+1` without changing active generation;
2. wait until the intended runners acknowledge/advertise the exact new pair;
3. under the project mutation fence, emit parentless full checkpoints for every live stream with `keyGeneration = n+1`;
4. wait for those heads to become durable;
5. atomically mark `n+1` active; and
6. retain each older generation until no current or retained head refers to it.

This is deferred because it crosses snapshot production, every live stream, durable-head acknowledgement, writer-safe retention, and root lifecycle—the exact unresolved fleet transaction in open risk 6. Shipping a superficially small “active generation” toggle here would permit mixed-generation parent chains or early key deletion. Slice 4 APIs must therefore have no user-facing/general production caller that can mark generation `>1` active outside that future transaction. Tests may construct generation-2 bundles directly.

For confidentiality after removing a recipient, the complete response is future rotation plus parentless reseed plus permanent exclusion of that recipient. A tombstone alone is only a local-use instruction. It may delete the cooperating runner's files and stop advertisement; it cannot retract bytes the runner copied, ciphertext on relays, or an offline compromise (`SCRATCH-hydrangea-materialize-design.md:239-256,555-560`).

## 6. Security and compatibility rules

1. Raw key bytes appear only in custody/escrow, the canonical plaintext immediately before sealing/after opening, the X25519 sealed box, and owner-only local key files. They never appear in `RunnerPresence`, casts, `CredentialManifest`, logs, diagnostics, `WireCreateProjectRequest`, project descriptors, or dispatch receipts. Presence exposes only the already mesh-visible UUID and integer generation; manifests expose only kind/provenance/stamp (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:300-314,434-471` and its protocol twin).
2. The project bundle is sealed independently to each recipient's current sealing public key. A record sealed for another key or kind must fail open because the kind raw value is AAD (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:489-506` and its protocol twin). Never cache or fan out one recipient's ciphertext.
3. Only an authenticated, currently paired `.mac` is a producer. Runners are sinks. Provider `landUpdate`, vault mirror-back, runner manifests, and `.cloud` peers cannot add authority.
4. `GitCredentialBundle` behavior is unchanged. Its durable clock/content fingerprint and strictly-newest apply remain at `Sources/NucleicCore/Git/GitHubCredentials.swift:96-213,557-695`. In particular, `GitHubCredentialStore.loadToken()` is stored-only (`Sources/NucleicCore/Git/GitHubCredentials.swift:226`), and `GitCredentialBundle.capture(stamped:)` reads that store (`Sources/NucleicCore/Git/GitHubCredentials.swift:616-634`). Do not route project-key work through `gh auth token`, alter the GitHub fallback chain, or make capture persist a CLI-only token. This preserves the `GitHubAuthChain` gotcha.
5. `RunnerCredentialVault.exportPersistedTokens` continues to export only env-backed generic landings (`Sources/NucleicCore/Sync/RunnerCredentialVault.swift:238-250`). Project-key state is never placed in process environment, sandbox seed maps, or credential mirror-back.
6. Every decode, permission, authentication, revision-fork, key-length, or same-generation conflict fails closed. Logging names kind, producer prefix, project UUID, and generation at most; it never logs key bytes, plaintext JSON, ciphertext, or full file contents.
7. Existing protocol fixtures remain byte-identical: the new raw kind and DTO are additive and introduce no default field in an existing payload. Do not regenerate legacy ABI fixtures to accept unrelated drift (`fixtures/protocol-abi/README.md:3-26`; `Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift:200-432`).

## 7. Required implementation behavior by existing seam

The following is the minimum complete call chain; implementing only the vault or only the Linux closure is incomplete:

| Seam | Binding change |
|---|---|
| `CredentialKind`, `SealedCredentialRecord` | Add exact raw kind/DTO; retain raw-kind AAD (`Sources/NucleicProtocol/Sync/RunnerMessages.swift:269-314,489-506` and twin). |
| `CredentialProvider` | Inject read-only bundle; stable manifest/plaintext/freshness/sealing; explicit non-landing/non-clearing (`Sources/NucleicCore/Sync/CredentialProvider.swift:22-80,83-173,221-320,322-419`). |
| `RunnerCredentialVault` | Add special-case request/open/merge/remove/current/digest/read APIs; exclude from generic landings, env export, and mirror-back (`Sources/NucleicCore/Sync/RunnerCredentialVault.swift:88-149,151-250,272-313`). |
| App credential route | Store recipient descriptors, choose `.cloud` for project keys, validate producer kind/ID, react to real merge outcome (`Sources/NucleicCore/AppStore.swift:19869-20188`; `Sources/NucleicCore/AppStore+HydrangeaNode.swift:1085-1191`). |
| Node credential route | Preserve current manifest/provision envelopes and authenticated `from deviceID`; no new message (`Sources/NucleicCore/Node/Client/HydrangeaClientHandlers.swift:13-61,132-149`; `Sources/NucleicCore/Sync/ConnectionHandler.swift:855-870`). |
| Producer runtime | Persist revisioned custody inventory, expose bundle/purge, bind lifecycle notifications (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:109-290`; `Sources/NucleicCore/Hydrangea/HydrangeaService.swift:246-320,1749-1753`, with twins). |
| Runner recovery | Bind Linux `recoverGeneration` to vault, never escrow/generate (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:4-53,272-289`; `Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift:55-124`, with twins). |
| Presence/drain | Probe exact slots, publish immediately after mutation, then request single-flight drain (`Sources/NucleicCore/AppStore.swift:24006-24075`; `Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift:4-32,109-120,169-186`, with Node twin). |
| Startup | Load vault before persistent state/server start so the runtime closure exists on first construction (`Sources/nucleicd/Nucleicd.swift:63-112,135-158`). |
| Build gate | Add Linux only after both portable Linux and Darwin headless E2Es pass (`Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterializationBuildGate.swift:1-7` and Core twin). |

## 8. Acceptance tests

### 8.1 Protocol, merge, and producer tests

Extend `Tests/NucleicCoreTests/ManagedGitSyncTests.swift` after its existing revision/anti-ping-pong cases (`Tests/NucleicCoreTests/ManagedGitSyncTests.swift:18-209`) without enabling its real-Keychain-only trait for project-key tests. Add:

- exact raw kind/AAD sealing and opening; opening under any other kind fails;
- canonical bundle round-trip, stable byte encoding, sorted projects/generations, and rejection of malformed/duplicate/zero/short-key input;
- stable producer revision and outer `updatedAt` across repeated manifest/seal reads; one enrollment/recovery/rotation/revoke event advances exactly once;
- proactive push to every connected paired `.cloud` recipient with a sealing key, while `.mac` receives only Git and phones receive neither;
- per-producer replay/fork rules, distinct-producer entry union, omission-not-delete, higher-generation add, and arrival-order independence;
- atomic same-UUID/generation/different-bytes conflict;
- tombstone suppression/removal and later generation re-enrollment;
- runner descriptor stability, recipient-revision resend, and no descriptor/update ping-pong; and
- provider `landUpdate` plus vault `mirrorBackEnvelope` proving the new kind is non-mirrorable.

Keep the existing Git tests unchanged as regressions for `applyIfNewer`, content fingerprints, and stored-only credential capture (`Tests/NucleicCoreTests/ManagedGitSyncTests.swift:60-168`).

### 8.2 Runner vault tests

Extend the vault suite in `Tests/NucleicCoreTests/CredentialMeshTests.swift:1-124,265-356` (or split a focused `RunnerCredentialVaultTests` file without moving existing cases). Test:

- the exact daemon-home path, `0700` parent and `0600` file after first write and atomic replacement;
- sealed landing, `projectKey` reads for generations 1 and 2, sorted slot enumeration, `currentPlaintext`, and stable digest;
- process restart with a new vault/store instance reading the same file;
- lower/equal/higher producer revisions, multiple producers, duplicate replay, and conflict leaving bytes/revision unchanged;
- per-project revoke removes suppressed key bytes, retains suppression/digests, and does not remove a later key;
- `remove`/`purgeProjectKeys` deletes the file and makes the kind missing;
- absent, corrupt, unsupported-version, and malformed-key files return nil/fail closed and never call or emulate `ensureKey`; an existing widened file/directory is loaded only after owner-only permissions are successfully repaired, otherwise it is rejected;
- the kind is absent from `landings`, `mirrorableKinds`, every exported environment map, and `exportPersistedTokens`; and
- whole-kind tombstone behavior purges rather than pretending to express a per-project revoke.

### 8.3 Presence and provision-redrain test

Add a deterministic node/AppStore test with a parked enrolled project and a newly paired `.cloud` runner. Its Welcome and initial provision drain must leave it clone-only because presence has no exact key. Deliver the sealed bundle through the real credential provision delegate. Assert, in order: durable merge, successful custody read, presence containing exactly `(projectUUID, pin.keyGeneration)`, local fold/cast, and a second drain that now selects the materializer arm. Delivering the same bundle again causes no publication or drain. A tombstone removes the pair before the next drain. Use `HydrangeaNode.publishPresenceNow`/`requestDispatchDrain` rather than a test-only direct mutation (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift:20-32,109-120`).

### 8.4 Linux portable test and Darwin headless vertical slice

There is no current `nucleicd` process E2E under `Tests/`; the closest production headless construction is `NucleicHeadless.makeStore`/`loadPersistentState` (`Sources/NucleicCore/NucleicHeadless.swift:63-195`). Acceptance therefore has two complementary tests, neither of which may be omitted:

1. **Linux compile-time/runtime leg.** Add a standalone `HydrangeaNodeTests` case. It creates the portable `HydrangeaRunnerProjectKeyStore`, lands canonical plaintext, reconstructs the store to prove boot reload, and passes its `keyBytes`/`ProjectKey` adapter to `HydrangeaDurabilityEscrowSeam.makeLive(...runnerRecoverGeneration:)`. Under `#if !canImport(Security)`, assert the actual `#else` seam populates `HydrangeaKeyCustody.key(for:generation:)`, returns nil for missing/corrupt/revoked slots, and never invokes a test `ensureKey` sentinel. `HydrangeaNodeTests` already depends on Node, Mesh, Core, and Protocol (`hydrangea/Package.swift:125-131`), so this tests the production-portable store and Linux binding rather than a mock vault type that does not exist in the standalone package.
2. **Darwin two-AppStore leg.** Extend `HydrangeaMaterializationMacVerticalSliceTests`, whose existing exact-dirty test and two-AppStore loopback fixture are at `Tests/NucleicCoreTests/HydrangeaMaterializationMacVerticalSliceTests.swift:17-180,390-467`. The source is a `.mac` AppStore with a local-only dirty project. The destination is a `.cloud` AppStore built through `NucleicHeadless.makeStore`, with a real `RunnerCredentialVault` and its own support/HOME. Pair over the existing loopback endpoint, deliver the sealed bundle, then stop and release the destination store/node/vault. Recreate all three from the same support/HOME, call `NucleicHeadless.loadPersistentState`, and rejoin before dispatch. Do not share or repopulate the old in-memory escrow helper (`Tests/NucleicCoreTests/HydrangeaNodeLifecycleTestSupport.swift:1560-1599`); explicitly inject the same `.runner(recoverGeneration:)` seam used by Linux so Darwin exercises vault-backed recovery despite `canImport(Security)`. Verify the restarted presence carries the exact pair, the source chooses materialization rather than clone, and the destination checkout is an exact dirty copy—tracked content, untracked files, branch/base, and cleanly isolated session worktree—using the existing assertions (`Tests/NucleicCoreTests/HydrangeaMaterializationMacVerticalSliceTests.swift:84-108`).

The Darwin test proves the full AppStore/credential/dispatch/materialization route; the standalone Linux test proves the compile-time `#else` and portable vault-state recovery that Darwin cannot compile. Together they are the Linux E2E acceptance for this slice. Flip the build gate only after both pass.

## 9. Worker decomposition and ownership

The interface block in §2.4 is frozen after Worker 1. Workers 2 and 3 may then run in parallel; Worker 4 depends on both. Each worker owns only the named declarations/functions and must not tidy adjacent code.

### Worker 1 — protocol DTO and portable state authority

Own:

- `CredentialKind` plus the new `HydrangeaProjectKeyBundle` declarations/canonical codec in both `Sources/NucleicProtocol/Sync/RunnerMessages.swift:269-314` and `hydrangea/Sources/HydrangeaProtocol/Sync/RunnerMessages.swift`;
- new twinned `HydrangeaProjectKeyBundleStore.swift` files in Core, including producer inventory, runner aggregate, merge errors/outcome, file locking/permissions, and no other Hydrangea service code;
- only the `CORE_FILES` tuple insertion in `tools/hydrangea-convergence/check.py:136-157`; and
- focused protocol/Core tests for codec and merge algebra in both test trees where the new test is mapped.

`RunnerMessages.swift` is already a protocol twin (`tools/hydrangea-convergence/check.py:17-89`). The new Core file becomes a twin through `CORE_FILES`. Worker 1 publishes the exact APIs in §2.4 before Workers 2/3 compile against them.

### Worker 2 — monorepo credential producer/routing/vault

Own only:

- `CredentialProvider.init`, `manifest`, `landUpdate`, `heldFreshness`, `clearLocalStore`, `intrinsicStamp`, `sealedEnvelope`, `allKinds`, `plaintext`, and `freshness` in `Sources/NucleicCore/Sync/CredentialProvider.swift:22-419`;
- `RunnerCredentialVault.supportedKinds`, `missingKinds`, the new project special-case landing/read APIs, `remove`, `exportPersistedTokens`, `mirrorableKinds`, `currentPlaintext`, and `digest` in `Sources/NucleicCore/Sync/RunnerCredentialVault.swift:88-313`;
- AppStore's credential-only region from `runnerCredentialVault` through renamed `syncManagedCredentialsToPeers`, including `DeviceCredentialRecord`, `credentialNeed`, provision landing, manifest receipt, revoke guard, shared-kind inventory, and managed-Git forwarding (`Sources/NucleicCore/AppStore.swift:19844-20188`);
- only the credential-delegate methods in `Sources/NucleicCore/AppStore+HydrangeaNode.swift:1085-1191`;
- vault initialization order in `Sources/nucleicd/Nucleicd.swift:96-112`; and
- `ManagedGitSyncTests` and `CredentialMeshTests` cases from §§8.1–8.2.

These files are monorepo-only: the mesh convergence map explicitly ignores `CredentialProvider.swift` and `RunnerCredentialVault.swift` (`tools/hydrangea-convergence/check.py:516-545`). `GitHubCredentials.swift` is actually under `Sources/NucleicCore/Git`, not `Sync`, is also monorepo-only, and is read-only for this worker; its existing capture/freshness behavior is a regression target, not an edit seam (`Sources/NucleicCore/Git/GitHubCredentials.swift:96-226,557-695`).

### Worker 3 — custody/runtime, presence, and redrain

Own only:

- inventory/recovery observers and purge APIs in both `HydrangeaKeyCustody.bindGenerationAware`, `key(for:generation:)`, and plumbing regions (`Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift:55-175` and Core twin);
- producer inventory binding/calls in both `HydrangeaService` custody initialization and `custodyKeyEnsured` regions (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:246-320,1749-1753` and Core twin);
- `HydrangeaDurabilityEscrowSeam`, the two new runtime methods/defaults, and `HydrangeaDurabilityRuntimeFactory.live` in both runtime copies (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:4-53,109-290`; explicit twin mapping at `tools/hydrangea-convergence/check.py:895-903`);
- only `AppStore.hydrangeaNodeForStart`'s escrow construction (`Sources/NucleicCore/AppStore+HydrangeaNode.swift:73-116`), `AppStore.localRunnerPresence` (`Sources/NucleicCore/AppStore.swift:24006-24075`), and a new bundle-landing presence/redrain helper called by Worker 2's credential region; and
- the provision-redrain test plus the standalone Linux recovery test.

Existing `HydrangeaNode.publishPresenceNow`, `requestDispatchDrain`, and `samePresenceContent` already provide the needed ordering and should change only if a test exposes a missing accessibility boundary (`Sources/NucleicCore/Node/Dispatch/HydrangeaNodePresence.swift:4-32,109-120,169-186`, with Node twin).

### Worker 4 — restart E2E, gate, and final convergence

Depends on Workers 1–3. Own:

- only the new/reworked test cases and helpers in `Tests/NucleicCoreTests/HydrangeaMaterializationMacVerticalSliceTests.swift:17-180,390-582` and the minimum persistent headless-fixture additions in `Tests/NucleicCoreTests/HydrangeaNodeLifecycleTestSupport.swift:8-81,1560-1703`;
- both copies of `HydrangeaProjectMaterializationBuildGate.isEnabled` (`Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterializationBuildGate.swift:1-7` and Core twin); and
- final compile/test/convergence fixes only within the prior workers' named regions, returned to that worker if ownership is still concurrent.

Worker 4 may not weaken an assertion, substitute shared in-memory escrow for the runner file, skip the restart, or flip the gate before both E2Es pass.

## 10. Verification commands and gate order

Run heavy Swift builds/tests in a scratch Linux container. The standalone package is the portable Linux authority:

```bash
swift test --package-path hydrangea --filter HydrangeaProjectKey
swift test --package-path hydrangea --filter HydrangeaRunnerProjectKey
swift test --package-path hydrangea --filter HydrangeaDurabilityEscrow
swift test --package-path hydrangea
python3 tools/hydrangea-purity/check.py
python3 tools/hydrangea-convergence/check.py
```

The root package manifest declares `nucleicd` as a Linux runner product (`Package.swift:315-329`) and excludes Apple-only NucleicCore sources on Linux (`Package.swift:560-576,630-674`), but the full monorepo dependency graph currently fails independently at `MCPHTTPTransport`. Do not relabel that known failure as a slice-4 regression or use it instead of the standalone Linux test. Once that blocker is separately cleared, add `swift build --product nucleicd` on Linux as a required CI leg.

Run the Apple-framework/root-package checks with the Darwin toolchain via `host_exec` (or the session's isolated macOS VM when available), never with the Linux Swift toolchain:

```bash
swift test --filter ManagedGitSyncTests
swift test --filter CredentialMeshTests
swift test --filter HydrangeaProjectKey
swift test --filter HydrangeaProvisionRedrain
swift test --filter HydrangeaMaterializationMacVerticalSliceTests
swift build --product nucleicd
swift test
```

Order is mandatory: codec/merge tests; vault tests; Linux recovery test; redrain test with Linux gate still false; Darwin restart vertical slice with an explicitly injected runner seam; full standalone/convergence; narrow root tests; then gate flip; then rerun the Linux recovery/redrain and Darwin vertical slices with advertised capability true. No golden protocol fixture is regenerated.

## 11. Explicitly not in slice 4

Slice 4 does not include:

- Hydrangea full-history capture for ordinary cloned projects; the local-only policy remains (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:234-250` and Core twin);
- any project-content policy/default flip;
- the generation-rotation fleet transaction, parentless reseed, or old-key GC implementation described in §5.2;
- session/project transfer or transfer-claim changes;
- granular remote byte/shard progress or a new progress `HostMsg`; the coarse slice-3 pending phases remain (`SCRATCH-slice3-spec.md:955-965`);
- UI for project-key status beyond the existing capability/presence-derived behavior;
- keys in create-project, dispatch, presence, casts, manifests, diagnostics, or logs;
- remote-erasure guarantees for an offline/untrusted runner; or
- changes to Git credential capture, CLI-token fallback, Managed Git convergence, materialization identity/binding, mutation fencing, or writer-safe retention except the narrowly specified integrations above.

The per-project revoke entry point in this slice is therefore only the post-re-key commit boundary:
it is legal after the deferred fleet transaction has moved every protected shard to its successor
generation, not a substitute for that transaction.

## Summary (under 400 words)

Slice 4 adds one credential kind, `hydrangea-project-key-bundle`, whose plaintext is one canonical, versioned, all-project JSON bundle. A Mac derives it read-only from durability-owned custody inventory. Its per-producer revision and timestamp are durable and stable; the outer sealed record uses that persisted timestamp and the exact kind string as AAD. Only connected, paired `.cloud` runners receive it. Phones never do, and other Macs continue to use iCloud escrow.

The runner opens and atomically merges the bundle into `$HOME/.nucleic/hydrangea-project-keys.json` (`0600` beneath `0700`). Merge is by UUID/generation: additions are monotonic, omission never deletes, equal keys replay idempotently, different bytes for the same slot are a security conflict, and encrypted per-project tombstones suppress lower generations. The file is non-mirrorable and is never exported into environment or token seed maps.

On Linux, the durability escrow seam recovers the exact generation through the vault's internal
custody-recovery closure; aggregate bytes are not a public read API, and the seam never escrows or
generates. Presence enumerates only vault slots that a real custody read opens. A tombstoning
landing validates the complete candidate with `preflightMerge`, closes admission, and durably
suppresses exactly the returned plan before committing that plan, then purges revoked custody,
republishes exact-generation presence, and redrains parked dispatches. Thus a fresh runner stays
clone-only after Welcome and becomes a materializer only after key evidence is visible.

Slice 4 lands multi-generation and revoke mechanics but defers the actual fleet rotation transaction. Rotation requires provisioning generation `n+1`, parentless reseeding of every live stream, durable-head acknowledgement, active-generation commit, and retention proof for old keys; doing only part would be unsafe. Revocation is explicitly local-use suppression and cannot retract learned plaintext.

Acceptance combines portable Linux tests of the real file/merge and `#else` recovery seam with a Darwin two-AppStore headless test that lands the sealed bundle, restarts the runner, reloads the vault, dispatches a local-only dirty project, and verifies an exact materialized checkout. Linux capability is enabled only after both legs pass.

## 11. Fix round 2 contract

The security-review fix round landed the following contract:

1. **C1 — fail-closed custody quarantine.** The landed, approved spelling
   `HydrangeaKeyCustody.suppress(_ slots: [HydrangeaDecryptableProjectKey])` quarantines slots in
   memory before persisting and verifying them. Failure writes a slot-bearing durable unverified
   marker in custody's independent, pre-created control location and
   throws `HydrangeaKeyCustodyError.suppressionPersistFailed(slots:underlying:)`.
   `retrySuppressionPersistence()` re-persists the durable-list/marker/in-memory union and clears
   only that marker. `unresolvedSuppressionSlots()` returns the marker-slot/in-memory union and
   throws when the marker is undecodable. `HydrangeaKeyQuarantineState` has `.none`,
   `.suppressionUnverified`, and `.purgePending`; `quarantineState` and
   `hasUnresolvedSuppression` expose them, with purge pending dominant.
   `quarantineAllProjectKeys()` durably writes and reads back `purgePending`; if that proof cannot
   be established it leaves the in-memory gate set and throws
   `HydrangeaKeyCustodyError.quarantineMarkerNotDurable(underlying:)`. Every project-key read stays
   blocked until verified `purgeAllKeys() throws -> Bool` succeeds and clears the marker.
2. **C2 — two-phase producer export.** Producer inventory export is committed only after a
   successful export, recovery observation is synchronous, and export errors are never swallowed.
3. **C3 — landed producer revisions.** The runner aggregate exposes
   `landedProducerRevisions() -> [String: UInt64]`, reporting each producer device ID's highest
   durably merged revision from the same state used for monotonic merge rejection.
4. **C4 — additive protocol acknowledgement.** Every `HydrangeaProjectKeyBundle` requires
   `producerRevision > 0`, including an empty bundle. `CredentialManifest` adds optional
   `landedProjectKeyRevisions: [String: UInt64]?`; nil is omitted, preserving all v1 ABI fixture
   bytes.
5. **C5 — authenticated pending/acked watermark.** A runner sends a fresh manifest immediately
   after landing a project-key bundle. The Mac's per-authenticated-runner memo is
   `{pending: UInt64?, acked: UInt64?}`. A successful push records `pending(revision)`; only a
   manifest from that authenticated runner with the entry for this Mac's producer device ID at
   least that revision advances `acked`. Every reconnect clears pending and re-pushes unless
   acked; aggregate timestamps and other producers' revisions cannot acknowledge this producer.
   With no pending delivery, a cold acknowledgement is accepted only inside this Mac's actually
   produced revision range; a report ahead of its current local revision is ignored and diagnosed.
   An older report never satisfies a newer pending delivery.
   The existing coalesced managed-credential sync drives exponential retries capped at 30 seconds,
   resetting to two seconds when no delivery or security work remains.
6. **C6 — fail-closed tombstone persistence.** If credential-tombstone persistence fails, the
   project-key slots are still suppressed/quarantined and local project-key material is purged.
   Materialization remains disabled, the error is surfaced, and the coalesced credential retry
   records the tombstone durably before reopening the gate.
7. **C7 — verified whole-store purge.** Whole-kind deletion verifies vault aggregate absence,
   custody aggregate absence, and every generation-qualified custody file. A physical purge
   failure permits leave, reset, or whole-kind revocation to continue only after durable
   `purgePending` write/read-back verification succeeds. If the marker itself is not durable, the
   identity/pairing transition or revocation completion aborts, the process-local gate stays
   closed, a disk/permissions error is surfaced, and the coalesced purge retry remains armed.
   Startup unions slot-bearing marker state with throwing runner-aggregate/producer-inventory
   reconstruction; an unreadable marker or reconstruction failure remains clone-only with no
   decryptable pairs and retries rather than treating failure as empty. The generic vault
   `remove(.hydrangeaProjectKeyBundle)` route is refused; only the verified purge API may delete it.

### Known residuals

- Remote erasure remains cooperative: quarantine and verified local purge cannot retract key bytes
  an offline or hostile runner copied before revocation.

## 12. Fix round 3

The third security-review fix makes quarantine and restart reconstruction one fail-closed
transaction across every live custody instance and the AppStore lifecycle paths that consume it:

1. **Process-wide custody coordination.** All `HydrangeaKeyCustody` instances for the same
   canonical keys/control paths share one recursive coordinator lock, mutation epoch, in-memory
   quarantine, and suppression projection. Every mutation advances the epoch and invalidates all
   registered instance caches before a lifecycle marker can clear; a recovery that crossed an
   epoch change is discarded rather than reintroducing a suppressed key.
2. **Independent verified control state.** Custody prepares and owner-hardens its independent
   `control/` location before lifecycle use. `control/suppression-unverified` is a canonical,
   slot-bearing marker; `unresolvedSuppressionSlots()` returns marker slots unioned with
   not-yet-durable process quarantine and throws rather than mapping an undecodable marker to
   empty. `control/purge-pending` is written, synchronized, and read back. A failed proof leaves
   the process gate set and throws `quarantineMarkerNotDurable(underlying:)`.
3. **Lifecycle commit boundary.** `leaveMesh`, `resetHydrangeaMeshConfig`, and whole-kind
   project-key revocation proceed only after verified deletion or a successfully verified
   purge-pending marker. Marker failure aborts before identity, pairing, roster, or revocation
   bookkeeping changes, surfaces a disk/permissions diagnostic, and arms the coalesced retry.
   A verified marker permits the transition while the runner remains clone-only until a later
   verified purge clears it. Whole-kind revocation closes its tombstone-persistence gate before
   awaiting purge and writes the captured slot identities to monotonic custody suppression before
   awaiting the ledger commit, so a failed ledger write cannot create a capability-open interval
   or let a restored pre-revocation aggregate re-arm the purged keys.
4. **Throwing restart reconstruction.** Runner aggregate tombstone reconstruction and producer
   `revokedKeyGenerations()` now distinguish an absent store (empty) from an unreadable store
   (throw). Startup first calls the explicit suppression-persistence retry so a repaired authority
   is fully revalidated before any unresolved-marker read, then unions suppressed, unresolved,
   AppStore, and durable aggregate/inventory identities. Any marker or reconstruction error retains
   the marker, publishes no decryptable pairs, keeps materialization disabled, surfaces the error,
   and retries.
5. **API and acknowledgement hardening.** Generic `RunnerCredentialVault.remove` refuses the
   project-key kind and directs lifecycle callers to verified purge. A cold manifest
   acknowledgement is bounded by the producer revision this Mac has actually reached; an
   authenticated value ahead of that clock is diagnosed and ignored, while pending-proven
   acknowledgements retain their prior semantics.
6. **Test-process isolation.** The purge fixture's process-global node-dependency override is
   object-identity scoped to its own `AppStore`. Concurrent stores therefore retain their own
   persistence runtime and cannot latch another suite's verifying-defaults/dispatch source to
   failed. The Darwin bundle exercises the purge suites beside `MeshDispatchSyncTests` to keep
   this isolation contractual.

The restart ordering in item 4 is strengthened by fix rounds 4 and 5: every production custody is
constructed startup-latched and durable tombstones are reconstructed on every startup before any
clean-state early return, not only when a custody marker was already present. Only a successful
reconstruction/suppression pass releases that latch. The lifecycle rule in item 3 remains the
identity/pairing rule for leave and reset; its gate close and lease drain apply on Macs as well as
runners, while only the physical runner-vault purge is conditional. An authenticated whole-kind
revocation must still be recorded durably even when cleanup cannot yet complete.

## 13. Fix round 4

The fourth security-review fix closes the live materialization race and makes cleanup intent
independent of custody's own control directory:

1. **Two-layer admission gate.** `HydrangeaNode.materializeProject` consults the dispatch
   delegate's live capability immediately before forwarding. `AppStore.materializeProject` checks
   the same predicate while acquiring a process-local lease. Either refusal uses
   `HydrangeaDispatchRefusalClass.transientPrefix`, so the origin can retry another eligible host.
2. **Synchronous close, bounded lease drain.** Project-key landing, leave, reset, whole-kind
   revocation, and node-owned deletion synchronously close admission and invalidate all leases
   before their first `await`. They publish presence with no materialization capability or key
   pairs, give admitted operations a bounded drain, and only then purge. The materialization engine
   checks its lease before and after every acquisition-journal phase boundary; invalidation aborts
   transiently rather than crossing a key-generation revocation. The close/publish/drain boundary
   is unconditional on runner-vault presence; only physical aggregate deletion is runner-only.
3. **Validated write-ahead tombstone suppression.** After authenticated open, the vault calls
   `HydrangeaRunnerProjectKeyStore.preflightMerge` to validate the complete candidate and obtain the
   exact slots its matching merge will tombstone. A validation or conflict failure suppresses
   nothing. Only a successful plan is durably suppressed before that same plan is committed.
4. **Unconditional startup reconstruction.** Before admission may open, every startup reads durable
   tombstoned slots even when no marker exists. Runners use retained tombstones in their aggregate;
   Macs use producer `revokedKeyGenerations()`. Producer inventory retains export/revocation
   authority while custody suppression independently blocks local reads. Read, decode, or
   suppression failure keeps admission and pair advertisement closed and schedules retry. Every
   production custody starts latched; direct reads and project-key work remain blocked, and only a
   verified full pass releases the latch.
5. **Independent durable cleanup obligation.** GRDB migration
   `v49-project-key-cleanup-obligation` adds the singleton
   `hydrangea_project_key_security_state.material_cleanup_pending`. A whole-store purge sets it
   before touching either key store and clears it only after both vault and custody unlinks have
   returned directory-durable. Its row is a strict singleton: a missing, duplicate, malformed, or
   unconfirmed value throws and leaves startup closed; setting true uses UPSERT plus read-back.
   Startup restores it and retries cleanup even if custody's `purge-pending` marker could
   not be written. An authenticated whole-kind tombstone is always attempted in the durable
   credential-revocation ledger; cleanup failure never leaves the only deletion instruction in
   AppStore memory.

### Accepted residual

- Remote erasure remains cooperative: neither the live gate, durable local suppression, nor a
  verified local purge can retract key bytes copied earlier by an offline or hostile runner.

## 14. Fix round 5

The fifth security-review fix closes the remaining fail-open intervals at the custody, merge, and
metadata boundaries:

1. **Startup latch is the read authority.** Every production AppStore path (cockpit Mac, hostd,
   and nucleicd) and the standalone `.live` seam constructs custody with `startLatched: true`;
   `.none` remains deliberately unlatched for inert/test use, and a recover-only standalone live
   runtime without reconstruction authority fails construction. The node/runtime may exist while
   startup recovery runs, but custody reads and project-key production remain blocked. Startup
   reconstructs runner aggregate tombstones or Mac producer-inventory revocations, unions and
   verifies durable suppression, and releases the latch at exactly one success point. Failure keeps
   the latch and admission closed, advertises no decryptable pairs, surfaces the error, and retries
   the whole pass on the coalesced schedule.
2. **Preflight and merge share one digest-bound plan at a time.** `RunnerCredentialVault` asks
   `HydrangeaRunnerProjectKeyStore.preflightMerge` to perform complete-candidate validation before
   invoking the custody callback. A rejected conflict or malformed candidate has no suppression
   side effect. A successful preflight returns the exact slots suppressed write-ahead, and its
   state digest is required at commit. If the aggregate changed, the vault re-preflights in a
   bounded three-attempt loop, reconciles suppression monotonically to the newest plan, and records
   slots suppressed only by an older plan as unresolved work rather than silently unsuppressing.
3. **Live producer revoke is post-re-key and fail-closed.** Revoking generation `n` is legal only
   after all protected shards have been re-keyed to the successor. AppStore synchronously closes
   admission, publishes the closed card, and drains leases before its single service call. The
   single `HydrangeaService.purgeProjectKeys(projectUUID:throughGeneration:)` call suppresses and
   directory-durably purges the local generation before committing and announcing the
   producer-inventory advance. AppStore reopens only when that call returns; failure remains closed
   and retryable.
4. **Lifecycle close and custody purge are device-independent.** Landing, leave, reset, whole-kind revocation, and
   node-owned deletion always close admission, invalidate leases, publish closed presence, and
   drain—even on a Mac with no `RunnerCredentialVault`. Active custody identities are captured and
   suppressed, and custody cache/files are verified absent on every device. Only deletion of the
   physical runner aggregate is conditional on vault presence.
5. **The v49 obligation is a strict durable singleton.** Setting cleanup pending uses UPSERT and
   read-back. Clearing requires the existing singleton row and also verifies by read-back. Missing,
   duplicate, or malformed state throws, so admission and the startup latch stay closed. The
   obligation clears only after the runner aggregate and custody unlinks both return
   directory-durable. `SecretFile.write(_:to:) throws -> SecretFile.CommitState` returns
   `.committed` only after its rename and parent-directory sync. Its errors distinguish
   `.notCommitted`, `.committedButNotDurable`, and `.notOwnerOnly`; project-key callers treat all
   three as failure, and a committed-but-not-durable result must not trigger deletion of the
   installed destination.
6. **Production materialization always carries a lease.** The request's lease is non-optional and
   every journal boundary checks it directly. Tests that intentionally bypass AppStore admission
   use the explicitly named `unsafeForTesting` request constructor. The vault's aggregate key-byte
   recovery is internal and available only as the closure installed at custody construction.

## 15. Fix round 6

The sixth fix round completes the recovery and reset transaction and versions the previously
fail-open frozen interfaces:

1. **Frozen API v2.** Sections 2.4 and 4.1 are the v2 contract. Merge preflight carries a digest
   token, vault landing exposes the write-ahead suppression hook, generic project-key removal is
   refused, raw aggregate key lookup is internal, and verified purge/remove operations throw.
2. **Explicit authority recovery.** Suppression retry, suppress, per-slot purge, whole-store purge,
   and latch release revalidate the canonical root, physical directory identity, control paths,
   markers, owner/mode/type, and suppression JSON under the coordinator lock. Directory replacement
   latches every old and replacement authority until one of those explicit recovery operations
   succeeds; ordinary reads cannot clear the latch.
3. **Exact retry choreography.** A repaired suppression obstruction is retried before unresolved
   marker reads. Recovery then unions durable suppression, unresolved marker identities, AppStore
   work, and aggregate/inventory tombstones; it suppresses the union, verifies every unlink, and
   removes AppStore work only after absence is proved. A v49 whole-store obligation calls verified
   purge-all directly before ordinary reconstruction.
4. **Device-independent purge.** Admission close, lease drain, v49 persistence, custody and
   producer-inventory identity capture, monotonic suppression, custody purge, and absence
   verification run with or without a runner vault. Only the runner aggregate unlink is
   conditional. Successful revoke recomputes the gate and re-enables leases; failures remain
   clone-only and retryable. A Mac whole-store purge inventories every active, retained, and
   revoked producer generation, including a Keychain-only generation with no custody file.
5. **Reset latch re-arm and channel order.** Reset advances lifecycle authority and explicitly
   re-arms the installed runtime's coordinator-wide startup latch as its first suspension. It then
   fully stops the old node/sync credential channels before purge, mutates identity only after
   deletion/quarantine, reconstructs under the new identity, releases, and starts. Post-reset
   reconstruction returns a success result; only success releases the latch and starts the fresh
   node. Corrupt aggregate/inventory state leaves both direct custody reads and node startup closed.
6. **Durable producer reconciliation.** Producer revoke inventory keeps a parent-synchronized
   `project-key-bundle-inventory-revocation-pending.json` obligation before suppression/purge and
   inventory mutation. Retry repairs a committed-but-not-directory-durable state (including a lost
   rename) before clearing the obligation; export/enrollment/rotation/activation refuse unresolved
   obligations.
7. **Canonical hook and deterministic failure coverage.** Secret-file hook paths and prefixes are
   canonicalized before matching. Custody's internal pre-unlink test hook replaces permission-based
   skips, so surviving-unlink and suppression-plus-unlink failures are deterministic on every gate.

## 16. Fix round 7

Owner decisions (verbatim):

(1) descriptor-bound (openat) key reads binding the identity check to the read are slice-6 hardening, because an actor who can exchange the keys directory as the same uid can already read the key bytes directly; the per-operation identity revalidation stays; (2) cross-process custody/store locking is slice-6 under the single-daemon-per-HOME assumption; (3) typed security-read diagnostics through the optional `key(for:)` API are slice-6.

The landed security contract is:

1. **All-generation producer census.**
   `HydrangeaProjectKeyProducerInventory.heldKeyGenerations()` is identity-only, throwing, and
   returns every generation the inventory knows—active, retained, or revoked. Whole-store cleanup
   unions it with runner aggregate, custody, suppression, unresolved, and AppStore work, durably
   suppresses the complete census before `purgeAllKeys()`, and only then may clear purge-pending or
   v49. A durable whole-kind tombstone repeats the all-generation Mac census at startup, closing
   the Keychain-only recovery gap.
2. **Landing epoch.** Authenticated project-key landing captures a lifecycle admission epoch at
   entry. Leave, reset, whole-kind revocation, and node-owned deletion advance it synchronously
   and hold an explicit lifecycle owner. Landing revalidates immediately before aggregate merge and
   at its post-merge transition; stale/open-transaction work is transiently refused without merge.
   The reusable purge helper takes an explicit reopen decision and cannot reopen a gate owned by an
   enclosing transaction. *Corrected by §17.2 and §17.3:* an admission epoch is necessary but not
   sufficient — landing must also apply whole-kind tombstone freshness before it decrypts, and the
   purge helper must itself be a lifecycle owner rather than only a consumer of the reopen decision.
3. **Distribution epoch.** A second monotonic epoch fences producer export and sealing. Live and
   whole-kind revoke, leave, reset, and node-owned deletion advance it synchronously. Export
   captures the epoch, refuses quarantine/cleanup/tombstone-persistence states, revalidates after
   inventory export, and revalidates immediately before reactive sealing and each proactive
   seal/send. A mismatch sends nothing and arms the coalesced retry.
4. **Reset/leave order.** Reset performs epoch bump → startup-latch re-arm → full old node/sync
   channel stop → lease drain → verified purge/quarantine → identity mutation → reconstruction
   under the new identity → release → start. Leave performs epoch bump → channel stop → lease
   drain → verified purge/quarantine → membership retirement, then releases and restarts any prior
   live node. A push that arrives after purge begins cannot repopulate either transaction.
   *Corrected by §17.1:* placing the verified purge ahead of membership retirement made the purge's
   verdict a precondition for leaving or resetting at all, and the purge answered *absent* custody
   with the same `verificationFailed` it uses for *unreadable* custody. A device with no key
   material at stake could therefore not complete a membership change. Absence with an empty census
   and no prior v49 obligation is now a vacuous success; every state in which material could still
   exist still fails closed. *Further corrected by §17.6:* leave's "channel stop … then restart any
   prior live node" step is withdrawn. With the purge itself a lifecycle owner that advances both
   epochs (§17.3), the stop bought nothing the owner did not already guarantee — and it covered
   less, since a provision queued behind the connection survives a restart while an advanced epoch
   refuses it. Leave now runs epoch bump → lease drain → verified purge/quarantine → membership
   retirement → reconcile → release, on one uninterrupted node generation. Reset keeps the full
   stop/restart: a fresh identity must be minted with the node down.

## 17. Fix round 8

Round 7 introduced the two epochs and the lifecycle-owner set. Round 8 fixes the three ways that
machinery could still be wrong: a transaction that outlived the verb that opened it, a landing that
never consulted the tombstones it was already holding, and a whole-store purge that closed the
materialization gate without owning the landing epoch it was emptying the aggregate under.

### 17.1 Absent custody is not failed verification

`purgeAllProjectKeyMaterial` proves absence. Round 7 made it the first substantive step of both
`leaveMesh` and `resetHydrangeaMeshConfig`, ahead of tombstoning, mirror/cast removal, paired-device
clearing, identity reset, and node restart — correct ordering, because a push that arrives after the
purge begins must not be able to repopulate the transaction. But the purge folded two different
states into one verdict:

* custody is **unreadable** — a real failure; material may exist and cannot be proved gone;
* custody is **absent** — `localHydrangeaKeyCustody()` is nil because there is no node at all, or
  because the installed durability runtime is a protocol-only double with no `hydrangeaService`.

Both threw `verificationFailed`, and the recovery path could not obtain custody either, so
`quarantineProjectKeysAfterPurgeFailure` returned false and the enclosing verb aborted before any of
its membership work. The purge now takes a vacuous-success branch when, and only when, custody is
absent **and** there is no runner aggregate, **and** the census came back empty (so no durability
runtime owns an inventory either), **and** no v49 obligation was already set from an earlier partial
purge. Any state in which material could still exist falls through to the same failure as before.

> **Corrected by §18 (round 9).** As written above, "custody is absent" was inferred from a missing
> durability runtime, and the census that had to "come back empty" was empty *by construction*
> whenever custody was nil — nothing was read from disk. A missing runtime is a fact about this
> process, never about the filesystem, so on a device whose runtime had not been installed yet the
> branch reported vacuous success over `keys/*.key` and a producer inventory that were still on
> disk, and cleared the v49 obligation that would have forced a retry. Round 9 keeps the branch only
> behind a runtime-independent probe that *observes* physical absence; every other no-runtime case
> now censuses, suppresses and purges over the canonical root, or fails closed. Read §18.1 for the
> operative rule.

This is the root cause of four of round 8's regressions, all in the pre-existing
`AppStoreHydrangeaNodeLifecycleTests`, which encode the pre-slice membership contract:

1. `leaveMeshPurgesRemoteArtifactsWhileMeshIsStopped` — no node, so no custody; the purge failed and
   leave returned before removing the session mirror and device casts.
2. `leaveMeshTombstonesAndPurgesWhileMeshIsRunning` — the fixture's protocol-only durability runtime
   has no service; leave aborted before the whole-kind tombstone, the mirror/cast removal, and the
   `pairedDevices` clear.
3. `routesMembershipWrappersThroughTheNode` — the same abort, one layer up: tombstone and purge are
   the node wrappers leave calls *after* the purge verdict. Its remaining two assertions had two
   further causes, §17.6 below: the reconcile counter (the transport bounce retired the client
   generation the assertion samples) and the owner-id handoff (a *second* absent-custody refusal,
   this one in `retryProjectKeyQuarantineAtStartup`).
4. `durabilityLifecycleHasSingleOwnersAndRestartKeepsProducer` — the abort is visible as arithmetic.
   The intended activation sequence is start (act 1) → `restartTransports` (act 2 / deact 1) →
   `stopSyncServer` (deact 2) → `startSyncServer` (act 3) → reset's `node.stop()` (deact 3) →
   reset's `node.start()` (act 4) → final `stopSyncServer()` (deact 4). With reset aborting after
   its `node.stop()`, there is no act 4, the final `stopSyncServer()` runs against an
   already-stopped node, and the count is **3, not 4** — which is exactly what the suite saw. The
   same abort is why the owner id never moved to `runtime.replacementIdentity.hostID`, why the two
   20 s fixture waits timed out with nobody parked on the 10 s sleeper, and why
   `tickOwnerDeviceIDs.last` stayed at the pre-reset identity.

Nothing in that suite was edited. The purge's verdict is the first of the three fixes this abort
needed; §17.6 covers the other two, which the purge fix uncovered rather than caused.

### 17.2 Whole-kind tombstones bind project-key landing

Generic vault landing rejects a record covered by a credential tombstone before it opens the box.
`landProjectKeyBundle` performed no equivalent check, and both authenticated entry points obtained
the current tombstones and then discarded them for the project-key record. After an authenticated
whole-kind tombstone was durably recorded and local material purged, the same paired Mac could send
a covered bundle carrying a generation this runner had never censused, and the aggregate accepted
it — the whole-kind revocation was bypassable by replay.

Round 8 closes it on three surfaces:

* `RunnerCredentialVault.landProjectKeyBundle(_:from:tombstones:beforeMerge:)` applies the same
  `suppresses(recordUpdatedAt:)` freshness rejection as generic landing, **before** the sealed box
  is opened, throwing the public `SuppressedByTombstone`. Nothing covered by a stone is ever
  decrypted, so an unseen generation inside it is never even parsed. `tombstones` defaults to nil so
  the v2 signature stays source compatible.
* Both authenticated verbs thread their tombstones through: the provision arm of
  `receiveCredentialProvision` and the push arm of `landCredentialUpdateIntoVault` pass the same
  list they already pass to `vault.land`, and `AppStore.landProjectKeyBundle` performs a
  side-effect-free synchronous pre-check with it before any custody or merge work begins.
* Tombstone absorption reads the **runner aggregate's** durable revision as well as
  `CredentialProvider` freshness, and the node delegate's revision stamps include it. Absorption
  that saw only the provider's clock could mint a stone older than material the aggregate already
  held, which is how a covered bundle became acceptable again after a restart.

Covered by `HydrangeaProjectKeyPurgeTests.wholeKindTombstoneRefusesCoveredReplaysAfterRestart`:
record the stone, purge, restart, then replay both an authenticated provision and an authenticated
push carrying a previously unseen generation — both refused, aggregate unchanged.

### 17.3 A whole-store purge owns the landing epoch

`purgeAllProjectKeyMaterial` closed the materialization gate but acquired no lifecycle owner and
advanced neither epoch. The gate flag is not what landing admission consults: admission checks the
owner set and the landing epoch. So between the census/suppression and the v49 clear — a window the
coalesced retry worker enters with default reopening while the node is still connected — an
authenticated push or a queued provision could land a fresh slot into the aggregate the purge had
just emptied, and that slot was recoverable.

The purge is now a lifecycle transaction in its own right. It opens one before its first suspension,
so both epochs advance and admission is closed across every suspension inside it; a `defer` releases
it on the throwing paths. The owner is always distinct from any enclosing transaction's, so a purge
nested inside leave, reset, revoke or a node-owned deletion can never reopen the enclosing verb's
gate. The owner is released explicitly just before the reopen decision, and that decision is
conditional on the **complete** owner set being empty — not on this purge's own owner being the last
one released.

Covered by `HydrangeaProjectKeyPurgeTests.purgeInFlightRefusesPushAndProvisionBeforeObligationClears`,
which parks a barrier between the physical purge and the v49 clear and races both an authenticated
push and a provision landing against it: both are refused TRANSIENT and the aggregate stays empty.

### 17.4 One in-flight producer revoke per project

`revokeHydrangeaProjectKeys` records its obligation in `pendingProducerProjectKeyRevocations`
*before* its first suspension, then suspends inside `attemptPendingProducerProjectKeyRevoke` — at
`publishPresenceNow()`, at the lease drain, and at the service purge. The coalesced credential
worker sweeps that same map. So a sweep that ran while a revoke was parked started a **second**
attempt for the revoke already in flight. Both attempts opened a lifecycle transaction; the service
serialized their purges; and the sweep's transaction therefore outlived the direct call. The caller
— the UI, and `HydrangeaProvisionRedrainTests.provisionLandsThenPublishesThenRedrains` — awaited the
revoke, saw it return true, and then had its next seal refused `lifecycle-transaction-open` by a
holder it had no way to name.

`inFlightProducerProjectKeyRevokes` counts attempts per project. The sweep skips a project that is
already in flight: the obligation stays in the map, and the owning attempt either clears it or
reschedules the sweep. The claim is taken before the first suspension and released in the same
`defer` as the transaction. A count rather than a set, so a user-initiated revoke issued while a
sweep attempt is genuinely in flight still clears the flag exactly once.

This is the root cause of the redrain regression. The refused seal was a legitimate provision after
a landed bundle; the production condition was wrong, not the test's expectation.

It is also the best account of the intermittent
`HydrangeaMaterializationMacVerticalSliceTests.headlessRunnerReloadsVaultAfterRestartAndMaterializes`:
its restart leg fails at `#require(await a.store.sealCredentials(…))` — the same assertion form, the
same nil, and the same production condition — and whether the duplicate sweep attempt is parked
across the seal depends on when the coalesced worker's cancel-and-restart timer lands, which is
exactly why one test saw it every run and the other saw it roughly half the time. No live
reproduction was captured to prove the attribution causally: the failure did not recur in three
instrumented isolated runs before the fix, and has now passed seven consecutive runs. §17.5 is the
insurance — if it ever does recur, the refusal names the verb holding the gate instead of presenting
as an empty seal.

### 17.5 Every refusal names its holder

A refused landing is TRANSIENT and the producer retries, so it was invisible: "the bundle never
arrived" and "the bundle was refused while a lifecycle verb held the gate" were the same
observation. And a refusal that did print said only *that* a transaction was open, never *which*.
Diagnosing §17.4 required proving by exhaustion which of eight `beginProjectKeyLifecycleTransaction`
call sites could be the holder.

Round 8 makes that self-diagnosing, with reason codes only — nothing here reads, formats, or
approaches key material:

* `ProjectKeyLifecycleGateOwner` carries the `#function` of the verb that opened it, and every
  refusal log appends `(held by: …)` with the open holders' sites, sorted.
* Landing refusals log through `noteProjectKeyLandingRefusal` at all three admission sites —
  `provision-admission`, `push-admission`, `bundle-admission`.
* The last silent nil in producer export — `withRuntime` returning nil because no durability
  runtime is installed — logs `durability-runtime-unavailable` at `producer-bundle-export` and arms
  the coalesced retry, so "the producer has no bundle" is distinguishable from "the producer was
  fenced off".

`lastProjectKeyDistributionRefusalForTesting` keeps its exact `"<site>:<reason>"` shape, so the
reason code an operator greps for is unchanged.

### 17.6 The membership verbs keep their node generation

Fixing §17.1 let `leaveMesh` and `resetHydrangeaMeshConfig` run to completion, and that exposed two
more places where round 7 had traded a pre-slice contract for a mechanism it no longer needed.

**The second absent-custody refusal.** `retryProjectKeyQuarantineAtStartup` opens with the same
`guard let custody … else { return false }` the purge used to. `resetHydrangeaMeshConfig` gates its
`node.start()` on that return value, so on a device with no Hydrangea service the reset stopped the
node, minted the fresh identity — and then never restarted. The owner provider therefore never took
`replacementIdentity`, the process-lifetime service never reopened, and the whole tail of
`durabilityLifecycleHasSingleOwnersAndRestartKeepsProducer` followed from that one skipped start:
no act 4, no sleeper parked on the 10 s tick, both 20 s waits timing out, and a stale
`tickOwnerDeviceIDs.last`. The reconstruction now treats absent custody the way §17.1 treats it —
there is no key store to revalidate, no suppression marker to retry and no startup latch to release,
so every step is vacuous — while keeping every fail-closed case: a runner aggregate present without
custody is a *broken* pairing of the two rather than an empty device and still refuses, and if the
census, the durable tombstone scan or the v49 bit produces a single slot, the reconstruction demands
custody and refuses without it. `projectKeyQuarantineActive` is then recomputed from the same four
facts as before, with an absent custody contributing `.none`.

**The transport bounce in `leaveMesh`.** Round 7 stopped the node, nulled `syncHost` /
`syncPairedStore` / the client lease, purged, tombstoned through the retained host handle, and
restarted — to guarantee that no authenticated landing or seal survived the old membership. Since
§17.3 that guarantee no longer comes from the transport: `leaveMesh` holds a lifecycle owner across
its whole body and the purge holds a second one while advancing both epochs, so all three landing
entry points refuse at admission and every in-flight seal is refused `distribution-epoch-advanced`.
That is strictly stronger than the bounce, because it also covers a provision already queued behind
the connection — which restarting the transport would have delivered, not dropped. It is what
`leaveMesh` is actually verified on: the barrier test parks the leave between the physical purge and
the v49 clear and pushes an authenticated update *directly at the store*, where no transport state
is in play.

What the bounce did still do was retire the committed client generation half-way through the leave,
and the node-lifecycle suite samples the generation that held the departing roster —
`clientRuntime()` defaults to generation 1. The roster reconcile belongs on that generation anyway:
its dialers are the ones aimed at the peers being forgotten, while the generation a restart commits
begins from an empty roster with nothing to reconcile away. So the leave no longer stops or restarts
the node; it drains, purges, tombstones through the live `syncHost`, retires the projection, removes
mirrors and casts, reconciles, and releases its owner. `resetHydrangeaMeshConfig` keeps its
stop/restart — a fresh identity has to be minted with the node down, and that bounce is the one the
suite's activation arithmetic counts.

## 18. Fix round 9

Round 8 made the whole-store purge able to succeed on a device that holds nothing. Round 9 fixes the
three ways that concession, and the latch it leaned on, could still lose key material: absence
inferred instead of observed, custody that starts unlatched by default, and a durable obligation
written with `try?`.

### 18.1 Physical absence is observed, never inferred

**Rule: a missing durability runtime is a fact about this process and never about the filesystem.**
`localHydrangeaKeyCustody()` returning nil says the node has no `hydrangeaService`; it says nothing
at all about `keys/*.key`, the control directory, or the producer inventory sitting under the
configured root. §17.1's branch read the first as the second, and because the census helpers are all
gated on custody, "the census came back empty" was empty by construction on exactly the devices the
branch then declared clean. A Mac killed before its runtime came up, purged before install, kept its
material *and* had its v49 obligation cleared — the one durable record that would have forced a
retry.

`purgeAllProjectKeyMaterial` now resolves its authority in three explicit steps when
`localHydrangeaKeyCustody()` is nil.

1. **Probe** (`probeProjectKeyMaterialRoot`). Foundation-only, read-only, and run *before* anything
   constructs custody or an inventory — both of those create directories as a side effect, which
   would destroy the distinction being drawn. It calls `attributesOfItem` on each path project-key
   material can occupy under `hydrangeaDurabilityStoreRoot`: `keys/`, `control/`,
   `project-key-bundle-inventory.json`, `project-key-bundle-inventory-revocation-pending.json`. Only
   `NSFileReadNoSuchFileError` on every one of them advances to the backing-volume proof. Any hit
   yields `.present`. Any other error yields `.unprobeable`. An existing but unreadable parent is
   therefore never absence; a missing parent can surface as ENOENT for every child, so §19 adds the
   separate positive mount/identity proof that decides that case.
2. **Fallback authority** (`runtimeIndependentProjectKeyCustody`) on `.present`: a startup-latched
   `HydrangeaKeyCustody` over the *same canonical root* the runtime would use, so it shares the
   process coordinator with any custody installed later. No escrow and no recover closure is
   supplied — it can census, suppress and destroy, and can never recover or re-serve. Latched custody
   is fully capable here: `heldKeySlots()`, `suppressedSlots()`, `unresolvedSuppressionSlots()`,
   `suppress()` and `purgeAllKeys()` are all latch-insensitive, and `quarantineState` reporting
   `.startupLatched` only makes the census more inclusive.
3. **Producer census off disk.** `durableHeldProducerProjectKeySlots()` no longer returns `[]` when
   there is no box, no service or no inventory. It falls through to
   `HydrangeaProjectKeyProducerInventory(root: hydrangeaDurabilityStoreRoot).heldKeyGenerations()`:
   a missing inventory file censuses empty, a corrupt one throws and fails the purge closed.

The census union (`heldKeySlots()` ∪ inventory generations ∪ `suppressedSlots()` ∪
`unresolvedProjectKeySlots` ∪ the runner aggregate) is suppressed durably, then `purgeAllKeys()` runs
verified, and only then is v49 cleared — the same ordering the runtime path already had. The vacuous
branch survives only behind `provedPhysicallyAbsent`, still conjoined with "no runner aggregate" and
"an empty census". `.unprobeable` appends a failure before the obligation
is persisted, so the purge throws, `quarantineProjectKeysAfterPurgeFailure` finds no custody to
quarantine, returns false, and the round-3 decision applies unchanged: **reset and leave abort with
the obligation retained.**

`localHydrangeaKeyCustody()` itself is untouched — it has ~16 callers, one of which is the seam the
byte-frozen `AppStoreHydrangeaNodeLifecycleTests` drives. The probe and the fallback live entirely
inside `purgeAllProjectKeyMaterial`.

### 18.2 Custody starts latched unless a test says otherwise, out loud

`HydrangeaService.init` and `HydrangeaKeyCustody.init` defaulted `startLatched` to `false`. Every
production site already passed `true`, so the default was doing nothing but standing ready to hand a
key to the next caller who forgot — a restart that served a key before startup reconstruction had
read the durable markers back. The default is now `true` in both twins, and the unlatched
construction has a name that says what it is:

```swift
HydrangeaKeyCustody.unsafeUnlatchedForTesting(root:escrow:recover:controlDirectoryURL:)
HydrangeaService.unsafeUnlatchedForTesting(root:git:escrow:recover:ownerDeviceID:…)
```

228 fixture sites across 27 test files (13 monorepo suites, their `hydrangea/` twins, and 5
`NucleicCoreTests` suites) were mechanically substituted; sites that already passed `startLatched`
explicitly were left alone. Production sites keep their explicit `true`.

`HydrangeaDurabilityEscrowSeam.none` keeps `startLatched: false`, verified rather than assumed: the
`.none` sentinel constructs no custody and no service at all, so the flag has nothing to latch. It is
the one place the false value is not a latent hazard.

### 18.3 The lease-drain timeout's obligation is verified

The timeout path wrote its v49 obligation with `try? await
database.setProjectKeyMaterialCleanupPending(true)` and then threw. A failed write left a device that
had *not* purged believing it owed nothing. That write is now verified — persisted, then read back —
and its failure is carried out with the error:

```swift
case materializationLeaseDrainTimedOut(obligationFailure: String?)
```

`quarantineProjectKeysAfterPurgeFailure` does the same on both of its tails: a failed obligation
write appends `Cleanup-obligation error: …` to `lastError` and makes the function return `false`, so
the enclosing leave or reset aborts instead of proceeding past a lost obligation.

### 18.4 Tests

In `Tests/NucleicCoreTests/CredentialMeshTests.swift`, suite `HydrangeaProjectKeyPurgeTests`.
`ProjectKeyRunnerFixture.make` gained `installRuntime: Bool = true` and the fixture gained
`installDurabilityRuntime(at:)`, so a test can run a lifecycle verb with no runtime and *then* bring
one up over the same root as the restart oracle.

* `leavingWithoutARuntimePurgesMaterialFoundOnDisk` — seeds a real `keys/<uuid>.key` and a producer
  inventory entry directly under the configured durability root with no runtime, no node and no live
  custody, leaves the mesh, and proves the key file gone, the v49 obligation clear, and the key
  unreadable through a custody installed afterwards over that same root.
* `resettingWithoutARuntimePurgesMaterialFoundOnDisk` — the same on `resetHydrangeaMeshConfig`, with
  an unprepared node so the reset fails *after* the purge and the ordering is pinned.
* `unprobeableDurabilityRootAbortsTheTransition` — a self-referential symlink at the root makes every
  candidate path resolve through a loop, so the probe errors with something that is not ENOENT. The
  leave aborts, the pairing survives, materialization stays closed, and the obligation stands.
* `leaseDrainTimeoutReportsUnpersistedCleanupObligation` — holds a materialization lease and drops
  `hydrangea_project_key_security_state`, then asserts the thrown
  `.materializationLeaseDrainTimedOut` carries a non-nil `obligationFailure`.

## 19. Fix round 10

Round 9 proved that the four project-key paths returned ENOENT, but ENOENT alone does not say which
volume answered. Hydrangea Copies is relocatable to an external drive and preflight runs only at
launch. If that drive or its mount parent disappears later, every child under the configured root is
ENOENT on the boot volume's namespace even though the disconnected volume may still hold active and
retained generations. Treating those replies as physical absence could clear v49 and let leave or
reset mutate membership/identity before the real key store returns.

Round 10 initially recorded a path-keyed `FileAttributeKey.systemNumber` (`st_dev`) for each usable
Hydrangea root, resolved from the nearest existing ancestor. That was enough to catch a disappeared
mount parent, but **not** to identify stable media: device numbers may be reused after unmount and a
symlink was measured on the boot volume rather than at its target. §20 supersedes that identity and
ownership mechanism. The round-10 probe additionally required:

* the configured root itself, or its immediate configured parent, currently exists as a directory;
* that directory's `st_dev` equals the identity recorded for this exact root at preflight; and
* for an overridden root, that such a preflight record exists at all.

The immediate-parent check is intentional. A renamed/unmounted external-style parent can leave a
higher ancestor with the same `st_dev` in tests (and an empty mount point on another volume in
production); neither proves the configured backing store is online. A legacy/test AppStore that has
no preflight record may prove absence only for a non-overridden root whose Application Support
parent exists and has the boot-data volume identity. Any failed check is `.unprobeable`, retaining
v49 and aborting leave/reset before pairing or identity mutation.

A current mounted-volume proof is strong enough to verify a retry even when v49 was already set: if
all four material paths are absent on that verified volume, there is no hidden custody or inventory
for the prior obligation to protect. Thus restoring the expected parent/volume permits the next
purge to clear v49. `leaveAbortsWhenPreflightedDurabilityVolumeDisappears` and
`resetAbortsWhenPreflightedDurabilityVolumeDisappears` rename an external-style parent away after
preflight, assert the transitions preserve pairing/identity and v49, then restore it and verify a
retry. `freshDefaultDurabilityRootIsStillProvenAbsent` pins the boot-volume no-preflight case.

## 20. Fix round 11

Round 10's `st_dev` proof could accept replacement media. If external volume A was preflighted as
device D, A disappeared, and an empty volume B was mounted at the same path and assigned D, the
four-path ENOENT census passed and v49 was cleared even though A still held the keys. The process-
global path map also allowed a second AppStore for the same configured path to inherit another
instance's launch observation. Finally, `standardizedFileURL` did not follow symlinks, so a
configured symlink was measured against its boot-volume inode instead of its external target.

### 20.1 Stable, instance-owned volume proof

On Darwin, `StorageVolumeIdentity` is the pair `(st_dev, volumeUUID)`. On Linux it is the tuple
`(st_dev, volumeUUID, mountinfo.root, mountinfo.mountPoint)`, using zero-based `fields[3]` and
`fields[4]` (the one-based fourth and fifth fields) from the longest
owning mount. Darwin obtains the stable component from `URLResourceKey.volumeUUIDStringKey`. Linux
resolves that mount's `/dev/...` source and matches it through `/dev/disk/by-uuid`; a mount or
component that cannot be mapped has no stable identity. Other platforms likewise fail closed rather
than substituting a boot-local number.

The resolver canonicalizes the nearest existing ancestor with `resolvingSymlinksInPath()` and then
lexically reattaches every missing leaf with `isDirectory: true`. Resolutions expose a canonical
path comparison with trailing slashes stripped, so the URL is stable when the leaf is created.
Preflight attaches that transient result only for an overridden root to the
`ResolvedStorageLocations` value returned in its `Outcome`; `AppStore` already owns that value.
Nothing is persisted and no process-global path registry remains, so another AppStore cannot inherit
the proof.

### 20.2 Probe rule

Section 21 corrects the absence policy. With no live custody, a default root always opens
runtime-independent custody and inventory and performs a verified purge; `.provenAbsent` is not a
default-root result. An overridden root must exist and its current canonical path, `st_dev`, UUID,
and (on Linux) mount provenance must equal that AppStore's preflight proof before the same verified
purge may open it.

### 20.3 Tests

The preflight tests inject a resolution and prove it is carried only by the returned locations
value, pin identity inequality for a changed UUID or Linux mount provenance, and prove `resolvedURL`
does not change when a missing leaf is created. The purge suite injects replacement identity and a
vanished symlink/volume. Those unprobeable cases proceed only under verified v49, remain latched,
then clear after the expected storage returns and the real census/suppression/purge completes. A
fresh default root pins the non-vacuous verified-purge path.

## 21. Fix round 12

Round 12 fixes the directory-URL regression in round 11 and records the owner decisions that replace
the absence-proof policy where it is not needed.

### 21.1 Canonicalization fix

Missing path components are appended with `isDirectory: true`; every authority comparison uses the
resolution's normalized `standardizedFileURL.path` with trailing slashes stripped. A resolved root
therefore has the same canonical form before and after its leaf directory is created.

### 21.2 Owner decisions

(a) DEFAULT roots (the un-overridden Hydrangea durability root under Application Support on the boot volume) need NO absence proof. When no runtime is installed, `purgeAllProjectKeyMaterial` always constructs the startup-latched runtime-independent custody and a disk-backed producer inventory over the default root (creating `keys/`, `control/` if absent is harmless), runs the census (`heldKeySlots()` ∪ `heldKeyGenerations()` ∪ suppressed ∪ unresolved), suppresses durably, runs verified `purgeAllKeys()`, and clears v49 only after that verified purge. `.provenAbsent` is removed for default roots; a fresh Linux runner without `/dev/disk/by-uuid` therefore gets a verified purge, not `.unprobeable` (this resolves the reviewer's MAJOR M1). If the default root's parent cannot be created or read, that is `.unprobeable`.

(b) OVERRIDDEN roots (user-chosen, possibly removable or bind-mounted) keep the identity proof, extended: Darwin = volume UUID (`volumeUUIDStringKey`) + `st_dev`; Linux = filesystem UUID (via `/dev/disk/by-uuid`, or sysfs/libblkid if you can do it without new dependencies) + `st_dev` + mountinfo provenance (zero-based `fields[3]` for `root` and `fields[4]` for the mount point — the one-based fourth and fifth fields — so a bind mount that vanished and exposed its empty underlying directory is detected as a different provenance). If any component is unavailable, the root is `.unprobeable`. Resolution and comparison use the canonical form from Item 1. When the proof holds and the root exists, construct custody as in (a) and run the verified purge (do not clear on emptiness alone); when it does not hold → `.unprobeable`.

(c) `.unprobeable` for an overridden root no longer aborts leave/reset unconditionally. Apply the round-3/round-5 rule: leave/reset may proceed only after the fail-closed obligation is durably established, which here means the v49 obligation in the GRDB metadata store (boot volume) is written and read-back-verified (and purge-pending is written if the custody control directory is reachable); if that durable write fails, abort. While the obligation stands, startup keeps custody latched and admission closed and retries the purge; when the volume returns with material, the purge censuses, suppresses and destroys it before clearing. Surface a clear error either way. Update the tests that currently assert an unconditional abort (leaveAbortsWhenPreflightedDurabilityVolumeDisappears / reset variant / unprobeableDurabilityRootAbortsTheTransition) to the new rule: transition proceeds, v49 remains set, custody stays latched after restart, restore → verified purge clears. Keep a test proving that a failed durable v49 write still aborts.

(d) ACCEPTED RESIDUAL (slice-6 backlog, record verbatim): a bit-identical block-level clone of an overridden external volume, substituted at the same mount path with a recycled st_dev and the same filesystem UUID, while the original is later re-attached, can lead to the original's key files surviving a purge that verified against the clone. Rationale: the clone carries the same key bytes, so the verified purge destroys that material on the clone; the exposure is the original's copy, which requires the user to have cloned the drive after keys were written and swapped media; slice 6 adds physical device identity (`/dev/disk/by-id` / IORegistry media UUID) to the proof.

## 22. Fix round 13

Round 13 closes the path-alias, same-volume replacement, retry-ordering and landing-admission gaps
left after round 12.

### 22.1 Effective overrides and root incarnations

Preflight classifies the Hydrangea root by comparing its symlink-followed canonical resolution with
a default formed by canonicalizing the trusted data root and appending the remaining components
lexically. A nominal default redirected at its leaf or a parent below that boundary is therefore an
**effective override** even without a settings-document entry. `ResolvedStorageLocations` carries
that classification, fixes the process-lifetime root at the canonical target, and carries the
complete transient volume/mount proof; runtime-independent purge uses
the effective classification, not the explicit settings bit.

Every usable Hydrangea root, default or overridden, also has an owner-only, directory-durable
`control/store-authority` file. Its exact v1 format is
`hydrangea-store-authority-v1:<lowercase UUID>\n`. Preflight reads or creates it with `SecretFile`
and carries the UUID transiently. Migration `v50-project-key-store-authority` added a legacy global
seed; v51 supersedes it with root-keyed authority bindings as specified in §23. Thereafter a missing,
malformed or mismatched root file is `.unprobeable`. The purge checks this binding for live and
runtime-independent custody and may clear v49 only when the root UUID equals the mirror. Thus
renaming root A aside and creating an empty root B at the same pathname and on the same volume can
never discharge A's obligation; restoring A permits the retry to census and destroy its material.
The round-12 bit-identical block-clone residual remains because a block clone also copies this UUID.

The default probe now verifies both enumeration and write access on the parent and any existing
root. An unwritable path is `.unprobeable`; permission tests skip with an explicit reason when the
runner is root and POSIX access checks are not meaningful.

### 22.2 Retry and lifecycle decisions

The coalesced security worker processes `projectKeyMaterialCleanupPending` through the verified
whole-store purge *before* requiring a live runtime custody, then reacquires custody for per-slot
work. A returned volume can therefore clear v49 in a process that still has no installed runtime.

The leave/reset continuation authority is the separately written and read-back-verified v49 row.
Reachable custody still attempts `purge-pending` and reports any marker failure, but that secondary
failure no longer vetoes membership or identity mutation. Failure to verify v49 still aborts.

### 22.3 Landing admission and seam default

Landing capture and every revalidation use one predicate matching distribution: the landing epoch
must be current, no lifecycle owner may exist, quarantine must be clear, v49 must be clear, and
tombstone persistence must be complete. Push and provision are transiently refused without changing
the runner aggregate even after the last lifecycle owner releases while v49 remains set.

`HydrangeaDurabilityEscrowSeam`'s memberwise initializer now defaults `startLatched` to `true` in
both source twins, matching its factories and the custody/service fail-closed defaults. Existing
construction sites remain explicit where they intentionally choose a value.

## 23. Fix round 14

Round 14 closes the parent-symlink default escape, stale-root recovery, relocation-authority, and
late-fallback relatch gaps left after round 13.

### 23.1 Lexical defaults and filesystem-aware equality

The effective-override boundary is the trusted platform-resolved Application Support data root.
Preflight canonicalizes only that directory and appends every computed-default-relative component
lexically. It separately resolves the actual Hydrangea root with symlink following. Any difference,
including a symlink replacing a parent below the boundary, is an effective override and requires
the full transient volume/mount proof plus authority binding. On Darwin, canonical comparison uses
the filesystem's canonical spelling and folds case only when the containing volume reports
case-insensitive names. Linux remains an exact comparison.

### 23.2 Root-keyed authority and relocation protocol

Migration `v51-root-keyed-project-key-store-authority` stores strict rows keyed by canonical root:
authority UUID, nonnegative epoch, and exactly `active` or `retired`, with at most one active root.
The old v50 UUID is only a migration seed. Fresh installation creates `(root, UUID, 0, active)` and
every mutation is read back strictly.

A Hydrangea-root relocation excludes `control/store-authority` from its byte copy. Before the
destination can become active it durably retires `(A, X)`, generates and installs a fresh authority
`Y` at B through `SecretFile`, and records `(B, Y, epoch, active)`. Only after those steps verify may
`storage-locations.json` publish B. Failure rolls the authority transition back, leaves A active,
and leaves B inert. Source deletion remains best-effort; a surviving A stays retired.

Recovery UI fallback has no authority shortcut. If it selects a retired or mirror-unknown root,
that root is cleanup-only and startup keeps custody/admission latched. The root becomes active only
after the normal verified transaction completes census, durable suppression, and physical purge;
reactivation advances the existing root's epoch or creates epoch zero for a previously unknown root.

### 23.3 Awaited probes and startup-latch joins

`purgeAllProjectKeyMaterial` reacquires live custody after every awaited root probe and constructs
runtime-independent fallback custody only if it is still absent. This prevents a runtime installed
and released during the probe from being replaced by a stale fallback decision.

A new custody instance requested with `startLatched: true` does not implicitly re-latch a shared
coordinator that has already completed a release. A coordinator that has never released remains
latched. Only the explicit `rearmStartupLatch()` lifecycle transition can latch an already-released
coordinator again. Both custody source twins and their focused join tests carry this rule.
