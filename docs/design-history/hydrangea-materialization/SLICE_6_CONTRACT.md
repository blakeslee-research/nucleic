# Hydrangea project materialization — slice 6 implementation contract

This is the binding contract for the final project-materialization slice. Slices 1–5 are frozen at
`ac7c0075`, `b70393f6`, `73df0b66`, `8bd31773`, and `6e2b95ab`. Re-sample the tree with
`git --no-optional-locks` before acting on a cited seam; declaration and function names, rather than
line numbers, are the ownership boundaries if a concurrent change shifts the file.

Slice 6 hardens already-shipping behavior, removes the temporary materialization build gate, and
turns the design record into maintained reference documentation. It adds no materialization wire
verb, no progress `HostMsg`, no transfer fallback, no new credential kind, and no key-generation
rotation transaction. Existing protocol fixtures remain byte-identical.

Sizes below are implementation estimates: **XS** < 0.5 engineer-day, **S** ≤ 1 day, **M** 1–2
days, **L** 2–4 days, and **XL** > 4 days. A row marked “close by audit” is still a slice-6
acceptance obligation, but must not provoke a duplicate implementation.

## 1. Complete backlog triage

| # | Backlog item | Slice-6 decision | Size | Binding rationale / named follow-up |
|---:|---|---|---:|---|
| 1 | Descriptor-bound custody reads (`openat`/`fstatat`) | **Implement** | M | Bind the checked inode and bytes to one already-open keys directory; path revalidation alone leaves a same-UID directory-swap interval. |
| 2 | Cross-process custody and project-key-store locking | **Implement** | L | Add advisory `flock` on the opened keys/store directory inside the existing in-process locks. Only an explicitly diagnosed unsupported-filesystem case may use the single-daemon-per-`HOME` fallback. |
| 3 | Typed diagnostics from optional `HydrangeaKeyCustody.key(for:)` | **Implement** | M | Keep the optional return source-compatible, but expose a typed, secret-free failure callback so absence/suppression and a security/read failure are no longer operationally indistinguishable. |
| 4 | Physical device identity in overridden-root proof | **Implement** | L | Add Linux `/dev/disk/by-id` identity and Darwin IORegistry media UUID to the transient volume proof. Missing identity makes an overridden root unprobeable; the default-root rule remains unchanged. |
| 5 | Durable retry intent for a failed whole-kind tombstone | **Implement** | M | Add a strict v52 singleton and recover it before startup admission. The exact absorbed tombstone must survive a crash between gate closure, purge, and node-ledger persistence. |
| 6 | Receiver-side default user for sanitized scp remotes | **Implement** | S | Publication intentionally removes the username. Receiver execution restores `git@` only for validated scp form lacking an explicit user; URL form and explicit-user input are unchanged. |
| 7 | GitRunner `setpgid` / `kill(-pgid)` teardown | **Implement** | L | Replace PID-tree snapshots on POSIX with a process group created atomically at spawn. Apply to normal, redirected, and streaming-input paths in both GitRunners. |
| 8 | Standalone GitRunner teardown coverage | **Implement** | S | Add the standalone `GitRunnerTimeoutTests.swift`, mapped explicitly to the monorepo authority, and extend both with a reparenting/process-group case. |
| 9 | Misnamed `maxUniqueObjects` | **Implement** | S | Rename it to `maxTraversedObjects`, and rename the meter to `traversedObjects`. The value is a per-ref traversal charge summed into the shared capture budget, not global set cardinality. |
| 10 | Loopback-clone test explanation | **Close by audit and promotion** | XS | The note is already present in both sharding documents: routing tests use `example.invalid`, while the one real clone test injects a local bare source at the receiver fixture boundary. Carry that rule into the new reference document; do not create a second fake transport. |
| 11 | `validatedCloneURL` rejects all `::`, including compressed IPv6 | **Implement** | S | Reject case-insensitive `ext::` only at the helper-scheme prefix. Accept URL-form compressed IPv6 such as `ssh://[2001:db8::1]/repo.git`; keep loopback/reserved-host publication rejection. |
| 12 | 120-second node-override test gate fails open | **Implement** | S | Replace polling/deadline/fail-open execution with a cancellation-safe FIFO continuation gate. No test may run without owning the global override slot. |
| 13 | `PeerClient.hydrangeaLockRelease` writer-head proxy gate (KG 1824) | **Close by audit** | XS | Already shipped in both `PeerClient.swift` copies: writer-bearing project content requires the authority's host-side `canMaterializeProjects`; legacy heads need only Hydrangea serving. Retain and run the three paired loopback tests. |
| 14 | Atomic two-head publication barrier (KG 1826) | **Close by audit** | XS | Slice 5 now stages the reseeded history/root pair and publishes both heads in one commit. Retain the paired-reseed and lost-epoch tests; do not add another barrier. |
| 15 | Temporary `HydrangeaProjectMaterializationBuildGate` | **Remove** | S | Slices 3 and 4 are complete. Replace the file-level gate with the permanent platform and runtime readiness predicate in §2. |
| 16 | Fleet key-generation rotation transaction | **Defer** | XL | Follow-up **HydrangeaProjectKeyRotationTransaction**. It requires fleet acknowledgement, mutation-fenced parentless reseeds for every live lane, activation commit, partial-failure recovery, and revoke orchestration; it is not a hardening-sized edit. |
| 17 | Old-generation key/head retirement and GC | **Defer** | L/XL | Follow-up **HydrangeaProjectKeyGenerationRetirement** after #16. Current and retained chains keep old keys valid. Retirement needs reachability proof across every current/retained writer lane and mixed-version holder. |
| 18 | Windows project-key custody/materialization | **Keep build-gated** | L | Follow-up **HydrangeaWindowsProjectKeyCustody**. Slice 6 must compile portable declarations but must not advertise or execute materialization on Windows until descriptor-bound IO, advisory-lock parity, permissions, and end-to-end custody tests exist. |
| 19 | Reuse materialization for session transfer | **Defer; path unchanged** | XL | Follow-up **HydrangeaTransferMaterializationIntegration**. `SessionTransferImporter` remains bundle-based and `.projectNotFound` is not redirected. A future change must preserve project-before-session fencing and transfer idempotency. |
| 20 | Exact remote materialization progress `HostMsg` | **Defer** | L | Follow-up **HydrangeaMaterializationProgressWire**. The current local `PendingHydrangeaDispatch` phases remain. A wire case requires ABI fixtures, correlation, reconnect/cancellation semantics, and fanout; user evidence should justify it first. |

### 1.1 Descriptor-bound custody IO and advisory-lock contract

The existing process-shared `HydrangeaKeyCustody.Coordinator` and the static store `NSLock`s remain
the first lock level. Add an internal twinned `HydrangeaAdvisoryDirectoryLock` beside custody code;
do not add a new source file. Its frozen shape is:

```swift
enum HydrangeaAdvisoryDirectoryLock {
    enum Mode: Sendable { case shared, exclusive }
    enum Diagnostic: Sendable, Equatable {
        case unsupportedSingleDaemonFallback(canonicalDirectory: String, errno: Int32)
    }

    static func withLock<T>(
        directory: URL,
        mode: Mode,
        diagnose: @Sendable (Diagnostic) -> Void,
        _ body: (Int32) throws -> T
    ) throws -> T
}
```

`withLock` opens the canonical directory itself with close-on-exec and no symlink following,
verifies owner/directory identity with `fstat`, acquires `flock(LOCK_SH|LOCK_EX)`, retries `EINTR`,
runs the body with the directory descriptor, unlocks, and closes. Lock order is always existing
coordinator/static `NSLock` → directory `flock`; no call may acquire in the reverse order. Reads use
shared locks; mint, persist, merge, suppression, revoke, and purge use exclusive locks. The lock
covers the complete read/validate/decide/atomic-replace or unlink transaction, not only the final
write.

Only `ENOSYS`, `ENOTSUP`, or `EOPNOTSUPP` may enter the documented single-daemon-per-`HOME`
fallback. That path emits `unsupportedSingleDaemonFallback` once per canonical directory and process
and continues under the existing in-process lock. Contention blocks; `EWOULDBLOCK` is not a
fallback. Any other open, identity, lock, unlock, or close failure fails closed. Windows remains on
the non-materializing compile-gated path and must not silently claim equivalent safety.

Custody locks `keysDir`; `HydrangeaRunnerProjectKeyStore` locks its `.nucleic` parent directory;
`HydrangeaProjectKeyProducerInventory` locks its durability-root directory. Existing atomic
replace/directory-fsync rules remain. `preflightMerge` remains advisory: `merge(preflight:)` must
revalidate its digest while holding the exclusive directory lock because another process may have
committed after preflight returned.

