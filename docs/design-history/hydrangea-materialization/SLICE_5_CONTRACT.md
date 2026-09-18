# Hydrangea project materialization — slice 5 implementation contract

This is the binding implementation contract for slice 5: all-enrolled project-content capture, migration of origin-dependent project lanes, safe clone fallback, and bounded large-repository behavior. Slices 1–4 are frozen through commit `8bd31773`. Declaration and function names, not line numbers, are the ownership boundaries.

The acceptance invariant is: every admitted full Git worktree produces a bounded, self-contained Hydrangea project-history closure for the configured default branch and the distinct checked-out branch; another exact-key-capable host prefers that closure to cloning; and a repository that cannot safely produce such a closure has only the pre-existing holder path or a credential-free forge clone fallback. No receiver may observe half of a reseeded history/root pair.

Every source or test governed by `tools/hydrangea-convergence/check.py` must be edited with its standalone twin in the same task. The frozen ABI fixtures and all carbon/covalence compatibility literals remain byte-identical.

## 1. Goals, boundaries, and non-goals

### 1.1 Goals

Slice 5 must:

1. Change the shipping default of `HydrangeaService.projectContentPolicy` from `.localOnlyProjects` to `.allEnrolledProjects`. A cloned-from-forge project that passes the existing enrollment/shape gate must take the same segmented project-content path as a local-only project.
2. Make every production nil-session project-history baseline self-contained. Neither the periodic path, `captureProjectForDispatch`, nor `produceBaseHistoryNow` may subtract `refs/remotes/origin/<default>` for an admitted project.
3. Detect old project-history lanes whose reachable base is not a receiver-validated parentless `full` segmented group and replace them with a fresh parentless capture. Migration is paced in the background, unpaced when dispatch or a release fence is waiting, and atomic across the history and root-checkout heads.
4. Populate `ProjectDescriptor.cloneURL` and `HydrangeaManifest.ProjectRef.cloneURL` from the project's forge origin only after one shared publication sanitizer has removed credentials and rejected local paths.
5. Preserve the scorer's strict holder > materializer > cloner tiers while making ordinary cloned projects reach the materializer tier whenever a durable pin and exact key custody exist.
6. Bound one complete default-plus-current history attempt by object, byte, segment, and elapsed-time budgets. A deterministic budget refusal is typed, visible, cached for an unchanged ref fingerprint, and routes non-holders by clone rather than retrying indefinitely.
7. Prove the above on standalone Linux and in the Darwin monorepo, including a real clone-origin Mac-to-Mac vertical slice and synthetic large-history tests.

### 1.2 Frozen boundaries

- The existing project mutation fence and project-before-session lock order remain the only mutation arbitration. This slice may serialize capture attempts inside `HydrangeaService`, but it does not introduce a second fence.
- Project history continues to use the one writer-discriminated nil-session `.history` stream. Branch is manifest content, not a stream-key dimension. The promised order remains configured default first, then the distinct attached checked-out branch.
- `HydrangeaRestore.validateHistorySegments` remains receiver authority for deciding whether a history lane is self-contained. Producer caches and the presence of an origin are not proof.
- Writer-epoch recovery remains slice 1/2's algorithm. A policy-format reseed is not ownership loss and does not itself increment `ownerGeneration`.
- `MeshDispatchScorer` remains the common preview/execution authority. Its tier order and exact-key checks do not change.
- Slice 4's exact-generation custody, startup latch, quarantine, presence, and transient-refusal contracts remain in force.
- Frozen spellings remain unchanged, including `"nucleic.carbon.projectKey"`, `refs/nucleic/carbon/`, `refs/nucleic/hydrangea/`, `"covalenceOriginDeviceID"`, `"carbonOriginDeviceID"`, `"ownerDeviceID"`, `"keyGeneration"`, and `"canReadHydrangeaWriterHeads"`.

### 1.3 Non-goals

This slice does not:

- change session-scoped history capture. `produceSessionHistoryNow` and the session producer may keep their existing origin-safe thin-pack behavior;
- enroll shallow repositories, partial/promisor clones, Git LFS repositories, bare repositories, detached checkouts, or checkouts in an unsafe Git operation. A non-holder can acquire shallow/partial/LFS sources only by a safe clone URL;
- add a wire field, message case, capability, acquisition string, progress frame, or protocol migration;
- change project-key rotation, revocation, escrow format, custody authority, or presence schema;
- change materialization apply, binding, journal, tenancy, retention, eviction, transfer, or worktree-redirty semantics;
- make an encrypted manifest a place to hide credentials. Encrypted `ProjectRef.cloneURL` is still sanitized;
- make `file://`, a bare path, or a local filesystem path a publishable clone fallback;
- regenerate ABI fixtures or rename a carbon/covalence compatibility key.

## 2. Policy flip and first-tick migration

### 2.1 Shipping default

Change only the declaration default:

```swift
public var projectContentPolicy: ProjectContentPolicy = .allEnrolledProjects
```

Keep both enum cases. `.localOnlyProjects` remains an explicit harness/embedding override so the legacy gate can be regression-tested, but no production factory may set it. Under the shipping default, `projectTakesContentPath` returns true for every project that the existing `enrollmentState(for:)` admitted, regardless of `normalizedRemote` or `localOnly`.

The old `produceExcludedProjectHistory`/`produceLegacyProjectHistory` path may remain only behind an explicitly selected `.localOnlyProjects` policy. No shipping-default call from `tickProject`, `captureProjectForDispatch`, or `produceBaseHistoryNow` may reach it for an enrolled cloned project. Session history is outside this rule.

### 2.2 Lane classification

On the first due project tick after upgrade, and again before an immediate dispatch/release capture, classify the exact local `(projectUUID, writerDeviceID, ownerGeneration, keyGeneration)` project lane by strict reads. Implement one internal result with these four meanings:

- `empty`: neither exact project-history head nor exact root-checkout head exists. The first capture is a new paired parentless baseline.
- `ready`: the history head opens and `HydrangeaRestore.validateHistorySegments` proves a chain rooted in a marked parentless `full` group, every later group is `selfContainedDelta`, both promised refs are provable when present, and a same-writer/same-generation/same-key root head opens.
- `needsSelfContainedReseed`: the files are readable and the exact history lane is recognizably legacy/unmarked, has a segmented chain with no reachable parentless `full` root, has only one half of a prior project-content pair, or otherwise fails specifically because the old lane depends on an unrecorded base. This is the migration state.
- `unreadable`: strict heads, manifest opening, shard verification, key access, or structural validation failed in a way that is not a recognized old format. Record the error and fail closed. Corruption is not authority to sever a lane.

`laneCarriesMarkedBase` must no longer collapse `needsSelfContainedReseed` and `unreadable` into the same optimistic `false`. The classifier must use receiver validation and explicit legacy shapes; it must not infer migration merely because `normalizedRemote != nil`.

### 2.3 First tick and pacing

For an upgraded cloned project:

1. `ready` continues with the ordinary self-contained delta/root capture. It does not reseed merely because the policy default changed.
2. `empty` takes the one-project background reseed grant and creates its first paired baseline. If another project owns the grant, it waits unchanged.
3. `needsSelfContainedReseed` takes the same one-project-per-producer-pass rotating grant defined in slice 2. If it does not receive the grant, the pass records the diagnostic and returns **without capturing history or root at all**. It must not extend the old partial lane, run the legacy path, or produce a root that could later pair with it.
4. `unreadable` does not consume the reseed grant and does not mutate either head.

