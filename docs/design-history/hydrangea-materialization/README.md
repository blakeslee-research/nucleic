# Hydrangea project materialization — design history (frozen)

> **Historical. Non-normative. Do not treat anything in this directory as current behavior.**
>
> These are the slice contracts exactly as they were written *before* each slice was
> implemented. They are preserved for provenance — why a decision went the way it did, what the
> alternatives were, what each slice promised to land — and they are frozen: they were **not**
> updated to match what shipped, and in places they describe names, budgets, and gates that the
> implementation changed or deleted.
>
> **The single normative reference for how project materialization actually works is
> [docs/HYDRANGEA_MATERIALIZATION.md](../../HYDRANGEA_MATERIALIZATION.md).** If this directory and
> that document disagree, that document wins, and this one is simply old. Never cite a file here
> as the current contract, and never "fix" a contract here to match the code — the whole value of
> the archive is that it records what was believed at the time.

## What shipped, and where it was frozen

Each contract was frozen at the commit that completed its slice. The commit is the authoritative
snapshot of that slice's as-built code; the contract beside it is the intent it was built against.

| Contract | Slice | Frozen at commit |
| --- | --- | --- |
| [SLICE_1_CONTRACT.md](SLICE_1_CONTRACT.md) | 1 | `ac7c00751` |
| [SLICE_2_CONTRACT.md](SLICE_2_CONTRACT.md) | 2 | `b70393f6b` |
| [SLICE_3_CONTRACT.md](SLICE_3_CONTRACT.md) | 3 | `73df0b663` |
| [SLICE_4_CONTRACT.md](SLICE_4_CONTRACT.md) | 4 | `8bd317733` |
| [SLICE_5_CONTRACT.md](SLICE_5_CONTRACT.md) | 5 | `6e2b95abd` |
| [SLICE_6_CONTRACT.md](SLICE_6_CONTRACT.md) | 6 | this commit |

## Known ways these contracts are already stale

Recorded here so a reader does not have to rediscover them by diffing against the code. This list
is illustrative, not exhaustive — assume anything not restated in
[docs/HYDRANGEA_MATERIALIZATION.md](../../HYDRANGEA_MATERIALIZATION.md) may have moved.

- **The staged-rollout build gate is gone.** Slices 1–5 described a temporary compile-time gate
  guarding materialization. It was deleted in slice 6; eligibility is now the single as-built
  predicate `AppStore.canMaterializeProjectsHere` — a permanent `#if os(macOS) || os(Linux)`
  branch plus live runtime conjuncts. There is nothing left to flip.
- **The capture budget counts traversals, not unique objects.** The shipped field is
  `maxTraversedObjects` (2,000,000), charged once per traversal rather than once per distinct
  object, alongside 8 GiB expanded, 256 MiB per object, 2 GiB ciphertext, 512 segments, and 900 s.
- **Custody names settled late.** `HydrangeaKeyReadDiagnostic` (eight `Reason` cases),
  `HydrangeaAdvisoryDirectoryLock` with `unsupportedSingleDaemonFallback(canonicalDirectory:errno:)`,
  the descriptor-bound (TOCTOU-safe) read path, the v52 tombstone-retry intent state machine, and
  `ProjectDescriptor.receiverCloneURL(_:)` all reached their final shape in slice 6.
- **Project keys are a per-project *bundle*,** `CredentialKind.hydrangeaProjectKeyBundle`, with
  per-generation merge — not a per-generation credential kind, as some earlier contracts assume.

## Named follow-ups (open, not omissions)

These were deliberately left out of slices 1–6 and are tracked separately. A contract in this
directory that sounds like it was going to cover one of them was superseded, not forgotten.

- `HydrangeaProjectKeyRotationTransaction`
- `HydrangeaProjectKeyGenerationRetirement`
- `HydrangeaWindowsProjectKeyCustody`
- `HydrangeaTransferMaterializationIntegration`
- `HydrangeaMaterializationProgressWire`
- `HydrangeaMaterializationStagingSweep` (R2) — sweep `tmp_pack_*` leftovers during materialization
  staging teardown, or document the cleanup contract; the 250 ms cancellation grace can leave
  temporary pack artifacts behind.
- `HydrangeaGitChildReaper` (R7) — replace one waiter thread per git child with a single
  kqueue/signalfd reaper while preserving the `WNOWAIT`-then-deferred-`waitpid` split.
- Parallel full Darwin suite rerun — the suite could not be re-run for this slice because the host
  disk was full.