Every key-file read after this slice uses the directory descriptor:

1. derive only the canonical UUID/generation basename;
2. `openat(dirfd, basename, O_RDONLY|O_CLOEXEC|O_NOFOLLOW)`;
3. `fstat` the returned descriptor and require a regular file owned by the effective user with mode
   no wider than `0600`;
4. use `fstatat(dirfd, basename, …, AT_SYMLINK_NOFOLLOW)` and require the same device/inode as the
   open descriptor;
5. read exactly the expected bytes from that descriptor, reject short/long/malformed content, then
   revalidate the opened directory identity before returning.

No `Data(contentsOf:)`, path reopen, or pathname permission check may supply returned key bytes.
Descriptor-bound enumeration (`fdopendir(dup(dirfd))` or equivalent) is required for
`heldKeySlots`; purge and suppression operations stay bound to the same exclusively locked
directory. The existing same-UID threat rationale does not relax fail-closed behavior.

### 1.2 Typed custody-read diagnostic API

Keep both optional methods, adding the same defaulted callback to each:

```swift
public struct HydrangeaKeyReadDiagnostic: Error, Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case startupLatched
        case suppressionUnreadable
        case directoryIdentityChanged
        case directoryLockUnavailable
        case unsafeKeyFile
        case malformedKeyFile
        case recoveryFailed
        case persistenceFailed
    }

    public let projectUUID: UUID
    public let generation: UInt64
    public let reason: Reason
}

public func key(
    for uuid: UUID,
    onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil
) -> HydrangeaCrypto.ProjectKey?

public func key(
    for uuid: UUID,
    generation: UInt64,
    onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil
) -> HydrangeaCrypto.ProjectKey?
```

An ordinary missing key, a deliberately suppressed slot, or quarantined slot returns nil without a
failure diagnostic. A security/read/recovery/persistence failure invokes `onFailure` exactly once,
outside the custody coordinator lock, and returns nil. Replace every `try?` in the lookup/recovery
path that can hide one of those failures. Diagnostics contain only UUID, generation, and reason;
never an underlying error description, bytes, JSON, ciphertext, or file contents. Service bundle
export, decryptable-presence probing, and materialization lookup pass a reason-code logger so the
production path actually consumes the new surface. Existing callers may omit the callback.

### 1.3 Overridden-root physical identity

Add `physicalDeviceID: String` to `StorageVolumeIdentity`; it participates in synthesized equality
and therefore in `Resolution` proof comparison. It is transient and is not persisted in the v51
root-authority table.

- Linux resolves the owning mount source already selected from `/proc/self/mountinfo`, finds
  `/dev/disk/by-id` aliases whose resolved target is that source (including the partition suffix),
  and chooses deterministically: `wwn-`, then `nvme-eui.`, then `ata-`, then `scsi-`, then lexical.
  The normalized value is `linux-by-id:<basename>`. `/dev/disk/by-path` is not identity.
- Darwin resolves the mounted BSD media and obtains its IORegistry media UUID without invoking
  `diskutil` or another subprocess. The normalized value is `darwin-iomedia:<lowercase-uuid>`.
- If the stable filesystem UUID, physical device identity, `st_dev`, or Linux mount provenance is
  unavailable, an effectively overridden root is `.unprobeable`. The default Application Support
  root still follows slice-4 §21.2(a): it performs the verified purge without requiring this proof.

The owner-only `control/store-authority` incarnation and v51 active/retired binding remain separate
required facts. Physical identity closes the accepted bit-identical-clone residual; it does not
replace the root authority.

### 1.4 Durable whole-kind tombstone retry

Migration `v52-project-key-tombstone-retry` creates one strict singleton row for the pending
`.hydrangeaProjectKeyBundle` `CredentialTombstone`. Store the exact kind, `deletedAt`, and
`originDeviceID` in typed columns; reject missing, duplicate, malformed, non-project-key, or
non-finite state. The metadata interface is frozen as:

```swift
func pendingProjectKeyCredentialTombstone() async throws -> CredentialTombstone?
func setPendingProjectKeyCredentialTombstone(
    _ tombstone: CredentialTombstone?
) async throws
```

Setting a value merges monotonically with the existing row, writes transactionally, and reads it
back. Passing nil deletes and verifies absence. `AppStore.applyCredentialRevocation` changes order
for a whole-kind project-key tombstone:

1. close lifecycle/admission and compute the absorbed tombstone from durable provider and runner
   aggregate clocks;
2. persist and read back the merged v52 retry intent before lease drain, purge, or any early return;
3. keep `projectKeyTombstonePersistencePending` and quarantine true while the row exists;
4. perform the existing census, suppression, verified two-store purge, v49 handling, and node
   tombstone-ledger write idempotently; and
5. clear v52 only after the node ledger contains the same-or-newer stone and all cleanup/quarantine
   obligations for that transition have completed.

On startup, load v52 before any materialization/presence/landing admission can open, merge it into
`pendingCredentialTombstones`, set the gate flags, and schedule the existing coalesced retry. A read
or write failure is a fail-closed security state. A crash at any phase replays safely; a replay
never downgrades `deletedAt`. The v49 material-cleanup obligation remains independent and is not
repurposed to hold the tombstone payload.

### 1.5 Receiver clone URL and IPv6 contract

Add this protocol API in both trees:

```swift
public static func receiverCloneURL(_ raw: String) -> String?
```

It first applies `validatedCloneURL`. An explicit scheme is returned unchanged. A valid scp-form
remote with an explicit user is unchanged; one without a user becomes `git@<host>:<path>`. This is
an execution-boundary helper only. `publishableCloneURL` continues removing every username and
credential surface and never calls the receiver helper.

All peer/request-controlled execution seams use `receiverCloneURL`: materialization's optional
origin configuration, AppStore clone fallback, and remote `createProject`. Local publication and
identity normalization do not. `validatedCloneURL` rejects `ext::` case-insensitively only at the
start/helper-scheme position; it no longer rejects an arbitrary interior `::`. URL-form compressed
IPv6 is valid subject to the existing scheme, host, path, and reserved-host rules. Scp-form IPv6 is
not newly invented; callers use bracketed URL form.

### 1.6 POSIX GitRunner process groups

On Darwin/Glibc/Musl, every GitRunner launch creates a new process group atomically before exec,
using `posix_spawnattr_setpgroup(..., 0)` plus `POSIX_SPAWN_SETPGROUP` or an equally race-free
primitive. Calling `setpgid` only after `Process.run()` is not acceptable. One internal spawn/wait
abstraction must serve `run`, `runRedirected`, and `runStreamingInput`; preserve existing PATH
resolution, argument ceiling, managed-credential environment, close-on-exec pipe discipline,
concurrent drains, idle timeout semantics, status mapping, and cleanup.

The recorded PGID is the spawned child PID. Timeout, task cancellation, producer failure, and
stream abort send `SIGTERM` to `-pgid`, retain the existing grace period, then send `SIGKILL` to
`-pgid`; `EINTR` retries and `ESRCH` is already gone. Never signal a nonpositive or unverified
group. Reap the direct child exactly once off the cooperative executor. The old `ps`/descendant
snapshot helpers and PID-by-PID kill loops are deleted on POSIX. The Windows `Process` path remains
compilable and retains its present termination behavior, but Windows materialization remains off.

### 1.7 Test override gate

`SerializedHydrangeaNodeOverrideTrait.Gate.acquire()` becomes an async FIFO waiter operation that
returns only when it owns the slot. Cancellation removes a queued waiter or, if ownership was
already granted, performs the same clear-then-release handoff. `release()` resumes exactly the next
waiter. Delete the 5 ms poll, 120-second deadline, `Issue.record` fail-open branch, and Boolean
`held` result. Cleanup order remains:

1. on `MainActor`, clear `AppStore.hydrangeaNodeServerDependenciesOverride` and
   `AppHydrangeaNodeRuntime`'s installed probe;
2. release the FIFO gate; then
3. rethrow the test body error.

The lifecycle suite is still run with `--no-parallel` in the final gate. That command is defense in
depth and failure isolation, not the correctness mechanism for sibling suites.

### 1.8 Deferred generation lifecycle is frozen, not forgotten

`HydrangeaProjectKeyRotationTransaction` owns this ordered fleet transaction and may not collapse it
to “write a new key, then delete the old one”:

1. mint and durably provision generation `n + 1` as inactive;
2. wait for every intended materializer to acknowledge the exact `(projectUUID, n + 1)` pair;
3. under the project mutation writer fence, cut parentless full checkpoints for every live writer
   stream using generation `n + 1`—no parent link crosses generations;