The existing `lastReseededProjectUUID` UUID rotation remains the pacing authority. A failed granted attempt does not let the same UUID monopolize later projects; the cursor advances as today, and the failed project becomes eligible again after wraparound. `captureProjectForDispatch` and `produceBaseHistoryNow` remain unpaced because a caller is waiting, but they use the identical classifier and paired reseed transaction.

The project cadence reports `changed` only after a head transaction commits. Prepared manifests or shards are not a changed capture.

### 2.4 No duplicate capture

`HydrangeaService` must maintain a per-project in-flight capture entry spanning ref resolution, history preparation, root preparation, head commit, branch-index update, and announcements. Periodic production, dispatch capture, and release-fence production that overlap for one UUID join the existing attempt, then re-read the exact heads and perform at most one follow-up attempt if their stricter requirement is still unmet. They never start two concurrent pack pipelines for the same project.

This is serialization, not new authorization. Each entry point retains the reader or writer authority already required by the project mutation fence; the joined task must not escape that authority or acquire the fence in the inverse order. Different projects remain independent, and the replication producer continues to take and release one project's nonblocking reader around one `tickProject` call.

## 3. Self-contained base and reseed transaction

### 3.1 Project-history rule

For every admitted nil-session project capture under `.allEnrolledProjects`:

- a full group enumerates exactly the selected tip with no origin negative;
- the second promised branch may subtract only the first promised tip prepared in the same capture;
- a later delta may subtract only tips proven reachable from the same exact writer/generation/key-generation lane;
- `refs/remotes/origin/<default>`, `lastKnownOriginDefault`, a descriptor remote, and the branch cache alone are forbidden negatives;
- default and distinct attached current branch are both represented before the capture can be materialization-ready.

The prohibition applies to `produceBaseHistory`, including a caller-supplied branch. The `.localOnlyProjects` test override is the only remaining project-scoped legacy exception. Session-scoped `snapshotHistory` is unchanged.

### 3.2 Prepared captures

Refactor the segmented history and root snapshotters so a reseed can be prepared without changing `heads.json`, the branch index, readiness, or `onHeadAdvanced`:

- a history preparation API accepts the ordered promised refs, the lane snapshot, `reseed`, and one shared capture-budget meter. It stores immutable shards/manifests and returns the final candidate history head plus the complete replacement branch-index writer entry;
- the first reseed group is `full` with `parentManifest == nil`; a distinct second ref is a `selfContainedDelta` whose parent is the staged full group's final manifest and whose only cross-ref negative is the staged default tip;
- a root preparation API accepts `forceCheckpoint`. For a reseed, first capture, or incremented writer epoch it must bypass the unchanged fast path, use no prior root manifest/anchor commit as a parent or negative, and return a parentless checkpoint candidate with the old root retained under the existing retention contract;
- preparation never publishes a head. A throw or `.unstable` result leaves both old heads and the history branch index byte-identical. Newly stored unreferenced immutable blobs are ordinary orphan candidates and remain subject to the existing grace/reporting rules.

The existing one-group APIs may remain as wrappers for tests and non-barrier callers, but `HydrangeaService` must use the paired preparation path for `empty`, `needsSelfContainedReseed`, and any newly incremented writer epoch.

The cross-worker preparation seam is exactly:

```swift
extension HydrangeaSnapshotter {
    public struct PreparedProjectHistoryCapture: Sendable, Equatable {
        public let head: HydrangeaHead
        public let groups: [ProjectHistoryGroup]
        public let branchIndexWriter: HydrangeaHistoryBranchIndex.Writer
    }

    public enum PreparedProjectHistoryCaptureOutcome: Sendable, Equatable {
        case unchanged
        case prepared(PreparedProjectHistoryCapture)
    }

    public struct PreparedRootCheckout: Sendable, Equatable {
        public let checkout: RootCheckout
    }

    public enum PreparedRootCheckoutOutcome: Sendable, Equatable {
        case unstable
        case unchanged(RootCheckout)
        case prepared(PreparedRootCheckout)
    }

    package func prepareProjectHistoryCapture(
        project: HydrangeaManifest.ProjectRef,
        repoPath: String,
        refs: [String],
        ownerDeviceID: String,
        ownerGeneration: UInt64,
        keyGeneration: UInt64? = nil,
        reseed: Bool,
        budget: HydrangeaProjectHistoryCaptureBudget
    ) async throws -> PreparedProjectHistoryCaptureOutcome

    package func prepareStableRootCheckout(
        project: HydrangeaManifest.ProjectRef,
        rootPath: String,
        ownerDeviceID: String,
        ownerGeneration: UInt64,
        keyGeneration: UInt64? = nil,
        exact: Bool,
        forceCheckpoint: Bool
    ) async throws -> PreparedRootCheckoutOutcome
}
```

When `reseed == true`, history preparation must never return `.unchanged`. When `forceCheckpoint == true`, root preparation must never return `.unchanged`; it returns `.prepared` with a parentless checkpoint or `.unstable`/throws. The preparation types expose no commit method and no mutable store handle.

### 3.3 Atomic two-head commit

Add one paired transaction to the twinned `HydrangeaShardStore` with this exact signature:

```swift
public func advanceProjectContentHeads(
    history: HydrangeaHead,
    root: HydrangeaHead
) throws
```

Its contract may not vary:

1. Strict-load one project's current writer-head map and retention ledger once.
2. Require exactly one nil-session `.history` head and one nil-session `.worktreeSnapshot` head for the same project, nonempty writer, owner generation, and normalized key generation. Validate both stored-head fields and both monotonic advances before mutating anything.
3. For a reseed/new-epoch commit, require that both opened candidate manifests have `parentManifest == nil`; require the history head's reachable first group to be marked `full` and the root head to carry the recognized checkpoint retention assertion.
4. Fold the root checkpoint's retention assertion first. A crash after the ledger write but before the head-map replacement may over-retain the old root and is safe.
5. Replace both entries in one encoded `heads.json` and one atomic file replacement while preserving every unrelated lane. There is no intermediate durable map containing only one new head.
6. Update in-memory head/retention caches only after the durable writes succeed. Any validation or write failure leaves both old head entries active.

After the paired head commit succeeds, replace `history-branch-index.json`. A crash between those writes is safe because the index is non-authoritative and must rebuild from the exact lane. Then validate the new pin, mark readiness, and invoke `onHeadAdvanced` once for each committed head. `headsSnapshot`, sync-coordinator reads, placement facts, pins, and unsolicited announcements all read the same atomic head map; none needs a shadow exception that could leak one staged head.

This is the two-head barrier: before commit every local and remote reader sees the old pair; after commit every reader sees the new pair. No callback fires while the candidates are merely staged.

### 3.4 Generation and sequence rules

- A policy migration reuses the current writer `ownerGeneration`. Its first staged history and root sequence numbers are each strictly above the corresponding old head, even though both new manifests are parentless.
- A genuinely lost writer lane follows the slice-1/2 recovery algorithm. Only after recovery proves the persisted own lane absent/unrecoverable may `projectWriterGeneration` increment. Both new project heads then start parentless at the new generation; sequence may restart at 1 for each lane.
- An allocated but unpublished generation remains process-sticky. After restart, a persisted generation with no recoverable own lane increments again rather than reusing a tuple that may exist unseen. Skipped generations are valid.
- A corrupt/unreadable local lane is not “lost” and cannot trigger either a reseed or an epoch increment.

### 3.5 Old lanes on peers

The reseed does not rewrite or delete old manifests. A peer that has only the old origin-dependent head continues to report it until it receives the new strictly higher same-writer head pair. It then accepts the new pair by ordinary head monotonicity, never splices an old manifest beneath the parentless replacement, and never treats the old closure as materialization-ready. Old unreachable history becomes ordinary immutable orphan/retention residue and may be reclaimed only by the existing grace, retention, custody, and eviction rules. Slice 5 adds no eager deletion message or special peer purge.