4. wait for the new closures to satisfy durability policy;
5. atomically mark `n + 1` active; and
6. revoke local use of `n` only after activation succeeds.

`HydrangeaProjectKeyGenerationRetirement` then proves that no current head, retained checkpoint,
materialized tenancy, or in-flight exact pin refers to generation `n` before deleting its key or
collecting its old closure. Until both follow-ups ship, old generations are intentionally retained.

## 2. Temporary gates and replacement semantics

Delete both files:

- `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterializationBuildGate.swift`
- `hydrangea/Sources/HydrangeaCore/HydrangeaProjectMaterializationBuildGate.swift`

Remove the `CORE_FILES` mapping and update the convergence README count. Replace
`AppStore.canMaterializeProjectsHere`'s leading gate with a compile-time platform branch:

```swift
var canMaterializeProjectsHere: Bool {
#if os(macOS) || os(Linux)
    // the existing live runtime conjunction, unchanged
#else
    false
#endif
}
```

The existing runtime conjunction remains load-bearing: quarantine false, v49 cleanup false, v52
tombstone intent absent, lifecycle owner set empty, node/durability/service installed, sync and
diagnostics ready, and any existing generation/lease predicates. Both Welcome and
`RunnerPresence.canMaterializeProjects` continue deriving from this same predicate. macOS and Linux
therefore have no temporary “slice ready” switch; Windows and other platforms remain false.

The audit found no other slice-3/4 readiness flag that is now an always-true materialization gate.
Do **not** remove or flip these unrelated staged migrations:

- `HydrangeaProjectKeyServiceMigration.newServiceActivated`;
- `HydrangeaSnapshotRefMigration.dualMaintenanceActivated`;
- `HydrangeaScratchIndexMigration.newNameActivated`;
- `HydrangeaCryptoFloor.raised`; or
- `HydrangeaStoreLocation.newInstallPathActivated`.

`hydrangeaDispatchPinReadinessChecked` is a cache, not a rollout gate, and remains. Replace tests
that compare against `HydrangeaProjectMaterializationBuildGate.isEnabled` with explicit platform
expectations plus independent tests for every runtime conjunct.

## 3. Documentation plan

### 3.1 Promote the design

Promote `SCRATCH-hydrangea-materialize-design.md` to
`docs/HYDRANGEA_MATERIALIZATION.md` and make the latter the sole normative feature reference. This
is a restructure, not a verbatim copy. Use these sections:

1. status, scope, non-goals, and links to sharding/queue/runner/resuscitation;
2. vocabulary and authority model (project namespace, writer lane, exact pin, holder vs applied
   holder vs materializer vs cloner);
3. producer capture (all enrolled full worktrees, default plus current branch, root snapshot,
   budgets, pacing, mutation fence, atomic two-head publication);
4. placement, capability, exact-key eligibility, and scorer order;
5. project-key custody/distribution, generation semantics, revocation, startup latch, directory
   locks, descriptor-bound reads, and physical root proof;
6. destination acquisition journal, collision/adoption rules, applied proof, tenancy, idempotent
   start, and clone fallback;
7. retention, cap accounting, eviction, and the current old-generation retention rule;
8. compatibility, platform matrix, build-gate removal, and Windows exclusion;
9. security invariants and failure behavior;
10. operations/diagnostics/test strategy; and
11. named deferred work: rotation, generation retirement, transfer integration, and progress wire.

Drop chronology, “review finding,” fix-round, stale line-number audit, and rejected-draft narration
as sections. Preserve every operative decision and invariant in its owning reference section,
including the no-origin-fetch rule, exact two-head pin, writer-lane ordering, capability omission
semantics, sticky ambiguous host, local-use-only revocation claim, loopback fixture boundary, and
the explicit transfer/progress non-goals. Remove the scratch design path after the promoted document
exists and all links pass.

### 3.2 Existing document edits

Edit both semantic twins together where a twin exists.

| Document | Binding section-level edits |
|---|---|
| `docs/HYDRANGEA_SHARDING.md` and `hydrangea/docs/HYDRANGEA_SHARDING.md` | §4.3: add advisory directory locks, descriptor-bound reads, typed diagnostic reasons, v52 retry intent, physical media proof, and name the deferred rotation transaction. §6.6: spell `maxTraversedObjects`, receiver `git@` default, scoped `ext::` rule, IPv6 acceptance, and retain the loopback injection note. §7.3: state old generations remain reachable/retained pending the named retirement follow-up. §8.1/§8.6: remove build-gate prose, state the permanent macOS/Linux runtime predicate and Windows exclusion, and record the already-landed writer-head proxy fence. §9: link the new reference and keep session restore distinct. §13/§16: add failure/test rows for each hardening item. |
| `docs/HYDRANGEA_QUEUE.md` and `hydrangea/docs/HYDRANGEA_QUEUE.md` | §2: keep the exact holder → exact-key materializer → sanitized URL cloner order; document receiver scp defaulting and IPv6 URL form. §3: repeat that rebalance is holder-only and session transfer is unchanged. §5: state no progress `HostMsg` was added and link its named follow-up. §6: retain capture-budget, sticky ambiguity, and degraded-clone honesty limits. Link the new reference. |
| `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §5.6 | Replace “build gate” language with the as-built permanent platform/runtime predicate; summarize capture → score → journal/apply → durable receipt, and state that rebalance/transfer stays holder-only. Link the new reference instead of repeating the complete algorithm. |
| `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §10.7 | Correct `WireClientCapabilities.canReadHydrangeaWriterHeads`, Welcome-only `canMaterializeProjects`, exact key inventory, and the host-side writer-release proxy gate. Record true-only/absent-false encoding, no temporary gate, no progress `HostMsg`, and Windows false. |
| `docs/AGENT_RESUSCITATION.md` §5.3 and §6.3 | Clarify that clone URLs are published credential-free and receiver-default scp to `git`; resuscitation may bootstrap a missing project from an exact materialization pin, then resumes the existing session reconstruction. It does not replace session transfer or add a project-materialization progress verb. |
| `docs/HYDRANGEA_RUNNER.md` §0, §6, §9–§11 | Mark slice 6 hardening complete; document descriptor-bound custody, process locks/fallback diagnostic, v52 tombstone recovery, physical root proof, GitRunner process groups, receiver URL behavior, and permanent Linux readiness. Keep rotation/retirement, Windows custody, transfer integration, and progress wire in named follow-ups rather than “almost done” prose. |

### 3.3 Design-history disposition

**Recommendation: archive, do not delete.** Move the five completed contracts to:

```text
docs/design-history/hydrangea-materialization/SLICE_1_CONTRACT.md
docs/design-history/hydrangea-materialization/SLICE_2_CONTRACT.md
docs/design-history/hydrangea-materialization/SLICE_3_CONTRACT.md
docs/design-history/hydrangea-materialization/SLICE_4_CONTRACT.md
docs/design-history/hydrangea-materialization/SLICE_5_CONTRACT.md
```

Add a short `README.md` in that directory declaring them historical/non-normative, naming their
landed commits, and linking `docs/HYDRANGEA_MATERIALIZATION.md`. Their security fix-round rationale
is useful forensic history; deleting it saves little because Git retains the bytes anyway. Leave
this slice-6 contract at the repository root until implementation and verification are complete;
archive it only in a later closure change if desired.

## 4. Security and compatibility invariants

Every slice-6 edit preserves the slice-4 §6 rules verbatim in substance:

1. Raw project-key bytes appear only in custody/escrow, canonical plaintext immediately before
   sealing or after opening, the X25519 sealed box, and owner-only local key files. They never
   appear in presence, casts, credential manifests, logs, diagnostics, project/create requests,
   descriptors, or dispatch receipts.
2. Seal a project bundle independently to each recipient's current sealing public key. The
   credential-kind raw value remains AAD, and ciphertext is never reused or fanned out across
   recipients.
3. Only an authenticated, currently paired `.mac` is a producer. Runners are sinks; provider/vault
   landing, mirror-back, runner manifests, and `.cloud` peers cannot add producer authority.
4. `GitCredentialBundle` behavior is unchanged: stored-only token capture, existing durable
   clock/fingerprint, and no `gh auth token` or altered GitHub fallback chain.
5. `RunnerCredentialVault.exportPersistedTokens` remains generic-env-only. Project keys never enter
   an environment, sandbox seed, or credential mirror-back.
6. Every decode, permission, authentication, revision fork, key length, same-generation conflict,
   descriptor identity, advisory lock, and physical-root proof fails closed. Logs contain at most
   kind, producer prefix, UUID, generation, and typed reason code—never secret bytes, plaintext
   JSON, ciphertext, or file contents.
7. Existing protocol fixtures remain byte-identical. Changes are additive APIs, local persistence,
   process control, or documentation; do not regenerate a fixture to accept drift.

Additional invariants remain binding: ordering exists only within one writer lane; materialization
uses the exact two pinned heads; no destination fetches the origin while applying shards; lock order
is project before session; a tombstone is local-use suppression rather than remote-erasure proof;
and a clone is never recorded as applied Hydrangea content.

## 5. Required tests by item

| Item | Required tests |
|---|---|
| Descriptor-bound reads | In both `HydrangeaKeyCustodyTests`: reject symlink, non-regular, wrong owner/mode, changed inode between `openat` and `fstatat`, replaced keys directory, truncated/oversized key, and identity change after read; prove returned bytes came from the checked descriptor. |
| Advisory locks | In both custody and bundle-store suites: shared/shared coexist; exclusive excludes read/write; concurrent merge/purge cannot lose state; `EINTR` retries; unsupported-only fallback emits once; other errno fails closed. Include a real child-process contention case on POSIX, not only two objects in one process. |
| Typed diagnostics | Each reason maps exactly once; absence/suppression/quarantine stays silent; callback runs outside the coordinator lock (a reentrant inventory call must not deadlock); logs expose no key/file content. |
| Physical identity | `StorageLocationTests`: same path/`st_dev`/filesystem UUID with different physical ID is unequal; deterministic `/dev/disk/by-id` priority and partition match; different Darwin media UUID; missing ID makes override unprobeable; default-root verified purge remains usable. `HydrangeaProjectKeyPurgeTests`: bit-identical-clone simulation retains v49 and the startup latch. |
| Durable tombstone intent | `GRDBMetadataStoreTests`: v52 absent/value/monotonic merge/delete/reopen plus missing/duplicate/malformed strict failures. `HydrangeaProjectKeyPurgeTests`: crash/recreate after intent write at (a) pre-drain, (b) post-purge/pre-ledger, and (c) post-ledger/pre-clear; each retries, refuses covered replays, and clears only after both obligations verify. |
| scp default and IPv6 | Both `HydrangeaWireTests`: `host:path` → `git@host:path` at receiver only; explicit `alice@host:path` unchanged; published value still omits user; `ext::` rejected case-insensitively; `ssh://[2001:db8::1]/repo.git` accepted; IPv6 loopback remains unpublishable. AppStore/materialization tests assert the exact URL reaching `git`, never only the helper result. |
| GitRunner groups | Existing monorepo plus new standalone `GitRunnerTimeoutTests`: timeout and cancellation kill child and reparenting grandchildren; direct child exiting first does not strand group members or pipe ends; unrelated process survives; well-behaved command/status/redirected/streaming paths are unchanged. Run on Linux and Darwin. |
| `maxTraversedObjects` | Both `HydrangeaServiceTests`/`HydrangeaSnapshotRestoreTests`: two refs charging the same object twice consume two traversal units, the zero/limit boundary reports `.objectCount`, and standard remains 2,000,000. No compatibility alias remains. |
| Node override gate | In the `Support.swift` test-only gate region, stress FIFO ordering, cancellation of a queued waiter, throwing-body cleanup, and clear-before-handoff. Then run all trait-using suites together under normal parallel discovery and the lifecycle suite separately with `--no-parallel`. |
| Build-gate removal | `AppStoreMeshDispatchOfferTests`: macOS/Linux require every runtime readiness conjunct; unsupported platforms remain false; Welcome and presence use the same result. Grep proves no production/test/doc reference to the deleted type. |
| Proxy/two-head audit | Run paired `HydrangeaWireLoopbackTests` writer-bearing/missing-authority, proxy-to-capable-authority, and legacy-head cases; run paired reseed/lost-writer-epoch atomic-pair tests. No new implementation is expected. |
| Non-goals | Existing transfer tests prove `.projectNotFound` remains unchanged; protocol fixture tests prove no progress message/case; Windows compile gating does not advertise materialization. |

No timing-only sleep is an assertion. Use barriers, injected syscalls/resolvers, child-process pipes,
or existing eventually helpers with a bounded diagnostic.

## 6. Copy-paste dispatch map and frozen cross-worker contracts

No worker commits. Every command is foreground and every Git inspection uses
`git --no-optional-locks`. Workers 1–3 may run in parallel against the frozen interfaces below.
Worker 4 starts after their implementation names are present. The verifier and independent reviewer
then run sequentially. A worker edits only the listed file/region; a newly discovered seam is a
rescoping request, not permission to tidy adjacent code.

### Worker 1 — custody and project-key stores

#### Editable paths and owned regions

- `Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift` — own the new
  `HydrangeaKeyReadDiagnostic` and `HydrangeaAdvisoryDirectoryLock` declarations;
  `HydrangeaKeyCustody.Coordinator` lock ordering; `heldKeySlots`; both `key(for:)` overloads;
  `lookupKey`; `readKeyFile`; and key-file persistence, suppression, purge, and descriptor-bound
  enumeration helpers. Do not edit unrelated escrow/key-generation policy.
- `hydrangea/Sources/HydrangeaCore/HydrangeaKeyCustody.swift` — exact semantic twin of the preceding
  owned regions.
- `Sources/NucleicCore/Hydrangea/HydrangeaProjectKeyBundleStore.swift` — own
  `HydrangeaRunnerProjectKeyStore.withProcessLock`, all runner-store methods that call it,
  `HydrangeaProjectKeyProducerInventory.withProcessLock`, and all inventory methods that call it.
  Preserve the existing JSON schema and preflight token format.
- `hydrangea/Sources/HydrangeaCore/HydrangeaProjectKeyBundleStore.swift` — exact semantic twin of
  the preceding owned regions.
- `Sources/NucleicCore/Hydrangea/HydrangeaService.swift` — own only custody `key(for:)` closures or
  direct probes in initialization, capture/restore, `projectKeyBundle(producerDeviceID:)`,
  decryptable-key inventory, and GC/capture eligibility, so they supply a secret-free diagnostic
  sink. No capture algorithm, budget, head, or cadence edit.
- `hydrangea/Sources/HydrangeaCore/HydrangeaService.swift` — exact semantic twin of the preceding
  owned regions.
- `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterialization.swift` — own only custody probes
  and key-provider closures inside `HydrangeaService.materializeProject`, `verifyAppliedPin`, and
  `redirtyMaterializedWorktree`. Worker 2 owns `HydrangeaProjectMaterializer.ensureRepository`.
- `hydrangea/Sources/HydrangeaCore/HydrangeaProjectMaterialization.swift` — exact semantic twin of
  the preceding owned regions.
- `Tests/NucleicHydrangeaTests/HydrangeaKeyCustodyTests.swift` — own the new tests named below.
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaKeyCustodyTests.swift` — exact semantic twin.
- `Tests/NucleicHydrangeaTests/HydrangeaProjectKeyBundleStoreTests.swift` — own the new tests named
  below and extensions to the existing concurrent-store cases only.
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaProjectKeyBundleStoreTests.swift` — exact semantic
  twin.
- `Tests/NucleicHydrangeaTests/HydrangeaServiceTests.swift` — own only
  `projectKeyBundlePropagatesExportFailures` and new custody-diagnostic cases. Worker 2 owns the
  budget cases.
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaServiceTests.swift` — exact semantic twin of that
  region split.
- `Tests/NucleicHydrangeaTests/HydrangeaProjectMaterializationTests.swift` — own only new
  custody-diagnostic cases for the three service methods named above. Worker 2 owns receiver-URL
  cases.
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaProjectMaterializationTests.swift` — exact semantic
  twin of that region split.

Worker 1 creates no new file.

#### Frozen API and errors

Worker 1 lands these exact public declarations in both custody twins:

```swift
public struct HydrangeaKeyReadDiagnostic: Error, Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case startupLatched
        case suppressionUnreadable
        case directoryIdentityChanged
        case directoryLockUnavailable
        case unsafeKeyFile
        case malformedKeyFile
        case recoveryFailed
        case persistenceFailed
    }

    public let projectUUID: UUID
    public let generation: UInt64
    public let reason: Reason
}

public func key(
    for uuid: UUID,
    onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil
) -> HydrangeaCrypto.ProjectKey?

public func key(
    for uuid: UUID,
    generation: UInt64,
    onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil
) -> HydrangeaCrypto.ProjectKey?
```

The eight `Reason` cases above are exhaustive for this slice. Ordinary absence, quarantine, and
durable suppression remain nil-without-diagnostic. Each actual failure calls `onFailure` exactly
once after releasing the coordinator lock. Existing call sites source-compile because the callback
defaults nil. Worker 4 consumes these exact names in documentation; no other implementation worker
calls the API from its owned region.