If the new capture fails or exceeds budget, the old pair remains the advertised pair but yields no materialization pin. A clone fallback never upgrades that old lane into a valid shard source.

## 4. Safe clone URL population

### 4.1 One shared sanitizer

Add one pure publication helper beside `ProjectDescriptor.validatedCloneURL` in both copies of `TransferMessages.swift`; the exact declaration is `extension ProjectDescriptor { public static func publishableCloneURL(_ raw: String) -> String? }`. `AppStore.publishableCloneURL` must delegate to it or be removed. `HydrangeaService.projectRef(for:)` uses the same helper.

The helper's allowlist is the slice-3 network transport/host allowlist:

- explicit `https://`, `ssh://`, or `git://` URLs with a syntactically valid nonempty host and nonempty repository path;
- scp-style `[user@]host:path` with a nonempty host and path. The path may be relative or
  absolute: `forge.example:/srv/git/repo.git` is valid scp syntax. `localhost:/...` is not a
  publishable remote.

This is a scheme-and-host-shape allowlist, not a vendor-domain list: self-hosted enterprise forges must work. The result preserves the accepted scheme, host, port, and repository path while:

- removing URL user info, password/token, query, and fragment;
- removing the `user@` prefix from scp syntax;
- rejecting `file://`, bare absolute or relative paths, `~`, Windows drive/UNC paths, hostless URLs, empty paths, control characters, malformed percent escapes, and any spelling the existing clone validator rejects after sanitization.

`validatedCloneURL` may retain its broader explicit-local-call behavior for existing non-publication call sites and tests. No caller may use that broader result as a descriptor, manifest, dispatch, presence, diagnostic, or log value.

### 4.2 Source of truth and absence

The source of truth is exactly `git remote get-url origin` in the project's registered root. The raw answer exists only as a short-lived local value. Populate both:

- `ProjectDescriptor.cloneURL` in `AppStore.projectDescriptors()`; and
- `HydrangeaManifest.ProjectRef.cloneURL` in `HydrangeaService.projectRef(for:)`.

The value is nil when origin is absent, the command fails, the URL is local/file based, its network shape is invalid, or sanitization leaves no usable host/path. `normalizedRemote` remains an identity fingerprint and is never reconstructed into a clone URL.

`hydrangeaChatDispatch`, `WireHydrangeaMaterializeSource.fallbackCloneURL`, clone acquisition, presence, cached descriptors, manifests, diagnostics, and logs must use the sanitized value. In particular, the current dispatch construction must stop calling the raw `projectCloneURL` result. The receiver resolves its own credentials; a sender never exports credentials to make the fallback work.

Invalidate both the AppStore descriptor cache and Hydrangea service project-ref cache when an origin is added, removed, renamed, or set, after GitHub publication creates/changes the origin, and when a project is removed/re-added. An external out-of-process remote edit is picked up on the next explicit project-activity/descriptor refresh; no stale URL is routing authority indefinitely.

## 5. Dispatch preference and fallback matrix

The production scorer already implements the required tier order. Slice 5 changes the inputs and tests, not the order:

1. `holder`: exact descriptor match, exact applied-pin proof, and custody for every normalized pinned generation;
2. `materialize`: a completed durable pin, strict nonconflicting identity, both Welcome and presence materialization bits, projection readiness, and exact key custody;
3. `clone`: a nonempty sanitized clone URL and `canCreateProjects`.

Within each tier, existing load/Mac/host-ID ordering and sticky timeout semantics remain unchanged. A cloner never outranks an eligible materializer merely because the source project has an origin.

| Source/project state | Candidate state | Holder | Materialize | Clone/final result |
|---|---|---:|---:|---|
| Enrolled, self-contained durable pin, destination has exact applied proof and exact keys | Exact holder | yes, tier 0 | not reached | not reached |
| Enrolled, self-contained durable pin, destination can decrypt and advertises both materialization bits | Non-holder | no | yes, tier 1 | remains tier-2 fallback |
| Enrolled, self-contained durable pin, destination lacks either pinned key generation | Non-holder or untrusted holder | no | no | clone if a sanitized URL and `canCreateProjects` exist; otherwise `noDecryptingHost` |
| Enrolled, no durable pin yet or old partial lane awaiting reseed | Non-holder | no | no | clone if possible; otherwise `noDurableProjectState` |
| Enrolled, unchanged ref fingerprint is over capture budget | Non-holder | no | no | clone if possible; otherwise `captureBudgetExceeded` |
| Unenrolled because shallow, partial/promisor, or LFS | Candidate already has the project | the existing legacy holder route may start there; it acquires nothing | never | not reached when holder wins |
| Unenrolled because shallow, partial/promisor, or LFS | Non-holder | no | never | clone is the only acquisition path; without a sanitized URL use `unenrolledWithoutClone` |
| Any source with pin and clone URL | Both materializer and cloner available | holder first if proven | materializer before every cloner | clone only after higher tiers are exhausted |
| Any clone fallback | Destination cannot clone or URL is absent/rejected | only a valid higher tier | only with exact decryption | unavailable; never send a raw/local URL |

“Clone-only” in this contract means the only **acquisition** path for a non-holder. It does not evict or ignore a destination that already holds the repository and satisfies the scorer's holder proof. A budget refusal clears any cached materialization pin for the changed ref fingerprint so a stale pin cannot keep the materializer tier alive.

`HydrangeaPlacementFacts` remains the join of live Welcome capability and exact applied-holder proofs. Tests must prove that a cloned enrolled project now produces `hasDurableHeads`/a pin and reaches tier 1; the mere presence of an origin or encrypted shards still does not create either fact.

## 6. Capture budget, degradation, and diagnostics

### 6.1 Configurable budget and shipping limits

Add the following public vocabulary in the twinned snapshotter file. `HydrangeaService` and `unsafeUnlatchedForTesting` append `projectHistoryCaptureBudget: HydrangeaProjectHistoryCaptureBudget = .standard` to their initializer parameters and pass it to `HydrangeaSnapshotter`. Snapshot the value at attempt start. Slice 5 adds no environment variable or settings UI.

```swift
public enum HydrangeaProjectHistoryBudgetDimension: String, Sendable, Equatable {
    case objectCount
    case expandedObjectBytes
    case singleObjectBytes
    case ciphertextBytes
    case segmentCount
    case elapsedSeconds
}

public struct HydrangeaProjectHistoryCaptureBudget: Sendable, Equatable {
    public let maxUniqueObjects: UInt64
    public let maxExpandedObjectBytes: UInt64
    public let maxSingleObjectBytes: UInt64
    public let maxCiphertextBytes: UInt64
    public let maxSegments: UInt32
    public let maxElapsedSeconds: UInt64

    public init(
        maxUniqueObjects: UInt64,
        maxExpandedObjectBytes: UInt64,
        maxSingleObjectBytes: UInt64,
        maxCiphertextBytes: UInt64,
        maxSegments: UInt32,
        maxElapsedSeconds: UInt64
    )

    public static let standard: HydrangeaProjectHistoryCaptureBudget
}
```

The owner-approved production value of `.standard` is exactly:

```text
maxUniqueObjects           2,000,000
maxExpandedObjectBytes     8,589,934,592 bytes (8 GiB)
maxSingleObjectBytes         268,435,456 bytes (256 MiB)
maxCiphertextBytes         2,147,483,648 bytes (2 GiB)
maxSegments                          512
maxElapsedSeconds                    900
```