Worker 1 also lands the internal signature from §1.1:

```swift
static func withLock<T>(
    directory: URL,
    mode: HydrangeaAdvisoryDirectoryLock.Mode,
    diagnose: @Sendable (HydrangeaAdvisoryDirectoryLock.Diagnostic) -> Void,
    _ body: (Int32) throws -> T
) throws -> T
```

Its only fallback diagnostic is
`unsupportedSingleDaemonFallback(canonicalDirectory:errno:)`; every other lock/open/identity error
throws and leaves state fail-closed. It is internal and consumed only by Worker 1's custody/store
regions.

#### Owned tests

- `HydrangeaKeyCustodyTests` in both paths:
  `descriptorBoundReadRejectsAReplacedKeyInode`,
  `descriptorBoundReadRejectsSymlinkAndNonRegularFiles`,
  `descriptorBoundReadRejectsUnsafeOwnerOrMode`,
  `descriptorBoundReadRejectsMalformedLength`,
  `descriptorBoundReadRejectsAReplacedKeysDirectory`,
  `advisoryDirectoryLockSerializesAnotherProcess`,
  `advisoryDirectoryLockRetriesEINTRAndDiagnosesUnsupportedFallbackOnce`, and
  `keyReadDiagnosticsDistinguishFailureFromAbsenceAndRunAfterUnlock`.
- `HydrangeaProjectKeyBundleStoreTests` in both paths:
  `runnerStoreCrossProcessMergeRetainsBothProducers`,
  `producerInventoryCrossProcessRevokeAndRecordDoNotLoseState`, and
  `advisoryLockFailureLeavesStoreUnchanged`.
- `HydrangeaServiceTests` in both paths: extend
  `projectKeyBundlePropagatesExportFailures`; add
  `projectKeyBundleReportsTypedCustodyReadFailure` and
  `decryptableInventoryReportsTypedCustodyReadFailure`.
- `HydrangeaProjectMaterializationTests` in both paths:
  `materializationReportsTypedCustodyReadFailure`,
  `appliedPinVerificationReportsTypedCustodyReadFailure`, and
  `redirtyReportsTypedCustodyReadFailure`.

#### Worker gate commands

Run in a scratch Linux container with a 30-minute build/full-suite timeout and 15-minute filtered
timeouts:

```bash
swift build --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w1
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w1 --filter HydrangeaKeyCustodyTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w1 --filter HydrangeaProjectKeyBundleStoreTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w1 --filter HydrangeaServiceTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w1 --filter HydrangeaProjectMaterializationTests
python3 tools/hydrangea-purity/check.py
git --no-optional-locks diff --check
git --no-optional-locks status --short
```

### Worker 2 — receiver URLs, process teardown, budgets, test serialization, and gate removal

#### Editable paths and owned regions

- `Sources/NucleicProtocol/Sync/TransferMessages.swift` — own
  `ProjectDescriptor.validatedCloneURL`, new `receiverCloneURL`, and their private URL/scp parser
  helpers only. Do not change DTO fields or coding.
- `hydrangea/Sources/HydrangeaProtocol/Sync/TransferMessages.swift` — exact semantic twin.
- `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterialization.swift` — own only
  `HydrangeaProjectMaterializer.ensureRepository`, specifically its optional origin-configuration
  validation. Worker 1 owns the three `HydrangeaService` extension methods later in the file.
- `hydrangea/Sources/HydrangeaCore/HydrangeaProjectMaterialization.swift` — exact semantic twin of
  that function split.
- `Sources/NucleicCore/AppStore.swift` — own only `cloneFallbackForMaterialization`,
  `createProject`, and `canMaterializeProjectsHere`. Worker 3 owns the root-probe, startup, and
  credential-revocation regions.
- `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterializationBuildGate.swift` — delete the whole
  file.
- `hydrangea/Sources/HydrangeaCore/HydrangeaProjectMaterializationBuildGate.swift` — delete the
  whole file.
- `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift` — own
  `HydrangeaProjectHistoryCaptureBudget`, `ProjectHistoryCaptureMeter`, and direct references to
  `maxUniqueObjects`/`uniqueObjects` only.
- `hydrangea/Sources/HydrangeaCore/HydrangeaSnapshotter.swift` — exact semantic twin.
- `Sources/NucleicCore/Git/GitRunner.swift` — own POSIX launch/wait/termination internals used by
  `run`, `runRedirected`, and `runStreamingInput`; delete POSIX `captureTree`/`signalTree`. Preserve
  public methods, managed-credential behavior, batching, PATH resolution, and Windows behavior.
- `hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift` — own the equivalent POSIX internals;
  preserve its intentional standalone differences.
- `Tests/NucleicCoreTests/Support.swift` — own only
  `SerializedHydrangeaNodeOverrideTrait`, its nested `Gate`, and test-only gate cases placed beside
  it.
- `Tests/NucleicProtocolTests/HydrangeaWireTests.swift` — own receiver-clone/IPv6 tests only.
- `hydrangea/Tests/HydrangeaProtocolTests/HydrangeaWireTests.swift` — exact semantic twin.
- `Tests/NucleicHydrangeaTests/HydrangeaProjectMaterializationTests.swift` — own only new
  receiver-normalized origin tests. Worker 1 owns custody-diagnostic cases.
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaProjectMaterializationTests.swift` — exact semantic
  twin of that split.
- `Tests/NucleicHydrangeaTests/HydrangeaSnapshotRestoreTests.swift` — own only budget initializer
  renames and `sharedBudgetCountsTraversalsAcrossRefsNotGlobalUniqueObjects`.
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaSnapshotRestoreTests.swift` — exact semantic twin.
- `Tests/NucleicHydrangeaTests/HydrangeaServiceTests.swift` — own only budget initializer renames in
  `anUnchangedBudgetRefusalUsesTheRefFingerprintAndBacksOff`,
  `anElapsedBudgetRefusalRetriesWithoutARefChange`, and direct helper construction. Worker 1 owns
  custody-diagnostic cases.
- `hydrangea/Tests/HydrangeaCoreTests/HydrangeaServiceTests.swift` — exact semantic twin of that
  split.
- `Tests/NucleicCoreTests/AppStoreProjectMaterializationTests.swift` — own only
  `cloneFallbackPassesReceiverNormalizedScpURLToGit` and
  `createProjectPassesReceiverNormalizedScpURLToGit`, plus their fixture helpers.
- `Tests/NucleicCoreTests/AppStoreMeshDispatchOfferTests.swift` — own only
  `localMaterializationCapabilityRequiresTheWholeRuntime`, renamed/extended platform assertions,
  and no scorer tests.
- `Tests/NucleicCoreTests/GitRunnerTimeoutTests.swift` — own the complete timeout/cancellation suite.
- `hydrangea/Tests/HydrangeaCoreTests/GitRunnerTimeoutTests.swift` — **new file**, semantic test twin
  of the preceding suite with only the required module-import difference.
- `tools/hydrangea-convergence/check.py` — own only removal of
  `HydrangeaProjectMaterializationBuildGate.swift` from `CORE_FILES`, addition of the standalone
  timeout test to `core tests`' `hydrangea_ignored` with an explicit-mapping comment, one
  `EXPLICIT_FILE_MAPPINGS` entry pairing it to
  `Tests/NucleicCoreTests/GitRunnerTimeoutTests.swift`, its exact import pin/rename, and
  `EXPECTED_GROUP_COUNTS["core sources"] = 20`.
- `tools/hydrangea-convergence/README.md` — own only the manifest/count prose: core sources 20;
  relocated Core helpers/codecs/tests 10; total mapped 328; checker total 339; exclusions 11.

#### Frozen API and errors

Worker 2 lands this exact additive protocol API in both `TransferMessages.swift` copies:

```swift
public static func receiverCloneURL(_ raw: String) -> String?
```

It returns nil for every `validatedCloneURL` refusal. It returns scheme URLs and explicit-user scp
forms unchanged, and converts only a validated userless scp form from `host:path` to
`git@host:path`. Worker 2's `ensureRepository`, `cloneFallbackForMaterialization`, and
`createProject` consume it. Worker 4 consumes the name/semantics in docs. No new error type or wire
field is added.

Worker 2 also lands this exact source-breaking correction in both snapshotter twins:

```swift
public struct HydrangeaProjectHistoryCaptureBudget: Sendable, Equatable {
    public let maxTraversedObjects: UInt64
    public let maxExpandedObjectBytes: UInt64
    public let maxSingleObjectBytes: UInt64
    public let maxCiphertextBytes: UInt64
    public let maxSegments: UInt32
    public let maxElapsedSeconds: UInt64

    public init(
        maxTraversedObjects: UInt64,
        maxExpandedObjectBytes: UInt64,
        maxSingleObjectBytes: UInt64,
        maxCiphertextBytes: UInt64,
        maxSegments: UInt32,
        maxElapsedSeconds: UInt64
    )
}
```

There is no deprecated `maxUniqueObjects` alias. `.standard.maxTraversedObjects` remains
2,000,000 and budget refusal remains
`HydrangeaProjectCaptureError.Ineligibility.historyCaptureBudgetExceeded(dimension:.objectCount,
limit:observedAtLeast:)`. Worker 4 consumes the corrected name. GitRunner keeps its existing public
API and `GitError` cases; process-group setup failure maps to `.spawnFailed`, timeout stays
`.timedOut`, and caller cancellation stays `CancellationError`.

#### Owned tests

- `HydrangeaWireTests` in both protocol-test paths:
  `receiverCloneURLAddsGitUserToBareScpForm`,
  `receiverCloneURLPreservesExplicitUserAndSchemeURLs`,
  `compressedIPv6URLIsValidButLoopbackIsNotPublishable`, and
  `extRemoteHelperIsRejectedOnlyAtTheHelperSchemePosition`.
- `HydrangeaProjectMaterializationTests` in both Core-test paths:
  `materializationOriginUsesReceiverNormalizedScpURL`.
- `HydrangeaSnapshotRestoreTests` in both Core-test paths:
  `sharedBudgetCountsTraversalsAcrossRefsNotGlobalUniqueObjects`.
- `HydrangeaServiceTests` in both Core-test paths: the two existing budget cases named above and
  every compile-site rename only; no custody diagnostic behavior.
- `AppStoreProjectMaterializationTests` at the monorepo path: the two receiver-normalization cases
  named above.
- `AppStoreMeshDispatchOfferTests` at the monorepo path: the existing
  `localMaterializationCapabilityRequiresTheWholeRuntime`, updated to require true on macOS/Linux
  only after every live conjunct and false on unsupported platforms.
- `GitRunnerTimeoutTests` at the monorepo and new standalone paths: retain
  `hungCommandIsKilledAtTheDeadline`, `cancellationKillsTheChildAndThrows`,
  `wellBehavedCommandIsUntouchedByTheBound`, and
  `cancellingAStreamingWriteReapsTheChildsDescendants`; add
  `timedOutGroupKillsReparentedDescendantsWithoutTouchingUnrelatedProcess`,
  `cancelledRedirectedRunKillsItsProcessGroup`, and
  `streamingProducerFailureKillsItsProcessGroup`.
- `SerializedHydrangeaNodeOverrideTrait` test-only cases in `Support.swift`:
  `nodeOverrideGateHandsOffInFIFOOrder`,
  `nodeOverrideGateCancellationDoesNotLeakOwnership`, and
  `nodeOverrideGateClearsBeforeResumingNextScope`.

#### Worker gate commands

Portable leg in a scratch Linux container:

```bash
swift build --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w2-linux
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w2-linux --filter HydrangeaWireTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w2-linux --filter GitRunnerTimeoutTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w2-linux --filter HydrangeaProjectMaterializationTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w2-linux --filter HydrangeaSnapshotRestoreTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-w2-linux --filter HydrangeaServiceTests
```

Darwin leg in the isolated macOS VM, with a 30-minute build timeout and 20-minute filtered
timeouts:

```bash
set -o pipefail
swift build --build-tests --scratch-path /tmp/nucleic-slice6-w2-darwin 2>&1 | tee /tmp/nucleic-slice6-w2-build.log
w2_build_status=${PIPESTATUS[0]}
test "$w2_build_status" -eq 0
! rg -n 'error:|fatal error:' /tmp/nucleic-slice6-w2-build.log
swift test --scratch-path /tmp/nucleic-slice6-w2-darwin --filter GitRunnerTimeoutTests
swift test --scratch-path /tmp/nucleic-slice6-w2-darwin --filter AppStoreProjectMaterializationTests
swift test --scratch-path /tmp/nucleic-slice6-w2-darwin --filter AppStoreMeshDispatchOfferTests
swift test --scratch-path /tmp/nucleic-slice6-w2-darwin --no-parallel --filter AppStoreHydrangeaNodeLifecycleTests
```

Then:

```bash
rg -n 'HydrangeaProjectMaterializationBuildGate|maxUniqueObjects|uniqueObjects' Sources hydrangea Tests docs
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
git --no-optional-locks diff --check
git --no-optional-locks status --short
```

The first `rg` must have no code/doc identifier hits; review ordinary English prose separately. The
worker-level convergence run may observe another active worker's incomplete twin and is not the
acceptance result; §7.4 after integration is authoritative.

### Worker 3 — physical-root proof and crash-durable tombstone intent

#### Editable paths and owned regions

- `Sources/NucleicCore/Storage/StorageDomain.swift` — own `StorageVolumeIdentity`,
  `stableVolumeIdentity`, Linux mount/by-id discovery, Darwin IORegistry media UUID discovery, and
  new pure alias-selection helpers only. Do not edit root-authority contents or relocation methods.
- `Sources/NucleicCore/Storage/StorageLocationPreflight.swift` — own only construction and carriage
  of the overridden-root `StorageVolumeIdentity.Resolution` and the unprobeable diagnostic caused
  by missing physical identity. Do not change default-root classification.
- `Sources/NucleicCore/Persistence/SessionMetadataStore.swift` — own the new
  `ProjectKeyTombstoneRetryPersistenceError` declaration and the two v52 protocol requirements only.
- `Sources/NucleicCore/Persistence/GRDBMetadataStore.swift` — own only migration
  `v52-project-key-tombstone-retry`, strict row read/write/delete helpers, and implementations of
  the two v52 protocol methods.
- `Sources/NucleicCore/AppStore.swift` — own only `ProjectKeyMaterialRootProbe`,
  `probeProjectKeyMaterialRoot`, `retryProjectKeyQuarantineAtStartup`,
  `pendingCredentialTombstones`, `projectKeyTombstonePersistencePending`,
  `applyCredentialRevocation`, and the existing coalesced retry call that re-enters those methods.
  Worker 2 owns `cloneFallbackForMaterialization`, `createProject`, and
  `canMaterializeProjectsHere`.
- `Tests/NucleicCoreTests/StorageLocationTests.swift` — own the physical-identity tests below and
  fixture constructor updates required by the new nonoptional identity field.
- `Tests/NucleicCoreTests/CredentialMeshTests.swift` — own only the
  `HydrangeaProjectKeyPurgeTests` suite and its fixture helpers for physical-root/v52 cases; do not
  edit unrelated credential suites.
- `Tests/NucleicCoreTests/GRDBMetadataStoreTests.swift` — own only the v52 tests below and local
  database corruption helpers they require.

Worker 3 creates no new file and has no standalone Hydrangea twin: Storage/AppStore/GRDB are
monorepo-only by design.

#### Frozen API and errors

Worker 3 lands these exact public declarations in `SessionMetadataStore.swift`:

```swift
public enum ProjectKeyTombstoneRetryPersistenceError: Error, Sendable, Equatable {
    case malformedState
    case unexpectedKind(String)
    case verificationFailed
}

func pendingProjectKeyCredentialTombstone() async throws -> CredentialTombstone?
func setPendingProjectKeyCredentialTombstone(
    _ tombstone: CredentialTombstone?
) async throws
```

Nil from the getter means no row. `malformedState` includes duplicate/invalid singleton shape,
invalid/non-finite date, or undecodable fields; `unexpectedKind` carries only the unexpected raw
kind; `verificationFailed` means the transactional write/delete did not read back exactly.
Underlying database I/O errors continue to propagate. Worker 3's AppStore regions consume both
methods. Worker 2 consumes no persistence API; its readiness property consumes the existing
`projectKeyTombstonePersistencePending` state that Worker 3 derives from v52. Worker 4 consumes the
names and semantics in docs.

The internal storage identity becomes:

```swift
let physicalDeviceID: String

init(
    deviceNumber: UInt64,
    volumeUUID: String,
    physicalDeviceID: String,
    linuxMountProvenance: LinuxMountProvenance? = nil
)
```

It is consumed by synthesized equality, preflight, and Worker 3's AppStore root probe. There is no
persistent schema field for it.

#### Owned tests

- `StorageLocationTests`:
  `overriddenRootPhysicalIdentityRejectsBitIdenticalFilesystemClone`,
  `linuxByIDSelectionPrefersStableAliasesDeterministically`,
  `linuxByIDSelectionMatchesTheMountedPartition`,
  `darwinMediaUUIDParticipatesInVolumeIdentity`, and
  `missingPhysicalIdentityMakesOnlyAnOverrideUnprobeable`.