```swift
public static let standard = HydrangeaProjectHistoryCaptureBudget(
    maxUniqueObjects: 2_000_000,
    maxExpandedObjectBytes: 8_589_934_592,
    maxSingleObjectBytes: 268_435_456,
    maxCiphertextBytes: 2_147_483_648,
    maxSegments: 512,
    maxElapsedSeconds: 900
)
```

The meter is shared by the ordered default-plus-current history attempt, not reset per branch, batch, retry, or segment. Objects excluded because the staged default tip proves them are not counted again. Checked addition is mandatory; overflow is a refusal, never a wrapped allowance. The existing 100,000-object external-merge run is a memory bound, not a capture budget, and remains independent.

### 6.2 Enforcement

- Count unique enumerated objects and Git-reported expanded sizes while consuming the normalized object stream. Stop at the first value over its limit; `observedAtLeast` reports the checked value that crossed it.
- Reject an individual object's reported expanded size before packing when it exceeds `maxSingleObjectBytes`.
- Count every prepared segment and its ciphertext bytes across both promised refs. A direct-link-required singleton still consumes one segment and all its ciphertext bytes.
- Use a monotonic history-attempt deadline covering ordered ref resolution, enumeration, external merge, `cat-file`, packing, sharding, and history-manifest preparation. Every Git invocation receives no more than the remaining time; an outer deadline cancels a streaming/idle-bounded child and waits for its process group and pumps to exit. Root preparation and the local atomic head-map write retain their existing independent I/O failure behavior; the 900-second product budget bounds the potentially unbounded whole-history work.
- Enforce every budget before paired head commit and before branch-index replacement. An object/size refusal should precede pack storage; a packed/ciphertext/segment refusal may leave immutable orphan bytes, but never a manifest head, cache entry, readiness bit, or announcement.
- A failed or exceeded capture leaves old history/root heads and branch-index bytes identical. It never falls back to the old origin-negative producer.

### 6.3 Typed failure and retry suppression

The error cases are exactly:

```swift
// HydrangeaProjectHistoryError
case captureBudgetExceeded(
    dimension: HydrangeaProjectHistoryBudgetDimension,
    limit: UInt64,
    observedAtLeast: UInt64
)

// HydrangeaProjectCaptureError.Ineligibility
case historyCaptureBudgetExceeded(
    dimension: HydrangeaProjectHistoryBudgetDimension,
    limit: UInt64,
    observedAtLeast: UInt64
)
```

The service maps only that typed producer error to the typed ineligibility; I/O, corruption, key, and Git failures remain their own errors.

Keep a per-launch budget-refusal memo keyed by project UUID, the budget values, and the ordered promised `(fullRef, tipSHA)` pairs. A periodic tick or dispatch with the same fingerprint returns the same typed refusal after only the cheap ref probes. A changed tip, changed promised branch set, or changed budget invalidates the memo. The `.elapsedSeconds` dimension is the exception: it is never memoized and is retried on the next attempt, because a faster attempt or host may succeed. Restart may retry once. Periodic cadence records a no-op/backoff, so an over-budget project cannot spin hot.

### 6.4 User and diagnostic surface

Add local-only `MeshDispatchUnavailableReason.captureBudgetExceeded` and handle every exhaustive switch in `AppStore` and `NewChatComposer`. It is not encoded on the wire and does not change ABI fixtures.

- With a usable clone fallback, preview/execution show the existing cloner route; diagnostics record that sharding was ineligible and cloning was selected.
- Without a clone fallback, the composer copy is: **“This project’s Git history is too large to shard safely, and it has no publishable origin to clone.”**
- The service diagnostic is stable and credential-free: `project history exceeds <dimension> capture budget (limit <limit>, observed at least <observedAtLeast>); clone fallback required`.

Do not include repository paths, URLs, branch tips, object IDs, project keys, or credentials in this diagnostic. A budget refusal is deterministic source ineligibility, not a receiver `TRANSIENT` refusal.

## 7. Slice-4 security invariants this slice must preserve

1. **Project keys.** Raw keys remain only in custody/crypto paths. Clone URLs, descriptors, budget errors, presence, and logs contain no key bytes. A pin/materializer/holder requires custody for the exact normalized generations on both pinned heads; UUID-only custody is insufficient.
2. **Custody startup latch and presence.** A host advertises `(projectUUID, generation)` only after a real `HydrangeaKeyCustody.key(for:generation:)` read succeeds. Holding ciphertext, receiving a bundle, seeing a staged manifest, or preparing a head pair is not presence authority.
3. **Project mutation fence.** Every capture/reseed remains within the existing project reader/writer contract and project-before-session order. The new per-project single-flight and paired store transaction are not alternative locks. Materialization/integration writers exclude capture for the entire prepare-and-commit interval.
4. **Atomic visibility.** Prepared heads are absent from `writerHeads`, `headsSnapshot`, fetch replies, unsolicited head events, readiness, pins, and placement facts. Only the atomic two-head commit makes them visible.
5. **Fail-closed old state.** Unreadable heads, manifests, retention ledger, branch index reconstruction, custody, or shards do not authorize a parentless replacement. Recognized old partial format and corruption are separate classifier results.
6. **`TRANSIENT`.** Receiver-side live gates from slice 4 retain their exact `TRANSIENT: ...` refusals and retry semantics, with no persistence mutation before refusal. Budget exhaustion is a typed source ineligibility and must not borrow that prefix. Ambiguous network timeouts remain sticky to the selected host.
7. **Quarantine, generation conflict, and tombstones.** Same-generation conflicting content still quarantines/fails closed; this slice does not weaken key-bundle fork detection, revocation thresholds, stale suppression, or exact-generation lookup.
8. **Lifecycle and presence privacy.** No raw key, raw origin URL, local path, full project inventory, or staged-head fact is added to presence. Existing holding-ledger, tenancy, cap, eviction, and materialization-journal owners remain authoritative.
9. **No implicit rotation.** A self-containment reseed is not a key rotation or rekey transaction. It uses the lane's active key generation and does not discard any generation still referenced by current or retained content.

## 8. Required tests and platform placement

### 8.1 Paired portable suites

Every case below is added to both mapped copies in the same edit.

`HydrangeaServiceTests`:

- `aClonedProjectUsesAllEnrolledContentByDefault`: replace the old shipping-policy expectation; prove the first cloned-project capture is segmented, origin-independent, and includes default then distinct current branch.
- `anExplicitLocalOnlyPolicyRetainsTheLegacyOverride`: preserve one test-only compatibility proof without making it production behavior.
- `anOldOriginNegatedLaneWaitsForItsPacedParentlessReseedWithoutExtension`: when another UUID owns the grant, both heads and the branch index remain byte-identical.
- `theFirstTickReseedsOneOldClonedLaneAndPublishesACompletePair`: one grant, both parentless heads, all promised refs, same epoch, sequences above the old heads.
- `aPolicyReseedDoesNotIncrementTheWriterEpoch` and `aLostWriterEpochPublishesTwoParentlessHeadsBeforeEitherAnnouncement`.
- `periodicDispatchAndReleaseCaptureJoinOneProjectSingleFlight`: instrument Git packing and prove one pipeline, no deadlock, and at most one stricter follow-up.
- `anUnreadableLaneIsNotReseededOrEpochBumped`.
- `anUnchangedBudgetRefusalUsesTheRefFingerprintAndBacksOff`.
- `aClonedProjectRefCarriesOnlyASanitizedForgeURL` and absence for no origin/file/local/malformed origin.