- `HydrangeaProjectKeyPurgeTests` inside `CredentialMeshTests.swift`:
  `bitIdenticalCloneKeepsCleanupPendingAndStartupLatched`,
  `wholeKindTombstoneIntentSurvivesCrashBeforeDrain`,
  `wholeKindTombstoneIntentSurvivesCrashAfterPurgeBeforeLedger`,
  `wholeKindTombstoneIntentSurvivesCrashAfterLedgerBeforeIntentClear`,
  `startupIntentRefusesLandingAndMaterializationUntilRetryCompletes`, and
  `failedIntentPersistenceAbortsBeforePurge`.
- `GRDBMetadataStoreTests`:
  `projectKeyTombstoneRetryRoundTripsAndSurvivesReopen`,
  `projectKeyTombstoneRetryMergeNeverMovesBackward`,
  `malformedProjectKeyTombstoneRetryFailsClosed`,
  `unexpectedProjectKeyTombstoneKindFailsClosed`, and
  `clearingProjectKeyTombstoneRetryVerifiesAbsence`.

#### Worker gate commands

Run in the isolated macOS VM with a 30-minute build timeout and 20-minute filtered timeouts:

```bash
set -o pipefail
swift build --build-tests --scratch-path /tmp/nucleic-slice6-w3-darwin 2>&1 | tee /tmp/nucleic-slice6-w3-build.log
w3_build_status=${PIPESTATUS[0]}
test "$w3_build_status" -eq 0
! rg -n 'error:|fatal error:' /tmp/nucleic-slice6-w3-build.log
swift test --scratch-path /tmp/nucleic-slice6-w3-darwin --filter StorageLocationTests
swift test --scratch-path /tmp/nucleic-slice6-w3-darwin --filter GRDBMetadataStoreTests
swift test --scratch-path /tmp/nucleic-slice6-w3-darwin --filter HydrangeaProjectKeyPurgeTests
swift test --scratch-path /tmp/nucleic-slice6-w3-darwin --filter HydrangeaProvisionRedrainTests
rg -n 'v52-project-key-tombstone-retry|pendingProjectKeyCredentialTombstone' Sources/NucleicCore Tests/NucleicCoreTests
git --no-optional-locks diff --check
git --no-optional-locks status --short
```

Suspend the VM immediately after the last Darwin command.

### Worker 4 — reference docs and accepted design-history archive

#### Editable paths and owned regions

- `SCRATCH-hydrangea-materialize-design.md` — consume the whole file, then remove it only after the
  promoted reference exists.
- `docs/HYDRANGEA_MATERIALIZATION.md` — **new file**; whole file, structured exactly as §3.1.
- `docs/HYDRANGEA_SHARDING.md` — only §§4.3, 6.6, 7.3, 8.1, 8.6, 9, 13, and 16.
- `hydrangea/docs/HYDRANGEA_SHARDING.md` — the same semantic sections in the standalone twin.
- `docs/HYDRANGEA_QUEUE.md` — only §§2, 3, 5, and 6.
- `hydrangea/docs/HYDRANGEA_QUEUE.md` — the same semantic sections in the standalone twin.
- `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` — only §5.6 and §10.7.
- `docs/AGENT_RESUSCITATION.md` — only §5 item 3 and §6.3.
- `docs/HYDRANGEA_RUNNER.md` — only §0, the project-key material in §6, and the relevant status,
  risk, and handoff bullets in §§9–11.
- `SCRATCH-slice1-spec.md` — move whole file to
  `docs/design-history/hydrangea-materialization/SLICE_1_CONTRACT.md`.
- `SCRATCH-slice2-spec.md` — move whole file to
  `docs/design-history/hydrangea-materialization/SLICE_2_CONTRACT.md`.
- `SCRATCH-slice3-spec.md` — move whole file to
  `docs/design-history/hydrangea-materialization/SLICE_3_CONTRACT.md`.
- `SCRATCH-slice4-spec.md` — move whole file to
  `docs/design-history/hydrangea-materialization/SLICE_4_CONTRACT.md`.
- `SCRATCH-slice5-spec.md` — move whole file to
  `docs/design-history/hydrangea-materialization/SLICE_5_CONTRACT.md`.
- `docs/design-history/hydrangea-materialization/README.md` — **new file**; historical/non-normative
  banner, the five frozen commit IDs, and a link to `docs/HYDRANGEA_MATERIALIZATION.md`.

Worker 4 does not edit `SCRATCH-slice6-spec.md`, source, tests, convergence tooling, fixture files,
or unrelated prose.

#### Consumed APIs and tests

Worker 4 lands no code API and owns no executable test. It consumes these names after Workers 1–3
land them: `HydrangeaKeyReadDiagnostic`,
`unsupportedSingleDaemonFallback(canonicalDirectory:errno:)`,
`ProjectDescriptor.receiverCloneURL(_:)`, `maxTraversedObjects`,
`ProjectKeyTombstoneRetryPersistenceError`,
`pendingProjectKeyCredentialTombstone()`, and `physicalDeviceID`. It must document the exact
semantics without copying implementation-only error text.

The promoted reference is the normative replacement for the scratch design. The five moved
contracts remain byte-identical except for an optional historical banner added in the new README,
not inside each contract.

#### Worker gate commands

```bash
test -f docs/HYDRANGEA_MATERIALIZATION.md
test -f docs/design-history/hydrangea-materialization/README.md
test -f docs/design-history/hydrangea-materialization/SLICE_1_CONTRACT.md
test -f docs/design-history/hydrangea-materialization/SLICE_2_CONTRACT.md
test -f docs/design-history/hydrangea-materialization/SLICE_3_CONTRACT.md
test -f docs/design-history/hydrangea-materialization/SLICE_4_CONTRACT.md
test -f docs/design-history/hydrangea-materialization/SLICE_5_CONTRACT.md
test ! -e SCRATCH-hydrangea-materialize-design.md
test ! -e SCRATCH-slice1-spec.md
test ! -e SCRATCH-slice2-spec.md
test ! -e SCRATCH-slice3-spec.md
test ! -e SCRATCH-slice4-spec.md
test ! -e SCRATCH-slice5-spec.md
rg -n 'HydrangeaProjectMaterializationBuildGate|maxUniqueObjects' docs hydrangea/docs
rg -n 'SCRATCH-(hydrangea-materialize-design|slice[1-5]-spec)' docs hydrangea/docs README.md hydrangea/README.md
git --no-optional-locks diff --check
git --no-optional-locks status --short
```

The first `rg` must return no hits. The second may hit historical contract bodies only, never an
active link. Review both sharding/queue twins semantically; their line offsets and standalone front
matter need not become byte-identical.

### Shared-file region split

Only these files are intentionally touched by two workers:

| File pair/file | Worker 1 region | Worker 2 region | Worker 3 region |
|---|---|---|---|
| `Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterialization.swift` and `hydrangea/Sources/HydrangeaCore/HydrangeaProjectMaterialization.swift` | Custody probes/key-provider closures in `HydrangeaService.materializeProject`, `verifyAppliedPin`, and `redirtyMaterializedWorktree` only | `HydrangeaProjectMaterializer.ensureRepository` only | none |
| `Tests/NucleicHydrangeaTests/HydrangeaProjectMaterializationTests.swift` and `hydrangea/Tests/HydrangeaCoreTests/HydrangeaProjectMaterializationTests.swift` | New typed-custody-diagnostic tests only | New receiver-normalized-origin test only | none |
| `Tests/NucleicHydrangeaTests/HydrangeaServiceTests.swift` and `hydrangea/Tests/HydrangeaCoreTests/HydrangeaServiceTests.swift` | `projectKeyBundlePropagatesExportFailures` and new typed-custody-diagnostic tests only | Existing budget initializer spellings and traversal-count test only | none |
| `Sources/NucleicCore/AppStore.swift` | none | `cloneFallbackForMaterialization`, `createProject`, and `canMaterializeProjectsHere` only | `ProjectKeyMaterialRootProbe`, `probeProjectKeyMaterialRoot`, `retryProjectKeyQuarantineAtStartup`, pending tombstone fields, `applyCredentialRevocation`, and its coalesced retry call only |

No other source, test, tool, or documentation file is shared. Workers make surgical patches and do
not reformat a shared file. If a compiler-driven edit crosses one of these function boundaries, stop
and rescope it before editing.

### New/deleted/moved files and convergence accounting