`HydrangeaSnapshotRestoreTests`:

- `historyCaptureStopsAtTheConfiguredObjectBudgetBeforePublishing`;
- `historyCaptureStopsAtTheConfiguredExpandedAndSingleObjectBudgets`;
- `historyCaptureNeverPreparesMoreThanTheConfiguredSegmentBudget`;
- `ciphertextBudgetIsAggregateAcrossDefaultAndCurrentBranches`;
- `elapsedBudgetCancelsTheGitProcessGroupAndAllStreamingPumps`;
- `aPreparedFullGroupAndCurrentBranchDeltaApplyIntoAnEmptyRepository`;
- extend `producerMemoryDoesNotScaleWithHistorySize` and `restoreMemoryDoesNotScaleWithHistorySize` with at least a 4× synthetic history-size ratio while the asserted peak buffer/run count remains constant. Use existing instrumentation, not flaky process RSS thresholds;
- retain corrupt/missing/reordered segment and direct-link singleton coverage.

`HydrangeaShardStoreTests`:

- `projectContentHeadPairCommitsInOneHeadMapReplacement`;
- `aStaleOrInvalidSecondHeadLeavesBothOldHeadsByteIdentical`;
- `aFailureAfterRetentionWriteCanOnlyOverRetainAndPublishesNeitherHead`;
- concurrent `writerHeads`/`headsSnapshot` observations see only the old pair or new pair, never one of each.

`HydrangeaWireTests`:

- `publishableForgeCloneURLsStripEveryCredentialSurface` for URL and scp syntax;
- `publishableForgeCloneURLsRejectFileAndLocalPaths`;
- enterprise hosts, ports, and the three allowed explicit schemes survive;
- legacy `validatedCloneURL` behavior remains pinned where it is intentionally broader.

`MeshDispatchScorerTests`:

- `aClonedEnrolledProjectPrefersMaterializationToClone`;
- `anExactAppliedHolderStillBeatsMaterialization`;
- `aNonDecryptingCandidateFallsBackToClone`;
- `aPinlessOverBudgetOrUnenrolledProjectNeverMaterializes`;
- no safe URL means no clone candidate;
- `.holderOnly` rebalance never materializes or clones.

These tests run in the standalone `hydrangea` package on Linux. `HydrangeaRestore`'s streaming `index-pack` test must use data larger than the pipe window and assert bounded buffering while stderr is active.

### 8.2 Darwin monorepo suites

`AppStoreMeshDispatchOfferTests` must cover:

- a clone-origin project with a cached durable pin previews `.materializer` even when a lighter cloner exists;
- exact applied holder > materializer > cloner parity with the scorer;
- absent exact key falls back to `.cloner` when the safe URL exists and reports `.noDecryptingHost` when it does not;
- budget exceeded plus a safe URL previews `.cloner`; budget exceeded without one reports `.captureBudgetExceeded`;
- the obsolete “remote implies `projectContentPolicyExcluded`” heuristic is gone.

`AppStoreMeshDispatchPendingTests` and `HydrangeaDispatchConstructionTests` must prove the typed budget refusal clears a stale changed-tip pin, parks only when no clone path exists, and every dispatch/materialize fallback carries the sanitized descriptor URL rather than the raw origin.

`HydrangeaDispatchConstructionTests.startChatOnRequestingDeviceSanitizesOrRefusesTheOrigin`
must prove the requester-targeted create request strips every user/secret and refuses a local-path
origin without sending a request.

The clone-fixture regression roster also includes
`HydrangeaProvisionRedrainTests.provisionLandsThenPublishesThenRedrains`,
`AppStoreHydrangeaNodeLifecycleTests.routesDispatchAndCorrelationThroughTheNode`,
`AppStoreHydrangeaNodeLifecycleTests.anUnreadyPeerIsNeverADispatchDestination`, and
`AppStoreProjectMaterializationTests.aTransientReceiverRefusalIsReAttemptedByTheNodeAndLands`.
Those routing-only cases use `https://example.invalid/...` origins and assert the create request at
the clone-attempt boundary. `HydrangeaMaterializationMacVerticalSliceTests.nondecryptingDestinationFallsBackToClone`
keeps the real end-to-end clone arm by injecting a local bare source only inside the loopback
receiver fixture.

`NewChatComposerHoldoverTests` pins the new budget copy and all existing reason copy.

`HydrangeaMaterializationMacVerticalSliceTests` adds one clone-origin scenario: Mac A has a normal forge origin plus staged, unstaged, deleted, renamed, mode/symlink, and untracked changes; A captures a full self-contained default-plus-current pin; an exact-key-capable Mac B ranks as materializer and reproduces the checkout without invoking clone/fetch/remote access. Add companion cases where B cannot decrypt and therefore clones, an over-budget source clones without hanging, and shallow/partial/LFS sources never advertise a pin and use clone only.

Run `ProtocolABIFixtureTests`, `HydrangeaProjectMaterializationTests`, and `HydrangeaDispatchSeamTests` as regressions even when no case is added. Existing fixture bytes must not change.

### 8.3 The monorepo-only blind spot

The standalone package does not compile `Sources/NucleicCore/AppStore.swift`, `Sources/NucleicApp/NewChatComposer.swift`, or their `NucleicCoreTests`/`NucleicAppTests`. A successful Linux build and test therefore cannot validate exhaustive reason switches, descriptor-cache invalidation, dispatch construction, or the Mac vertical slice. Plain Darwin `swift build` also does not compile every test target. The mandatory Darwin preflight is `swift build --build-tests`; its complete log must be searched for `error:` and `fatal error:` before any filtered test result is accepted.

## 9. Worker dispatch map and convergence ownership

Use the following copy-paste scopes. They are intentionally file-disjoint. A worker may read anything, but may edit only the listed paths and only the named regions. Every mapped file and its standalone twin belong to the same worker.

### Worker 1 — staged capture, budget, and atomic head pair

#### Editable paths and owned regions

- `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift`
- `hydrangea/Sources/HydrangeaCore/HydrangeaSnapshotter.swift`
  - Own only `HydrangeaProjectHistoryBudgetDimension`, `HydrangeaProjectHistoryCaptureBudget`, `HydrangeaProjectHistoryError.captureBudgetExceeded`, the prepared-capture DTO/outcome declarations, `prepareProjectHistoryCapture`, `prepareStableRootCheckout`, segmented-history budget metering/deadline/cancellation, root `forceCheckpoint`, and the existing one-group/root wrappers needed to delegate to those implementations.
- `Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift`
- `hydrangea/Sources/HydrangeaCore/HydrangeaShardStore.swift`
  - Own only `advanceProjectContentHeads(history:root:)` and private validation/retention/atomic-head-map helpers used exclusively by that transaction. Do not change unrelated head, eviction, GC, custody, or serving behavior.
- `Tests/NucleicHydrangeaTests/HydrangeaSnapshotRestoreTests.swift`
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaSnapshotRestoreTests.swift`
  - Own only the §8.1 budget, parentless prepared-history, cancellation, producer-memory, and streaming-restore-memory cases.
- `Tests/NucleicHydrangeaTests/HydrangeaShardStoreTests.swift`
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaShardStoreTests.swift`
  - Own only the §8.1 paired-head atomicity, stale/invalid second-head, retention-write failure, and concurrent old-pair/new-pair visibility cases.

#### API Worker 1 must land

Worker 2 consumes all of these exact declarations from §3.2, §3.3, and §6:

```swift
public enum HydrangeaProjectHistoryBudgetDimension: String, Sendable, Equatable {
    case objectCount
    case expandedObjectBytes
    case singleObjectBytes
    case ciphertextBytes
    case segmentCount
    case elapsedSeconds
}

public struct HydrangeaProjectHistoryCaptureBudget: Sendable, Equatable {
    public let maxUniqueObjects: UInt64
    public let maxExpandedObjectBytes: UInt64
    public let maxSingleObjectBytes: UInt64
    public let maxCiphertextBytes: UInt64
    public let maxSegments: UInt32
    public let maxElapsedSeconds: UInt64
    public init(
        maxUniqueObjects: UInt64,
        maxExpandedObjectBytes: UInt64,
        maxSingleObjectBytes: UInt64,
        maxCiphertextBytes: UInt64,
        maxSegments: UInt32,
        maxElapsedSeconds: UInt64
    )
    public static let standard: HydrangeaProjectHistoryCaptureBudget
}

// HydrangeaProjectHistoryError
case captureBudgetExceeded(
    dimension: HydrangeaProjectHistoryBudgetDimension,
    limit: UInt64,
    observedAtLeast: UInt64
)

extension HydrangeaSnapshotter {
    public struct PreparedProjectHistoryCapture: Sendable, Equatable {
        public let head: HydrangeaHead
        public let groups: [ProjectHistoryGroup]
        public let branchIndexWriter: HydrangeaHistoryBranchIndex.Writer
    }
    public enum PreparedProjectHistoryCaptureOutcome: Sendable, Equatable {
        case unchanged
        case prepared(PreparedProjectHistoryCapture)
    }
    public struct PreparedRootCheckout: Sendable, Equatable {
        public let checkout: RootCheckout
    }
    public enum PreparedRootCheckoutOutcome: Sendable, Equatable {
        case unstable
        case unchanged(RootCheckout)
        case prepared(PreparedRootCheckout)
    }
    package func prepareProjectHistoryCapture(
        project: HydrangeaManifest.ProjectRef,
        repoPath: String,
        refs: [String],
        ownerDeviceID: String,
        ownerGeneration: UInt64,
        keyGeneration: UInt64? = nil,
        reseed: Bool,
        budget: HydrangeaProjectHistoryCaptureBudget
    ) async throws -> PreparedProjectHistoryCaptureOutcome
    package func prepareStableRootCheckout(
        project: HydrangeaManifest.ProjectRef,
        rootPath: String,
        ownerDeviceID: String,
        ownerGeneration: UInt64,
        keyGeneration: UInt64? = nil,
        exact: Bool,
        forceCheckpoint: Bool
    ) async throws -> PreparedRootCheckoutOutcome
}

// HydrangeaShardStore actor API
public func advanceProjectContentHeads(
    history: HydrangeaHead,
    root: HydrangeaHead
) throws
```

`.standard` is the owner-approved production value from §6.1. Worker 1 does not add a second policy spelling or alternate initializer.

#### Worker 1 tests

- Suites/files: `HydrangeaSnapshotRestoreTests` in both paths above; `HydrangeaShardStoreTests` in both paths above.
- Cases: `historyCaptureStopsAtTheConfiguredObjectBudgetBeforePublishing`, `historyCaptureStopsAtTheConfiguredExpandedAndSingleObjectBudgets`, `historyCaptureNeverPreparesMoreThanTheConfiguredSegmentBudget`, `ciphertextBudgetIsAggregateAcrossDefaultAndCurrentBranches`, `elapsedBudgetCancelsTheGitProcessGroupAndAllStreamingPumps`, `aPreparedFullGroupAndCurrentBranchDeltaApplyIntoAnEmptyRepository`, the extended producer/restore memory cases, `projectContentHeadPairCommitsInOneHeadMapReplacement`, `aStaleOrInvalidSecondHeadLeavesBothOldHeadsByteIdentical`, `aFailureAfterRetentionWriteCanOnlyOverRetainAndPublishesNeitherHead`, and the concurrent old-pair/new-pair visibility case.

#### Worker 1 gates

Run in a scratch Linux container after both Wave-1 workers have finished editing:

```bash
swift build --package-path hydrangea --scratch-path /tmp/nucleic-slice5-worker1
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice5-worker1 --filter HydrangeaShardStoreTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice5-worker1 --filter HydrangeaSnapshotRestoreTests
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
git --no-optional-locks diff --check
```

Worker 1 does not edit service policy, URL handling, AppStore, scorer, UI, node routing, or docs.

### Worker 2 — service rollout and safe publication URL

#### Editable paths and owned regions

- `Sources/NucleicCore/Hydrangea/HydrangeaService.swift`
- `hydrangea/Sources/HydrangeaCore/HydrangeaService.swift`
  - Own only the `.allEnrolledProjects` default, initializer budget parameter/plumbing, `HydrangeaProjectCaptureError.Ineligibility.historyCaptureBudgetExceeded`, the four-state exact-lane classifier, reseed pacing/no-capture wait, per-project single-flight, prepared history/root orchestration and paired commit, writer-epoch/reseed distinction, typed budget mapping/ref-fingerprint memo/diagnostics, `projectRef(for:)` clone-URL population, `noteProjectActivity(projectUUID:)` invalidation of the project-ref cache, `produceProjectContent`, `produceBaseHistory`, and the legacy-policy helpers required to keep the explicit `.localOnlyProjects` override. Session history is read-only except for compile-only call adaptation.
- `Sources/NucleicProtocol/Sync/TransferMessages.swift`
- `hydrangea/Sources/HydrangeaProtocol/Sync/TransferMessages.swift`
  - Own only `ProjectDescriptor.publishableCloneURL(_:)` and private pure parsing helpers it calls. Do not change `ProjectDescriptor` stored fields, coding keys, encoding/decoding, `matches`, `materializationIdentityMatch`, or existing wire DTOs.
- `Tests/NucleicHydrangeaTests/HydrangeaServiceTests.swift`
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaServiceTests.swift`
  - Own only the §8.1 default-policy, explicit-legacy override, first-tick migration, pacing, no-double-capture, epoch, unreadable-lane, budget-memo, and sanitized `ProjectRef` cases.
- `Tests/NucleicProtocolTests/HydrangeaWireTests.swift`
- `hydrangea/Tests/HydrangeaProtocolTests/HydrangeaWireTests.swift`
  - Own only the publication-sanitizer cases. Frozen DTO/ABI encodings are read-only.

#### API Worker 2 must land

Worker 3 consumes these exact declarations/results:

```swift
extension ProjectDescriptor {
    public static func publishableCloneURL(_ raw: String) -> String?
}

// HydrangeaProjectCaptureError.Ineligibility
case historyCaptureBudgetExceeded(
    dimension: HydrangeaProjectHistoryBudgetDimension,
    limit: UInt64,
    observedAtLeast: UInt64
)
```

`HydrangeaService.init` and `HydrangeaService.unsafeUnlatchedForTesting` append this defaulted parameter without changing existing defaults:

```swift
projectHistoryCaptureBudget: HydrangeaProjectHistoryCaptureBudget = .standard
```

Worker 3 consumes the new ineligibility through the existing `captureProjectForDispatch`/durability-port result; no new wire or node method is added. Worker 3 consumes `ProjectDescriptor.publishableCloneURL(_:)` from AppStore descriptor and dispatch construction.

The signature of existing `public func noteProjectActivity(projectUUID: UUID)` does not change; Worker 2 extends its semantics to evict `projectRefs[projectUUID]` before the next probe. Worker 3 calls that existing seam after an origin mutation rather than reaching into the service cache.

#### Worker 2 tests

- Suites/files: `HydrangeaServiceTests` in both paths above; `HydrangeaWireTests` in both paths above.
- Cases: `aClonedProjectUsesAllEnrolledContentByDefault`, `anExplicitLocalOnlyPolicyRetainsTheLegacyOverride`, `anOldOriginNegatedLaneWaitsForItsPacedParentlessReseedWithoutExtension`, `theFirstTickReseedsOneOldClonedLaneAndPublishesACompletePair`, `aPolicyReseedDoesNotIncrementTheWriterEpoch`, `aLostWriterEpochPublishesTwoParentlessHeadsBeforeEitherAnnouncement`, `periodicDispatchAndReleaseCaptureJoinOneProjectSingleFlight`, `anUnreadableLaneIsNotReseededOrEpochBumped`, `anUnchangedBudgetRefusalUsesTheRefFingerprintAndBacksOff`, `aClonedProjectRefCarriesOnlyASanitizedForgeURL`, `publishableForgeCloneURLsStripEveryCredentialSurface`, and `publishableForgeCloneURLsRejectFileAndLocalPaths`.

#### Worker 2 gates

Run in a separate scratch Linux container after Worker 1's API declarations are present:

```bash
swift build --package-path hydrangea --scratch-path /tmp/nucleic-slice5-worker2
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice5-worker2 --filter HydrangeaWireTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice5-worker2 --filter HydrangeaServiceTests
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
git --no-optional-locks diff --check
```

Worker 2 does not edit low-level pack/store implementation, AppStore/UI, scorer, docs, or `HydrangeaReplicationProducer`. The producer's one-project reader/tick structure is a regression target.

### Worker 3 — dispatch surface, vertical slice, and docs

#### Editable paths and owned regions

- `Sources/NucleicCore/AppStore.swift`
  - Own only `MeshDispatchUnavailableReason`, `projectDescriptors`, descriptor-cache invalidation plus existing `noteProjectActivity(projectUUID:)` calls at remote/project mutation sites, `meshDispatchUnavailableReason`, `captureProjectPinForDispatch`, `dispatchCaptureReason`, `captureReasonDetail`, `hydrangeaChatDispatch`, `projectCloneURL`/the local `publishableCloneURL` wrapper, and immediately related exhaustive switches. Do not edit materialization apply/journal/tenancy or unrelated project registration.
- `Sources/NucleicApp/NewChatComposer.swift`
  - Own only the `MeshDispatchUnavailableReason` presentation switch/copy.
- `Tests/NucleicProtocolTests/MeshDispatchScorerTests.swift`
- `hydrangea/Tests/HydrangeaProtocolTests/MeshDispatchScorerTests.swift`
  - Own only the §8.1 cloned-enrolled materializer, holder precedence, nondecrypting clone fallback, pinless budget/unenrolled, absent-URL, and holder-only cases. Production `MeshDispatch.swift` is outside scope.
- `Tests/NucleicCoreTests/AppStoreMeshDispatchOfferTests.swift`
  - Own only the §8.2 offer/reason/parity cases.
- `Tests/NucleicCoreTests/AppStoreMeshDispatchPendingTests.swift`
  - Own only budget-refusal cache clearing/parking/clone fallback cases.
- `Tests/NucleicCoreTests/HydrangeaDispatchConstructionTests.swift`
  - Own only sanitized dispatch/materialization-fallback URL cases.
- `Tests/NucleicAppTests/NewChatComposerHoldoverTests.swift`
  - Own only the new budget copy and existing unavailable-reason regression cases.
- `Tests/NucleicCoreTests/HydrangeaMaterializationMacVerticalSliceTests.swift`
  - Own only the clone-origin shard-first, nondecrypting clone, over-budget clone, and shallow/partial/LFS clone-only vertical cases.
- `docs/HYDRANGEA_SHARDING.md`
- `hydrangea/docs/HYDRANGEA_SHARDING.md`
  - Own the all-enrolled default, no project origin negative, paired reseed, budget/fallback, and default-plus-current sections; edit both semantic twins together.
- `docs/HYDRANGEA_QUEUE.md`
- `hydrangea/docs/HYDRANGEA_QUEUE.md`
  - Own holder/materializer/cloner and budget fallback/reason sections; edit both semantic twins together.
- `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md`
  - Own §5.6 and §10.7 only.
- `docs/AGENT_RESUSCITATION.md`
  - Own §5.3 and §6.3 only.
- `docs/HYDRANGEA_RUNNER.md`
  - Own cloned-project shard preference and clone-only exclusion/budget passages only.

#### API Worker 3 must land

Worker 3 lands no cross-worker public API. It adds local-only `MeshDispatchUnavailableReason.captureBudgetExceeded`, maps Worker 2's typed ineligibility to it, and delegates any local AppStore URL wrapper to `ProjectDescriptor.publishableCloneURL(_:)`. It must not add a wire enum/raw value, scorer parameter, DTO field, capability, or acquisition case.

#### Worker 3 tests

- Portable paired suite/files: `MeshDispatchScorerTests` in both paths above.
- Darwin suites/files: `AppStoreMeshDispatchOfferTests`, `AppStoreMeshDispatchPendingTests`, `HydrangeaDispatchConstructionTests`, `NewChatComposerHoldoverTests`, and `HydrangeaMaterializationMacVerticalSliceTests` in the exact paths above.
- Darwin regressions to run but not edit: `Tests/NucleicProtocolTests/ProtocolABIFixtureTests.swift`, `Tests/NucleicHydrangeaTests/HydrangeaProjectMaterializationTests.swift`, and `Tests/NucleicHydrangeaTests/Node/HydrangeaDispatchSeamTests.swift`.

#### Worker 3 gates

Run the portable scorer test in a scratch Linux container:

```bash
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice5-worker3-linux --filter MeshDispatchScorerTests
```

Then run the Darwin compile and tests through `host_exec`, in this order:

```bash
set -o pipefail
swift build --build-tests --scratch-path /tmp/nucleic-slice5-worker3 2>&1 | tee /tmp/nucleic-slice5-worker3-build.log
! rg -n 'error:|fatal error:' /tmp/nucleic-slice5-worker3-build.log
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter ProtocolABIFixtureTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter MeshDispatchScorerTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter AppStoreMeshDispatchOfferTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter AppStoreMeshDispatchPendingTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter HydrangeaDispatchConstructionTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter NewChatComposerHoldoverTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter HydrangeaProjectMaterializationTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter HydrangeaDispatchSeamTests
swift test --scratch-path /tmp/nucleic-slice5-worker3 --filter HydrangeaMaterializationMacVerticalSliceTests
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
git --no-optional-locks diff --check
```

Worker 3 does not edit capture/store internals, service policy, protocol DTO coding, production scorer order, materialization apply/journal/tenancy, or node routing.

### Shared-file split

None. No implementation file, test file, or documentation file is assigned to two workers. If a worker discovers a necessary edit outside its list, stop and return it for rescoping; do not “help” by editing a sibling's region. In particular, Worker 3 may not edit production `MeshDispatch.swift`, and Workers 1/2 may not edit AppStore or UI.

No new twinned file is planned. If implementation introduces one, the creating worker must first be explicitly rescoped, then add it to the correct mapping tuple and `EXPECTED_GROUP_COUNTS` in `tools/hydrangea-convergence/check.py`, update the convergence README inventory/count in the same task, and make the checker pass before handoff.

### Recommended dispatch order

1. Dispatch Workers 1 and 2 in parallel. Their files do not overlap, and §3/§6 freeze the exact seam. Worker 2 may write against Worker 1's declarations immediately, but it waits to compile until those declarations are present. Give each worker a distinct Swift scratch path so their heavy gates do not contend for `.build`.
2. Dispatch Worker 3 after Worker 2's sanitizer and typed ineligibility compile. Worker 3 consumes both in exhaustive AppStore/UI switches and in Darwin-only tests; starting it earlier creates avoidable placeholder edits and compile failures.
3. After all three implementation workers finish, dispatch the verifier to run §10 without product edits, then the independent reviewer. Return failures to the owning worker by the file map above.

The verifier records exact commands/results. The reviewer audits origin-negative absence from shipping nil-session project paths; recognized-partial versus unreadable classification; atomic old-pair/new-pair visibility; generation and sequence rules; aggregate budget enforcement; credential stripping at every publication/dispatch seam; exact-key scorer inputs; and twin parity. Neither performs opportunistic cleanup.

## 10. Mandatory gate order

Run gates in this order. A later green gate cannot waive an earlier failure.

1. **Standalone Linux, in a scratch Linux container.** From the mounted worktree run `swift build --package-path hydrangea`, then filtered portable suites for `HydrangeaWireTests`, `MeshDispatchScorerTests`, `HydrangeaShardStoreTests`, `HydrangeaSnapshotRestoreTests`, and `HydrangeaServiceTests`, then `swift test --package-path hydrangea`. Do not use the monorepo root as a Linux package substitute.
2. **Darwin compile-all preflight through `host_exec`.** Run `swift build --build-tests`, capture the complete combined log, and search that log for `error:` and `fatal error:` **before** running or interpreting filtered suites. Any match or nonzero build stops the gate.
3. **Darwin filtered suites through `host_exec`.** Run, at minimum, `ProtocolABIFixtureTests`, `HydrangeaWireTests`, `MeshDispatchScorerTests`, `HydrangeaShardStoreTests`, `HydrangeaSnapshotRestoreTests`, `HydrangeaServiceTests`, `HydrangeaProjectMaterializationTests`, `HydrangeaDispatchSeamTests`, `AppStoreMeshDispatchOfferTests`, `AppStoreMeshDispatchPendingTests`, `HydrangeaDispatchConstructionTests`, `NewChatComposerHoldoverTests`, and `HydrangeaMaterializationMacVerticalSliceTests`.
4. **Convergence.** Run `python3 tools/hydrangea-convergence/check.py`. The accepted pre-slice-5 baseline is exactly `SUMMARY 334 PASS, 5 DRIFT, 339 checked (0 missing, 3 unmapped); 11 documented exclusions`, with only these five pre-existing drifts:
   - `WireMessageTests.swift` protocol-test pair;
   - `MeshDispatchSyncTests.swift` mesh-test pair;
   - standalone `HydrangeaCoreTests/HydrangeaExpectations.swift` unmapped;
   - monorepo `NucleicHydrangeaTests/HydrangeaExpectations.swift` unmapped;
   - standalone `HydrangeaNodeTests/HydrangeaExpectations.swift` unmapped.
   No sixth drift, missing mapping, or changed documented exclusion is accepted.
5. **Purity.** Run `python3 tools/hydrangea-purity/check.py` and require success.
6. **Patch hygiene.** Run `git --no-optional-locks diff --check` and re-sample `git --no-optional-locks status --short` if any concurrent output looks inconsistent.
7. **Frozen fixtures and literals.** Require no diff from `8bd31773` under `fixtures/protocol-abi` or `hydrangea/fixtures/protocol-abi`; do not regenerate fixtures. Audit that the frozen carbon/covalence strings in §1.2 and their coding keys/ref prefixes are byte-identical.
8. **Mapping documentation.** If and only if a new twinned file was created, require its source/test mapping, `EXPECTED_GROUP_COUNTS`, and the convergence README table/count to land in the same worker's change. Re-run convergence afterward and establish the explicitly reviewed new PASS count; the five accepted drifts themselves remain unchanged.

The final review also confirms that no test fixture contains a real URL credential, no synthetic large-repository test checks a giant binary into Git, and no build artifact is included in the patch.

## Owner decision resolved

The owner accepted the six §6.1 limits as the production value of `HydrangeaProjectHistoryCaptureBudget.standard`: 2,000,000 objects, 8 GiB expanded bytes, 256 MiB per object, 2 GiB ciphertext, 512 segments, and 900 seconds. No slice-5 owner decision remains open. Changing any of these values is a later product-policy change, not a test tweak.

## 11. Fix round 1

Round 1 landed the review fixes for B1 (requester-targeted starts publish only sanitized origins),
M1 (the unused rebalance clone URL is removed), M2 (elapsed capture-budget refusals are never
memoized), M3 (a project activity cannot mint a second reseed grant inside one producer pass), N5
(project-lane head lookup filters by active generation), N1 (the four named scorer
matrix cases), N2/N3
(scp credential parsing plus valid remote `host:/abs/path` handling), and N7 (publishable routing
fixtures with one receiver-injected loopback bare source retaining real clone coverage).

Slice 6 retains these reviewer residuals verbatim:

1. scp remotes lose their SSH username by design, so the receiver's clone path should re-apply a default `git` user for scp-form URLs;
2. POSIX process-tree teardown pid-recycle window in both GitRunners, prefer setpgid/kill(-pgid);
3. no direct test for the standalone GitRunner teardown, mirror GitRunnerTimeoutTests or record the monorepo suite as authority in DELIBERATE_EXCLUSIONS;
4. rename or redefine maxUniqueObjects (per-ref sum, not unique);
5. the loopback-clone testing note.

## 12. Fix round 2

Round 2 lands M4 by applying one reserved-host predicate to both URL and scp-form publication
sanitization. It rejects localhost names (including trailing-dot and subdomain forms), IPv4
loopback spellings, the unspecified IPv4 address, and the IPv6 loopback URL before a clone source
can cross devices.

The Darwin `HydrangeaDispatchConstructionTests` hang was isolated to the new B1 test. The test
runtime classified `.startChat` as a correlated chat but classified the production
`.startChatDirect` second hop as `.other`, so `autoAnswerChat` never answered and B1 waited for the
120-second correlation timeout. The test runtime now classifies both verbs as chat requests; no
production behavior changes.

Two reviewer corrections also land here: scp-form IPv6 remotes such as `[::1]:path` are already
rejected by the `::` guard, and `TranscriptSyncCoordinatorTests` exists as a `@Suite struct` inside
`Tests/NucleicCoreTests/TranscriptMirrorTests.swift` (~237) and its hydrangea twin
`hydrangea/Tests/HydrangeaMirrorTests/TranscriptMirrorTests.swift` (~238).

## 13. Slice-6 residuals

1. scp remotes lose their SSH username by design, so the receiver's clone path should re-apply a default `git` user for scp-form URLs;
2. POSIX process-tree teardown pid-recycle window in both GitRunners, prefer setpgid/kill(-pgid);
3. no direct test for the standalone GitRunner teardown, mirror GitRunnerTimeoutTests or record the monorepo suite as authority in DELIBERATE_EXCLUSIONS;
4. rename or redefine maxUniqueObjects (per-ref sum, not unique);
5. the loopback-clone testing note;
6. `validatedCloneURL`'s `::` guard rejects every compressed IPv6 remote, not just loopback (`ssh://[2001:db8::1]/repo.git` unpublishable while the uncompressed form is accepted); scope the `ext::` guard to the scheme position;
7. the full Darwin suite cannot run under parallelism because of the pre-existing 120 s node-override gate in Tests/NucleicCoreTests/Support.swift; run AppStoreHydrangeaNodeLifecycleTests with --no-parallel or serialize that gate.