| Worker | Change | Convergence action |
|---|---|---|
| 1 | No new/deleted file; internal helper stays inside both existing custody twins. | None; existing pairs must remain PASS. |
| 2 | Add `hydrangea/Tests/HydrangeaCoreTests/GitRunnerTimeoutTests.swift`; delete both `HydrangeaProjectMaterializationBuildGate.swift` files. | Remove the gate from `CORE_FILES`; mark the new standalone test as scanned-but-explicitly-mapped; add its `EXPLICIT_FILE_MAPPINGS` pair to `Tests/NucleicCoreTests/GitRunnerTimeoutTests.swift` with only the exact import normalization. Set core sources 20 and README relocated helpers/codecs/tests 10. Net totals remain 328 mapped / 339 checked / 11 exclusions. |
| 3 | No new file; add GRDB migration/table and declarations within existing monorepo files. | None; these monorepo-only paths are outside twin mapping. |
| 4 | Add `docs/HYDRANGEA_MATERIALIZATION.md` and `docs/design-history/hydrangea-materialization/README.md`; move five slice specs to the five exact archive paths; remove the promoted scratch design source. | None; docs are deliberately excluded. Do not change `DELIBERATE_EXCLUSIONS`. |

### Recommended dispatch order

1. **Dispatch Workers 1, 2, and 3 in parallel.** Their cross-worker interfaces are frozen above.
   The four shared-file cases are split by named functions/test cases, so no worker needs a
   placeholder from another. Give Worker 1 `/tmp/nucleic-slice6-w1`, Worker 2 distinct Linux and
   Darwin scratch paths, and Worker 3 its own Darwin scratch path.
2. **Dispatch Worker 4 after Workers 1–3 finish.** Documentation consumes their final public names
   and removes/moves the scratch inputs; starting it earlier risks documenting a renamed API or
   moving a contract an implementation worker is still consulting.
3. **Dispatch the verifier after Worker 4.** It runs §7 exactly and makes no product repair. The
   post-integration convergence result, not a worker-level run during concurrent edits, is
   authoritative.
4. **Dispatch the independent reviewer only after every gate is green.** It audits the security,
   ABI, platform, twin, transfer/non-goal, and documentation contracts. Any finding returns to the
   owner listed above; verifier/reviewer do not perform opportunistic edits.

### Verifier — read-only except a failure report

Run §7 in order, in foreground, with distinct scratch paths and hard tool-level timeouts. Record
complete commands, exit status, duration, the Darwin build-log grep result, convergence summary,
purity result, fixture diff, and final status. Do not repair failures or edit product files; route
each failure to its owning worker.

### Independent reviewer — read-only

Audit the resulting diff against §§1–4, with special attention to descriptor/path TOCTOU, lock
order and fallback errno scope, callback-after-unlock, v52 clear ordering, default-root versus
override proof, process-group creation before exec, accidental publication of `git@`, exact IPv6
loopback filtering, Windows capability false, and unchanged transfer/protocol ABI. Confirm the two
close-by-audit code obligations and the five accepted convergence drifts. No opportunistic cleanup.

## 7. Mandatory gate order

A later green gate never waives an earlier failure. All invocations are foreground. Use tool-level
hard timeouts; do not pipe a quiet build through `tail`.

### 7.1 Standalone Linux first

In one scratch Linux container, mounted at this worktree, use a container-local scratch path. Hard
timeout: 30 minutes for build/full test and 15 minutes per filtered suite.

```bash
swift build --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux --filter HydrangeaKeyCustodyTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux --filter HydrangeaProjectKeyBundleStoreTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux --filter HydrangeaWireTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux --filter GitRunnerTimeoutTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux --filter HydrangeaSnapshotRestoreTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux --filter HydrangeaServiceTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux --filter HydrangeaWireLoopbackTests
swift test --package-path hydrangea --scratch-path /tmp/nucleic-slice6-linux
```

### 7.2 Darwin compile-all, then grep, before tests

Run through the isolated macOS VM with a 30-minute hard timeout. Capture the full combined log and
preserve the build exit status.

```bash
set -o pipefail
swift build --build-tests --scratch-path /tmp/nucleic-slice6-darwin 2>&1 | tee /tmp/nucleic-slice6-build.log
build_status=${PIPESTATUS[0]}
test "$build_status" -eq 0
! rg -n 'error:|fatal error:' /tmp/nucleic-slice6-build.log
```

Stop if the build is nonzero or the grep finds a match, even if SwiftPM emitted a misleading final
line. Suspend the macOS VM whenever it is not actively running a Darwin command.

### 7.3 Darwin targeted suites

Hard timeout: 20 minutes per ordinary suite, 40 minutes for the lifecycle suite. Run at minimum:

```bash
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter ProtocolABIFixtureTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaWireTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter GitRunnerTimeoutTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaKeyCustodyTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaProjectKeyBundleStoreTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter StorageLocationTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter GRDBMetadataStoreTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaProjectKeyPurgeTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaSnapshotRestoreTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaServiceTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaProjectMaterializationTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter AppStoreProjectMaterializationTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaProvisionRedrainTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaWireLoopbackTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --filter HydrangeaMaterializationMacVerticalSliceTests
swift test --scratch-path /tmp/nucleic-slice6-darwin --no-parallel --filter AppStoreHydrangeaNodeLifecycleTests
```

Then run the complete Darwin suite in foreground with a 60-minute hard timeout. Parallel discovery
is intentional here: it validates the fixed cross-suite override gate.

```bash
swift test --scratch-path /tmp/nucleic-slice6-darwin
```

### 7.4 Convergence

Run:

```bash
python3 tools/hydrangea-convergence/check.py
```

Because one passing build-gate source mapping is removed and one passing relocated timeout-test
mapping is added, the accepted post-slice-6 result remains exactly:

```text
SUMMARY 334 PASS, 5 DRIFT, 339 checked (0 missing, 3 unmapped); 11 documented exclusions
```

The only five drifts remain:

1. `WireMessageTests.swift` protocol-test pair;
2. `MeshDispatchSyncTests.swift` mesh-test pair;
3. standalone `HydrangeaCoreTests/HydrangeaExpectations.swift` unmapped;
4. monorepo `NucleicHydrangeaTests/HydrangeaExpectations.swift` unmapped; and
5. standalone `HydrangeaNodeTests/HydrangeaExpectations.swift` unmapped.

If this slice deliberately fixes one of those five, update the reviewed baseline to the exact lower
DRIFT count; otherwise any result other than exactly five is a failure. No sixth drift, missing
mapping, new unmapped file, or twelfth exclusion is accepted.

### 7.5 Purity

```bash
python3 tools/hydrangea-purity/check.py
```

Require success. In particular, protocol/core portability must not acquire AppStore, GRDB, IOKit,
or product-layer imports; Darwin IORegistry work stays in monorepo storage code.

### 7.6 Patch hygiene and concurrent re-sampling

```bash
git --no-optional-locks diff --check
git --no-optional-locks status --short
git --no-optional-locks diff --stat 6e2b95abde
```

Re-run status/diff if concurrent output is inconsistent. No build output, temporary lock probe,
fixture binary, or generated URL credential belongs in the patch.

### 7.7 Frozen fixtures and wire surface

```bash
git --no-optional-locks diff --exit-code 6e2b95abde -- fixtures/protocol-abi hydrangea/fixtures/protocol-abi
rg -n 'case .*materializ.*progress|HostMsg.*progress' Sources/NucleicProtocol hydrangea/Sources/HydrangeaProtocol
```

The fixture diff must be empty. The second command must find no new progress case. Audit the frozen
stream, payload, cast, ref, credential-kind, owner/key-generation, capability, acquisition, and
journal raw strings from slices 1–5 byte-for-byte.

### 7.8 README and inventory counts

The convergence README and checker must agree after the mapping swap:

- core sources: **20** (was 21; build-gate file removed);
- relocated Hydrangea Core helpers/codecs/tests: **10** (was 9; timeout test added explicitly);
- total mapped files: **328** (unchanged);
- checker total: **339** (unchanged);
- documented exclusions: **11** (unchanged).

Also require all five history files plus their README, exactly one normative
`docs/HYDRANGEA_MATERIALIZATION.md`, no active link to a root `SCRATCH-slice1`–`slice5`, and no
remaining `HydrangeaProjectMaterializationBuildGate` or `maxUniqueObjects` spelling.

## 8. Owner decisions

The owner accepts every §1 triage decision and the §3 archival option. They are binding:

- archive the five completed slice contracts rather than delete them;
- defer fleet rotation and old-generation retirement to the two named, ordered follow-ups;
- keep transfer and progress wire unchanged;
- keep Windows materialization disabled; and
- fail an overridden root closed when physical identity is unavailable.

No owner decision remains open and no implementation worker may reopen these choices.
